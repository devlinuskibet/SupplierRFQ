"""Company-scoped Business Central 28.0 API access for the worker and sample generator."""

import os
from pathlib import Path
from time import sleep
from urllib.parse import urljoin, urlsplit
from uuid import UUID

import requests
from dotenv import load_dotenv
from requests_negotiate_sspi import HttpNegotiateAuth

load_dotenv(Path(__file__).with_name(".env"))


class BCError(RuntimeError):
    """Keep the HTTP status and BC error code available to the caller."""

    def __init__(self, status, detail, *, code=""):
        self.status = status
        self.code = code
        super().__init__(detail)

    @property
    def is_lock_conflict(self):
        # A temporary SQL lock can be retried during assessment. A conflict
        # caused by a newer RFQ revision needs a fresh read instead.
        if self.status != 409:
            return False
        code = self.code.casefold().replace("_", "")
        detail = str(self).casefold()
        return "locktimeout" in code or "deadlock" in code or any(
            phrase in detail for phrase in (
                "locked by another", "lock timeout", "lock request time out", "deadlock",
            )
        )


class BusinessCentral:
    """Make BC requests with the worker's Windows identity in one company."""

    def __init__(self):
        self.server = os.getenv("BC_SERVER", "http://localhost:7048/BC280").rstrip("/")
        self.company = os.getenv("BC_COMPANY_ID", "").strip()

    def request(self, method, url, *, etag=None, read_timeout=30, **kwargs):
        headers = {"Accept": "application/json"}
        if etag:
            headers["If-Match"] = etag

        # SSPI uses the interactive Windows identity. A fresh session scopes the
        # Negotiate handshake and keeps credentials on the configured BC host.
        origin = urlsplit(self.server)
        target = urlsplit(url)
        if (origin.scheme, origin.netloc) != (target.scheme, target.netloc):
            raise BCError(502, "Business Central returned an unexpected API host.")
        # SQL contention can interrupt an OData read before BC sends a
        # response. Retry that read once on a fresh authenticated connection.
        # A write may already have committed when its response is lost.
        attempts = 2 if method == "GET" else 1
        for attempt in range(attempts):
            last_attempt = attempt + 1 == attempts
            try:
                with requests.Session() as session:
                    session.trust_env = False
                    response = session.request(
                        method, url, auth=HttpNegotiateAuth(), headers=headers,
                        timeout=(5, read_timeout), allow_redirects=False, **kwargs,
                    )
            except requests.Timeout as exc:
                if last_attempt:
                    raise BCError(503, "Business Central did not respond before the request timed out.") from exc
            except requests.ConnectionError as exc:
                if last_attempt:
                    raise BCError(503, "Could not connect to Business Central.") from exc
            except requests.RequestException as exc:
                raise BCError(503, "The Business Central request could not be sent or read.") from exc
            else:
                if last_attempt or response.status_code not in {408, 409, 502, 503, 504}:
                    break
            sleep(0.75)

        if not 200 <= response.status_code < 300:
            try:
                error = response.json()["error"]
                detail = error["message"]
                code = error.get("code") or ""
            except (ValueError, KeyError, TypeError):
                detail = f"Business Central returned HTTP {response.status_code}."
                code = ""
            raise BCError(response.status_code, detail, code=code)
        return response.json() if response.content else None

    def company_id(self):
        """Use the configured company GUID or discover it on a single-company server."""
        if not self.company:
            companies = self.collection(f"{self.server}/api/v2.0/companies", limit=2)
            if len(companies) != 1:
                raise BCError(503, "Set BC_COMPANY_ID to the company GUID in worker/.env.")
            self.company = companies[0]["id"]
        try:
            return str(UUID(self.company))
        except ValueError as exc:
            raise BCError(503, "BC_COMPANY_ID must be a Business Central company GUID.") from exc

    def url(self, segment):
        """Address an entity in this extension's company-scoped BC API."""
        return (
            f"{self.server}/api/customSolutions/procurement/v1.0/"
            f"companies({self.company_id()})/{segment}"
        )

    def collection(self, url, *, params=None, limit=None):
        """Follow BC's continuation links while respecting the caller's row limit."""
        records = []
        while url:
            page = self.request("GET", url, params=params)
            records.extend(page["value"])
            if limit is not None and len(records) >= limit:
                return records[:limit]
            next_url = page.get("@odata.nextLink")
            url = urljoin(url, next_url) if next_url else None
            params = None
        return records

    def list(self, entity, *, limit=None, **params):
        """Read a collection with the supplied OData query parameters."""
        return self.collection(self.url(entity), params=params, limit=limit)

    def task(self, task_id):
        """Read one RFQ with the revision used for its next conditional update."""
        return self.request("GET", self.url(f"rfqTasks({task_id})"))

    def patch_task(self, snapshot, values):
        # BC owns each row version. Never use If-Match: * or use the ETag from
        # an older read after a claim. BC rejects a stale write with 409 or 412.
        etag = snapshot.get("@odata.etag")
        if not etag:
            raise BCError(502, "Business Central did not return an RFQ ETag.")
        return self.request(
            "PATCH", self.url(f"rfqTasks({snapshot['id']})"), json=values, etag=etag,
        )

    def action(self, record_id, name, *, entity="rfqTasks", read_timeout=30, **arguments):
        """Invoke a BC action on a specific record, such as a human approval."""
        return self.request(
            "POST", self.url(f"{entity}({record_id})/Microsoft.NAV.{name}"),
            read_timeout=read_timeout, json=arguments,
        )


def odata_text(value):
    """Quote user-entered search text for an OData filter expression."""
    return "'" + value.replace("'", "''") + "'"


def is_blocked(record):
    # Item is Boolean. BC280 serializes the Vendor option's blank value
    # as the OData enum member _x0020_, the escaped Unicode space.
    return str(record.get("blocked", "")).strip().casefold() not in {"", "false", "0", "_blank_", "_x0020_"}

