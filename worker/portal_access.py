"""Authenticate portal users separately from the worker's BC connection."""

import base64
import binascii
import getpass
import json
import os
import sys
from dataclasses import dataclass
from hashlib import pbkdf2_hmac
from hmac import compare_digest
from secrets import token_bytes

ITERATIONS = 600_000
ROLES = {"buyer", "approver"}


@dataclass(frozen=True)
class Principal:
    """Represent the name and roles the portal has verified for this request."""

    name: str
    roles: frozenset[str]


def password_hash(password, salt):
    """Derive a salted digest for account setup and sign-in verification."""
    return pbkdf2_hmac("sha256", password.encode(), salt, ITERATIONS)


class PortalAccess:
    """Resolve local development access or verify a named portal account."""

    def __init__(self, configuration):
        self.accounts = {}
        if configuration is None:
            self.local = Principal(getpass.getuser(), frozenset(ROLES))
            return
        self.local = None
        settings = json.loads(configuration)
        if not isinstance(settings, dict) or not settings:
            raise ValueError("RFQ_PORTAL_ACCOUNTS must contain at least one named account.")
        for name, account in settings.items():
            roles = frozenset(account["roles"])
            salt = bytes.fromhex(account["salt"])
            digest = bytes.fromhex(account["hash"])
            if not name.isascii() or not name.strip() or ":" in name or len(name) > 100:
                raise ValueError("Use a portal account name of 1–100 ASCII characters without a colon.")
            if not roles or not roles <= ROLES or len(salt) != 16 or len(digest) != 32:
                raise ValueError(f"Invalid portal account configuration for {name}.")
            self.accounts[name] = (Principal(name, roles), salt, digest)

    def authenticate(self, authorization):
        """Resolve the browser's Basic credentials to a configured principal."""
        if self.local:
            return self.local
        method, _, credentials = authorization.partition(" ")
        if method.lower() != "basic" or len(credentials) > 2048:
            return None
        try:
            name, password = base64.b64decode(credentials, validate=True).decode().split(":", 1)
        except (ValueError, binascii.Error):
            return None
        # Do the same password calculation for unknown usernames.
        account = self.accounts.get(name)
        principal, salt, expected = account or (None, bytes(16), bytes(32))
        if compare_digest(password_hash(password, salt), expected):
            return principal
        return None


def main():
    """Let an administrator generate one hashed account entry for the worker."""
    if len(sys.argv) < 3:
        raise SystemExit("Usage: python -m worker.portal_access USER buyer|approver [buyer|approver]")
    name, *roles = sys.argv[1:]
    password = getpass.getpass("Portal password: ")
    if len(password) < 12 or password != getpass.getpass("Confirm password: "):
        raise SystemExit("Use at least 12 characters and enter the same password twice.")
    salt = token_bytes(16)
    configuration = json.dumps({name: {"roles": roles, "salt": salt.hex(), "hash": password_hash(password, salt).hex()}})
    PortalAccess(configuration)
    print(configuration)


if __name__ == "__main__":
    main()
