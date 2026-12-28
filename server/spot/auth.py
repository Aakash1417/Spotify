import hashlib
import hmac
import secrets

from .db import connect

_SCRYPT = {"n": 2**14, "r": 8, "p": 1}


def hash_password(password: str) -> str:
    salt = secrets.token_bytes(16)
    digest = hashlib.scrypt(password.encode(), salt=salt, **_SCRYPT)
    return f"{salt.hex()}${digest.hex()}"


def verify_password(password: str, stored: str) -> bool:
    salt, digest = stored.split("$")
    actual = hashlib.scrypt(password.encode(), salt=bytes.fromhex(salt), **_SCRYPT)
    return hmac.compare_digest(actual, bytes.fromhex(digest))


# Checked when the username is unknown, so both failures take the same time.
_DUMMY_HASH = hash_password("dummy")


def _hash_token(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def set_user(username: str, password: str) -> None:
    """Create a user, or change the password (and log out) an existing one."""
    with connect() as db:
        db.execute(
            "INSERT INTO users (username, password_hash) VALUES (?, ?) "
            "ON CONFLICT(username) DO UPDATE SET password_hash = excluded.password_hash",
            (username, hash_password(password)),
        )
        db.execute(
            "DELETE FROM sessions WHERE user_id = (SELECT id FROM users WHERE username = ?)",
            (username,),
        )


def create_first_user(username: str, password: str) -> bool:
    """Create the owner's account. Returns False once any account exists."""
    with connect() as db:
        cursor = db.execute(
            "INSERT INTO users (username, password_hash) "
            "SELECT ?, ? WHERE NOT EXISTS (SELECT 1 FROM users)",
            (username, hash_password(password)),
        )
        return cursor.rowcount == 1


def login(username: str, password: str) -> str | None:
    """Return a new session token, or None if the credentials are wrong."""
    with connect() as db:
        user = db.execute("SELECT * FROM users WHERE username = ?", (username,)).fetchone()
        valid = verify_password(password, user["password_hash"] if user else _DUMMY_HASH)
        if not user or not valid:
            return None
        token = secrets.token_urlsafe(32)
        db.execute(
            "INSERT INTO sessions (token_hash, user_id) VALUES (?, ?)",
            (_hash_token(token), user["id"]),
        )
        return token


def logout(token: str) -> None:
    with connect() as db:
        db.execute("DELETE FROM sessions WHERE token_hash = ?", (_hash_token(token),))


def is_valid_token(token: str) -> bool:
    with connect() as db:
        row = db.execute(
            "SELECT 1 FROM sessions WHERE token_hash = ?", (_hash_token(token),)
        ).fetchone()
        return row is not None
