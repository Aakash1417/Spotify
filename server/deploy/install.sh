#!/usr/bin/env bash
# Install or update Spot on a Linux server with systemd (Ubuntu or Oracle Linux).
#   sudo ./deploy/install.sh [hostname]
# Without a hostname it uses <public-ip>.sslip.io, a free DNS name that points at
# this server, so HTTPS works without owning a domain.
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "Run this with sudo" >&2; exit 1; }
src=$(cd "$(dirname "$0")/.." && pwd)

host=${1:-}
if [ -z "$host" ] && [ -f /opt/spot/Caddyfile ]; then
  host=$(awk 'NR == 1 { print $1 }' /opt/spot/Caddyfile)
fi
if [ -z "$host" ]; then
  ip=$(curl -4fsS https://api.ipify.org)
  host="${ip//./-}.sslip.io"
fi

case "$(uname -m)" in
  x86_64) arch=amd64 ;;
  aarch64) arch=arm64 ;;
  *) echo "Unsupported CPU: $(uname -m)" >&2; exit 1 ;;
esac

id spot >/dev/null 2>&1 || useradd --system --home-dir /var/lib/spot --shell /usr/sbin/nologin spot
install -d -m 755 /opt/spot /opt/spot/server
install -d -m 700 -o spot -g spot /var/lib/spot
# The user who ran sudo owns the music folder, so they can upload to it.
[ -d /srv/music ] || install -d -m 755 -o "${SUDO_USER:-root}" /srv/music
# Songs downloaded in the app are saved here by the server.
install -d -m 755 -o spot -g spot /srv/music/downloads
# Editing a song rewrites its file, so the server and the uploader share the folder.
[ -z "${SUDO_USER:-}" ] || usermod -aG spot "$SUDO_USER"
chgrp -R spot /srv/music
chmod -R g+rwX /srv/music
find /srv/music -type d -exec chmod g+s {} +

rm -rf /opt/spot/server/spot
cp -r "$src/spot" "$src/manage.py" "$src/pyproject.toml" "$src/uv.lock" /opt/spot/server/
chmod -R a+rX /opt/spot/server

if [ ! -x /usr/local/bin/uv ]; then
  curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin UV_NO_MODIFY_PATH=1 sh
fi
export UV_PYTHON_INSTALL_DIR=/opt/spot/python
(cd /opt/spot/server && /usr/local/bin/uv sync --locked --no-dev --managed-python --python 3.13)

# A browser without a window, for reading whole Spotify playlists.
export PLAYWRIGHT_BROWSERS_PATH=/opt/spot/browsers
playwright=/opt/spot/server/.venv/bin/playwright
if command -v dnf >/dev/null; then
  dnf -q -y install atk at-spi2-atk at-spi2-core libXcomposite libXdamage libXfixes \
    libXrandr mesa-libgbm libxkbcommon alsa-lib nss xz
else
  "$playwright" install-deps chromium
fi
"$playwright" install --only-shell chromium
chmod -R a+rX /opt/spot/browsers

if ! command -v ffmpeg >/dev/null; then
  tmp=$(mktemp -d)
  curl -fsSL "https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-${arch}-static.tar.xz" \
    | tar -xJ -C "$tmp" --strip-components=1 --wildcards '*/ffmpeg'
  install -m 755 "$tmp/ffmpeg" /usr/local/bin/ffmpeg
  rm -rf "$tmp"
fi

if [ ! -x /usr/local/bin/caddy ]; then
  curl -fsSL -o /tmp/spot-caddy "https://caddyserver.com/api/download?os=linux&arch=$arch"
  install -m 755 /tmp/spot-caddy /usr/local/bin/caddy
  rm /tmp/spot-caddy
fi
cat > /opt/spot/Caddyfile <<EOF
$host {
	reverse_proxy 127.0.0.1:8000
}
EOF

cat > /usr/local/bin/spot-manage <<'EOF'
#!/bin/sh
cd /opt/spot/server && exec sudo -u spot \
  env SPOT_DATA_DIR=/var/lib/spot SPOT_MUSIC_DIR=/srv/music \
  .venv/bin/python manage.py "$@"
EOF
chmod 755 /usr/local/bin/spot-manage

# Oracle's images block everything except SSH in the OS firewall.
if systemctl is-active --quiet firewalld; then
  firewall-cmd --permanent --add-service=http --add-service=https
  firewall-cmd --reload
elif command -v iptables >/dev/null; then
  for port in 80 443; do
    iptables -C INPUT -p tcp --dport $port -j ACCEPT 2>/dev/null ||
      iptables -I INPUT -p tcp --dport $port -j ACCEPT
  done
  if command -v netfilter-persistent >/dev/null; then netfilter-persistent save; fi
fi

cp "$src/deploy/spot.service" "$src/deploy/spot-caddy.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable spot spot-caddy
systemctl restart spot spot-caddy

echo
echo "Server address for the app: https://$host"
echo "Create your login in the app, or with: sudo spot-manage set-user YOUR_NAME"
