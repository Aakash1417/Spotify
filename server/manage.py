"""Admin commands: `manage.py set-user NAME` and `manage.py scan`."""

import argparse
import getpass
import sys

from spot import auth, library
from spot.db import init_db


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    set_user = commands.add_parser("set-user", help="create a user or change their password")
    set_user.add_argument("username")
    commands.add_parser("scan", help="index new, changed and removed songs")
    args = parser.parse_args()

    init_db()
    if args.command == "scan":
        print(library.scan())
        return

    if sys.stdin.isatty():
        password = getpass.getpass("Password: ")
        if password != getpass.getpass("Repeat password: "):
            sys.exit("Passwords do not match")
    else:
        password = sys.stdin.readline().rstrip("\n")
    if len(password) < 8:
        sys.exit("Password must be at least 8 characters")
    auth.set_user(args.username.strip(), password)
    print(f"Saved user {args.username.strip()}")


if __name__ == "__main__":
    main()
