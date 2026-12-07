"""Move saved RFQs from the BC queue through assessment and back to review.

Uploads, replies, and retries wake this worker. Polling also picks up jobs
after a missed webhook or expired lease. The approver uses a separate path
to create a purchase order.
"""

import asyncio
import json
import logging
import os
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
from hashlib import sha256
from uuid import uuid4

from openai import APIError

from worker.bc import BCError, BusinessCentral
from worker.quotes import PRICE_OVERRIDE, assess, encode, reviewed_price_quotes

LOG = logging.getLogger(__name__)
# The queue runs in the worker, but BC stores the lease and retry schedule
# so another worker instance can recover them after a restart.
POLL_SECONDS = 15
LEASE_MINUTES = 15
MAX_ATTEMPTS = 4
EXTRACTION_VERSION = 2
TRANSIENT_STATUS = {408, 429, 500, 502, 503, 504}


def utc_now():
    """Use a common clock for BC queue comparisons and retry scheduling."""
    return datetime.now(timezone.utc)


def bc_datetime(value):
    """Serialize a UTC timestamp for an OData filter or record update."""
    return value.isoformat(timespec="seconds").replace("+00:00", "Z")


def elapsed(value, now):
    """Treat an unset deadline as eligible for processing now."""
    if not value:
        return True
    timestamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    return (timestamp if timestamp.tzinfo else timestamp.replace(tzinfo=timezone.utc)) <= now


def retry_delay(error, attempts, now):
    """Honor the provider's retry window, including HTTP-date headers."""
    delay = 30 * 2 ** (attempts - 1)
    response = getattr(error, "response", None)
    header = response.headers.get("retry-after") if response is not None else None
    if header and len(header) < 100:
        try:
            seconds = int(header)
        except ValueError:
            try:
                seconds = (parsedate_to_datetime(header) - now).total_seconds()
            except (TypeError, ValueError, OverflowError):
                seconds = 0
        delay = max(delay, min(86400, seconds))
    return delay


def assessment_failure(error, attempts, now):
    """Return a delayed retry or a failure that the buyer can review."""
    status = getattr(error, "status", None) or getattr(error, "status_code", None)
    if status == 429:
        detail = "The model service rate-limited this assessment (429)."
    elif isinstance(error, (BCError, ValueError)):
        detail = str(error)
    elif isinstance(error, APIError):
        detail = f"The model service request failed ({status or 'connection error'})."
    else:
        LOG.exception("Unexpected assessment failure")
        detail = "The assessment failed while processing the quote documents."
    transient = status in TRANSIENT_STATUS or (status is None and isinstance(error, APIError))
    if isinstance(error, BCError) and error.is_lock_conflict:
        transient = True
    if transient and attempts < MAX_ATTEMPTS:
        return {"status": "Queued", "errorMessage": detail[:500],
                "nextAssessmentAt": bc_datetime(now + timedelta(seconds=retry_delay(error, attempts, now)))}
    return {"status": "Failed", "errorMessage": detail[:500]}


def patch_snapshot(bc, snapshot, values):
    """Obtain the new BC revision after a write, including empty responses."""
    updated = bc.patch_task(snapshot, values)
    if updated and updated.get("@odata.etag"):
        return updated
    return bc.task(snapshot["id"])


def process_task(bc, task_id, extract, now=None):
    """Claim one saved RFQ, obtain extraction evidence, and publish its review."""
    now = now or utc_now()
    task = bc.task(task_id)
    status = task["status"]
    if not (
        (status == "Queued" and elapsed(task.get("nextAssessmentAt"), now))
        or (status == "Processing" and elapsed(task.get("leaseUntil"), now))
    ):
        return
    attempts = task.get("assessmentAttempts", 0) + 1
    token = str(uuid4())
    # BC's ETag makes the claim atomic even when two workers recover a job
    # together. The lease covers a crash after the webhook was acknowledged.
    snapshot = patch_snapshot(bc, task, {
        "status": "Processing", "assessmentAttempts": attempts,
        "leaseUntil": bc_datetime(now + timedelta(minutes=LEASE_MINUTES)),
        "leaseToken": token, "errorMessage": "",
    })
    if snapshot.get("leaseToken") != token or snapshot["status"] != "Processing":
        return

    try:
        docs = json.loads(snapshot["parsedQuotesJson"])
        if not isinstance(docs, list) or not docs:
            raise ValueError("This RFQ has no source quote documents.")
        if attempts > MAX_ATTEMPTS:
            raise ValueError("The assessment expired too many times. Use Retry assessment to resume.")
        note = snapshot["humanOverrideNote"] or ""
        stored_cache = json.loads(snapshot.get("extractionCacheJson") or "{}")
        if not isinstance(stored_cache, dict):
            stored_cache = {}
        # Clarifications can change the extraction, so cache by evidence,
        # model configuration, schema version, and the current reviewer note.
        cache_key = sha256(encode([
            EXTRACTION_VERSION, os.getenv("LLM_BASE_URL", ""), os.getenv("LLM_MODEL", ""), docs, note,
        ]).encode()).hexdigest()
        if stored_cache.get("key") == cache_key and isinstance(stored_cache.get("quotes"), list):
            extraction = stored_cache
        elif snapshot.get("priceOverrideOnly"):
            if not note.startswith(PRICE_OVERRIDE + "\n"):
                # A manual retry without a price approval returns to review.
                bc.patch_task(snapshot, {"status": "InterventionRequired", "errorMessage": ""})
                return
            # A price-only reply authorizes a comparison already made. Older
            # RFQs can recover the mapped offers from the saved matrix.
            extraction = stored_cache if stored_cache.get("quotes") else reviewed_price_quotes(snapshot, docs)
        else:
            extraction = extract(bc, docs, note)
        if not isinstance(extraction, dict) or not isinstance(extraction.get("quotes"), list):
            raise ValueError("The model did not return a valid quote extraction.")
        if stored_cache != {**extraction, "key": cache_key}:
            # Save extraction before reading BC costs so a later catalog or
            # pricing failure can retry the comparison with the same evidence.
            snapshot = patch_snapshot(bc, snapshot, {
                "extractionCacheJson": encode({**extraction, "key": cache_key}),
                "leaseUntil": bc_datetime(utc_now() + timedelta(minutes=LEASE_MINUTES)),
            })
            if snapshot.get("leaseToken") != token:
                return
        result = assess(bc, docs, extraction, note)
    except BCError as error:
        if error.status in {409, 412} and not error.is_lock_conflict:
            return
        result = assessment_failure(error, attempts, utc_now())
    except Exception as error:
        result = assessment_failure(error, attempts, utc_now())
    # A stale worker cannot publish results after another worker reacquires
    # the lease. Publishing affects only assessment state, never orders.
    bc.patch_task(snapshot, result)


def drain_queue(extract):
    """Collect due jobs and expired claims from the configured BC company."""
    bc = BusinessCentral()
    now = bc_datetime(utc_now())
    for expression in (
        f"status eq 'Queued' and nextAssessmentAt le {now}",
        f"status eq 'Processing' and leaseUntil le {now}",
    ):
        for job in bc.list("rfqTasks", **{"$filter": expression, "$select": "id", "$top": 5}):
            try:
                process_task(bc, job["id"], extract)
            except BCError as error:
                LOG.warning("RFQ %s could not update its assessment (%s)", job["id"], error.status)


async def run_queue(wake, extract):
    """Wait for a wake-up signal or poll interval between queue passes."""
    while True:
        wake.clear()
        try:
            await asyncio.to_thread(drain_queue, extract)
        except Exception:
            LOG.exception("Business Central assessment queue poll failed")
        try:
            await asyncio.wait_for(wake.wait(), timeout=POLL_SECONDS)
        except TimeoutError:
            pass
