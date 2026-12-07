"""Exercise the portal, durable queue and comparisons with synthetic company data."""

import base64
import json
import os
import unittest
from copy import deepcopy
from datetime import datetime, timedelta, timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import AsyncMock, Mock, patch
from uuid import uuid4

from fastapi.testclient import TestClient

from worker import agent
from worker.assessment_queue import bc_datetime, process_task, retry_delay
from worker.bc import BCError
from worker.generate_sample_quotes import write_pdf, write_xlsx
from worker.portal_access import PortalAccess, password_hash
from worker.quotes import PRICE_OVERRIDE, PRICE_OVERRIDE_ISSUE, assess, encode
from worker.verify_installation import REQUIRED_ENTITIES, verify

NOW = datetime(2026, 12, 7, 11, tzinfo=timezone.utc)
APPROVAL = "/api/portal/tasks/{}/approve"


def extraction(evidence=True):
    """Supply fixed model output for the three generated quote files."""
    specs = [
        ("USD", 2, 50, "BOX", 10, 10, {"page": 1}, 2),
        ("GBP", 10, 7.5, "EA", 0, 0, {"sheet": "Supplier Price List", "row": 2}, 0),
        ("GBP", 10, 12, "EA", 0, 0, {"sheet": "CSV", "row": 2}, 0),
    ]
    quotes = []
    for index, (currency, qty, cost, unit, discount, freight, source, minimum) in enumerate(specs):
        quotes.append({
            "documentIndex": index, "vendorNo": f"V{index + 1}", "currencyCode": currency,
            "freight": freight, "pricesIncludeTax": False,
            "lines": [{"itemNo": "I1", "quotedItem": "Wheel", "quantity": qty, "unitCost": cost,
                       "unitOfMeasure": unit, "discountPct": discount, "minimumQuantity": minimum,
                       "evidence": source if evidence else None}],
        })
    return {"confidence": 0.9, "quotes": quotes}


class FakeBC:
    """Simulate company data, RFQ revisions, and BC actions without a server."""

    def __init__(self):
        self.tasks = {}
        self.events = []
        self.approvals = 0
        self.approval_error = None
        self.patch_error = None
        self.order_id = str(uuid4())

    def list(self, entity, **params):
        scope = params.get("$filter", "")
        if entity == "rfqCompanySettings":
            return [{"localCurrencyCode": "GBP", "purchasingWorkDate": "2026-12-07"}]
        if entity == "rfqCurrencyRates":
            return [{"localAmountPerUnit": 0.8}] if "'USD'" in scope else []
        if entity == "rfqItems":
            return [{"no": "I1", "description": "Wheel", "lastDirectCost": 10,
                     "baseUnitOfMeasure": "EA", "blocked": False}] if "'I1'" in scope else []
        if entity == "rfqVendors":
            return [{"no": f"V{i}", "name": f"Test vendor {i}"} for i in range(1, 4) if f"'V{i}'" in scope]
        if entity == "rfqItemUnitsOfMeasure":
            return [{"quantityPerUnit": 5}] if "'BOX'" in scope else []
        if entity == "rfqPurchasePrices":
            line = {"priceListCode": "TEST-AGREEMENT", "sourceType": "Vendor", "sourceNo": "V1",
                    "variantCode": "", "startingDate": "2026-01-01", "endingDate": "2026-12-31",
                    "unitOfMeasureCode": "BOX", "minimumQuantity": 2, "currencyCode": "USD",
                    "lineDiscountPct": 5, "amountType": "Any", "unitCost": 40, "allowLineDiscount": False}
            all_vendors = {**line, "sourceType": "All_x0020_Vendors", "sourceNo": "", "priceListCode": "ALL-BASE",
                           "unitOfMeasureCode": "EA", "currencyCode": "", "unitCost": 9, "minimumQuantity": 10}
            return [line, all_vendors, {**line, "unitCost": 3, "minimumQuantity": 3},
                    {**line, "unitCost": 3, "endingDate": "2026-06-30"}]
        if entity == "rfqPurchaseOrders":
            return [{"id": self.order_id, "no": "100", "buyFromVendorNo": "V1", "orderDate": "2026-12-01"}]
        if entity == "rfqAuditEntries":
            return self.events
        if entity == "rfqTasks":
            return list(self.tasks.values())
        raise AssertionError(entity)

    def url(self, segment):
        return segment

    def new_task(self, task_id, **fields):
        self.tasks[task_id] = {
            "id": task_id, "@odata.etag": "1", "reviewVersion": "1", "status": "Queued",
            "humanOverrideNote": "", "nextAssessmentAt": None, "createdPoNo": "", "priceOverrideOnly": False,
            **fields,
        }
        return self.task(task_id)

    def request(self, method, url, *, json):
        if (method, url) != ("POST", "rfqTasks"):
            raise AssertionError((method, url))
        self.events.append({"eventName": "Submitted", "portalActor": json["submittedBy"]})
        return self.new_task(str(uuid4()), **json)

    def task(self, task_id):
        return deepcopy(self.tasks[str(task_id)])

    def patch_task(self, snapshot, values):
        # Mirror the revision check so a stale worker cannot overwrite a claim.
        stored = self.tasks[snapshot["id"]]
        if snapshot["@odata.etag"] != stored["@odata.etag"]:
            raise BCError(412, "Changed")
        if stored["status"] == "Queued" and self.patch_error:
            raise self.patch_error
        version = str(int(stored["reviewVersion"]) + 1)
        stored.update(values, reviewVersion=version, **{"@odata.etag": version})
        if "comparisonMatrixJson" in values:
            stored["priceOverrideOnly"] = json.loads(values["comparisonMatrixJson"])["issues"] == [PRICE_OVERRIDE_ISSUE]
        return deepcopy(stored)

    def action(self, task_id, name, *, portalActor, **args):
        """Simulate the human review actions called by the portal service."""
        if name == "createCopyReview":
            self.events.append({"eventName": "Copy review submitted", "portalActor": portalActor})
            self.new_task(args["draftId"], status="PendingReview", sourceOrderId=str(task_id))
            return
        stored = self.task(task_id)
        if stored["reviewVersion"] != args["expectedVersion"]:
            raise BCError(412, "Changed")
        if name == "retryAssessment":
            self.patch_task(stored, {"status": "Queued", "assessmentAttempts": 0, "nextAssessmentAt": None})
        elif name == "submitInterventionReply":
            self.events.append({"eventName": "Price override", "portalActor": portalActor})
            self.patch_task(stored, {"status": "Queued", "humanOverrideNote": args["humanOverrideNote"],
                                     "assessmentAttempts": 0, "nextAssessmentAt": None})
        elif name == "approveAndCreatePO":
            self.approvals += 1
            self.events.append({"eventName": "Approved", "portalActor": portalActor})
            self.patch_task(stored, {"status": "Executed", "createdPoNo": "101",
                                     "proposedPoJson": args["proposedPoJson"]})
            if self.approval_error:
                # Simulate a lost response after BC has already saved the PO.
                raise self.approval_error
        else:
            raise AssertionError(name)


class WorkflowTests(unittest.TestCase):
    """Exercise browser-facing routes and assessment against synthetic data."""

    def setUp(self):
        self.bc = FakeBC()
        self.access = PortalAccess(None)
        self.stack = self.enterContext(patch.multiple(
            agent, BusinessCentral=lambda: self.bc, portal_access=self.access, run_queue=AsyncMock(),
        ))
        self.client = self.enterContext(TestClient(agent.app, base_url="http://localhost"))

    def upload(self):
        """Submit PDF, XLSX and CSV fixtures through the same route as a buyer."""
        with TemporaryDirectory() as directory:
            pdf, xlsx = (Path(directory) / name for name in ("vendor-a.pdf", "vendor-b.xlsx"))
            write_pdf(pdf, ["Synthetic quote", "I1 Wheel 2 BOX 50 USD"])
            write_xlsx(xlsx, [], [("I1", "Wheel", 10, "EA", 7.5)])
            response = self.client.post("/api/portal/upload-rfq", data={"rfq_title": "Synthetic three-quote RFQ"}, files=[
                ("files", (pdf.name, pdf.read_bytes(), "application/pdf")),
                ("files", (xlsx.name, xlsx.read_bytes(), "application/octet-stream")),
                ("files", ("vendor-c.csv", b"Item,Qty,Unit,Cost\nI1,10,EA,12", "text/csv")),
            ])
        self.assertEqual(response.status_code, 201, response.text)
        return response.json()["id"]

    def run_assessment(self, task_id, extractor=None):
        """Process the saved RFQ without contacting a model provider."""
        process_task(self.bc, task_id, extractor or Mock(return_value=extraction()), NOW)
        return self.bc.task(task_id)

    def approval_ready(self):
        """Move a quote through intervention to the approver's review."""
        task_id = self.upload()
        task = self.run_assessment(task_id)
        reply = self.client.post(f"/api/portal/tasks/{task_id}/intervene", json={
            "reviewVersion": task["reviewVersion"], "note": "Approved sample rate", "approvePriceIncreases": True,
        })
        self.assertEqual(reply.status_code, 200, reply.text)
        extractor = Mock(side_effect=AssertionError("A price-only override should use the saved extraction"))
        task = self.run_assessment(task_id, extractor)
        self.assertEqual(task["status"], "PendingReview", task)
        extractor.assert_not_called()
        return task_id, task

    def test_three_quotes_from_upload_to_audited_approval(self):
        task_id, task = self.approval_ready()
        matrix = json.loads(task["comparisonMatrixJson"])
        self.assertEqual([supplier["totalCost"] for supplier in matrix["suppliers"]], [80, 75, 120])
        offers = matrix["rows"][0]["offers"]
        self.assertEqual(offers["0"]["unitCost"], 7.2)
        self.assertEqual(offers["0"]["agreement"]["unitCost"], 6.08)
        self.assertEqual(offers["1"]["agreement"]["priceListCode"], "ALL-BASE")
        self.assertEqual([offer["evidence"]["label"] for offer in offers.values()],
                         ["page 1", "Supplier Price List, row 2", "CSV, row 2"])
        self.assertEqual(json.loads(task["proposedPoJson"])["vendorNo"], "V2")
        self.bc.approval_error = BCError(503, "Response lost after commit")
        for _ in range(2):
            response = self.client.post(APPROVAL.format(task_id), json={"reviewVersion": task["reviewVersion"]})
            self.assertEqual(response.status_code, 200, response.text)
            self.assertTrue(response.json()["alreadyCreated"])
            self.assertEqual(response.json()["createdPoNo"], "101")
        self.assertEqual(self.bc.approvals, 1)
        self.assertEqual([event["eventName"] for event in self.bc.events], ["Submitted", "Price override", "Approved"])

    def test_lease_recovery_and_cached_bc_lock_retry(self):
        stale = self.upload()
        self.bc.patch_task(self.bc.task(stale), {"status": "Processing", "leaseUntil": bc_datetime(NOW - timedelta(1)),
                                                "assessmentAttempts": 1})
        extractor = Mock(return_value=extraction())
        with patch("worker.assessment_queue.assess", side_effect=BCError(409, "lock timeout")), \
                patch("worker.assessment_queue.utc_now", return_value=NOW):
            task = self.run_assessment(stale, extractor)
        self.assertEqual(task["status"], "Queued")
        self.assertEqual(task["assessmentAttempts"], 2)
        self.assertTrue(json.loads(task["extractionCacheJson"])["quotes"])
        process_task(self.bc, stale, extractor, NOW + timedelta(minutes=2))
        self.assertEqual(self.bc.task(stale)["status"], "InterventionRequired")
        extractor.assert_called_once()

    def test_rate_limit_backoff_and_manual_retry(self):
        task_id = self.upload()
        error = Mock(status=429, status_code=429, response=Mock(headers={"retry-after": "120"}))
        self.assertEqual(retry_delay(error, 1, NOW), 120)
        provider = BCError(429, "Rate limited")
        provider.response = error.response
        extractor = Mock(side_effect=provider)
        with patch("worker.assessment_queue.utc_now", return_value=NOW):
            task = self.run_assessment(task_id, extractor)
        self.assertEqual(task["nextAssessmentAt"], bc_datetime(NOW + timedelta(minutes=2)))
        self.run_assessment(task_id, extractor)
        extractor.assert_called_once()
        current = NOW + timedelta(minutes=3)
        for _ in range(3):
            with patch("worker.assessment_queue.utc_now", return_value=current):
                process_task(self.bc, task_id, extractor, current)
            current += timedelta(minutes=5)
        task = self.bc.task(task_id)
        self.assertEqual(task["status"], "Failed")
        response = self.client.post(f"/api/portal/tasks/{task_id}/retry", json={"reviewVersion": task["reviewVersion"]})
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()["assessmentAttempts"], 0)
        self.assertEqual(response.json()["parsedQuotesJson"], task["parsedQuotesJson"])

    def test_stale_claim_and_stale_approval_do_not_write(self):
        task_id = self.upload()
        self.bc.patch_error = BCError(412, "Version changed")
        extractor = Mock()
        with self.assertRaises(BCError):
            self.run_assessment(task_id, extractor)
        extractor.assert_not_called()
        self.bc.patch_error = None
        task_id, task = self.approval_ready()
        response = self.client.post(APPROVAL.format(task_id), json={"reviewVersion": "1"})
        self.assertEqual(response.status_code, 409)
        self.assertEqual(self.bc.approvals, 0)
        self.assertEqual(self.bc.task(task_id)["status"], task["status"])

    def test_grid_requires_a_note_for_edited_lines(self):
        task_id, task = self.approval_ready()
        lines = json.loads(task["proposedPoJson"])["lines"]
        lines[0]["quantity"] = 12
        body = {"reviewVersion": task["reviewVersion"], "lines": lines}
        response = self.client.post(APPROVAL.format(task_id), json=body)
        self.assertEqual(response.status_code, 422)
        self.assertEqual(self.bc.approvals, 0)
        response = self.client.post(APPROVAL.format(task_id), json={**body, "changeNote": "Buyer confirmed 12 units"})
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(json.loads(response.json()["proposedPoJson"])["lines"][0]["quantity"], 12)

    def test_named_roles_and_approval_of_a_copy(self):
        salt = bytes(16)
        password = "just-a-test-password"
        config = {name: {"roles": [role], "salt": salt.hex(), "hash": password_hash(password, salt).hex()}
                  for name, role in (("buyer1", "buyer"), ("approver1", "approver"))}
        agent.portal_access = PortalAccess(encode(config))

        def auth(name):
            return {"Authorization": "Basic " + base64.b64encode(f"{name}:{password}".encode()).decode()}

        url = f"/api/portal/purchase-orders/{self.bc.order_id}/copy-review"
        self.assertEqual(self.client.post(url).status_code, 401)
        self.assertEqual(self.client.post(url, headers=auth("approver1")).status_code, 403)
        created = self.client.post(url, headers=auth("buyer1"))
        self.assertEqual(created.status_code, 201, created.text)
        task = created.json()
        self.assertEqual(self.client.post(APPROVAL.format(task["id"]), json=task, headers=auth("buyer1")).status_code, 403)
        approved = self.client.post(APPROVAL.format(task["id"]), json={"reviewVersion": task["reviewVersion"]},
                                    headers=auth("approver1"))
        self.assertEqual(approved.status_code, 200, approved.text)
        self.assertEqual([event["portalActor"] for event in self.bc.events], ["buyer1", "approver1"])

    def test_vat_and_freight_persist_when_the_winning_quote_is_foreign(self):
        docs = [{"filename": name} for name in ("a", "b", "c")]
        quote = extraction(False)
        offer = quote["quotes"][0]
        offer.update(pricesIncludeTax=True, taxPct=20, freight=12)
        offer["lines"][0]["unitCost"] = 48
        with patch.dict(os.environ, {"BC_FREIGHT_GL_ACCOUNT": "8000"}):
            result = assess(self.bc, docs, quote, PRICE_OVERRIDE + "\nApproved")
        proposal = json.loads(result["proposedPoJson"])
        self.assertEqual((proposal["currencyCode"], proposal["freightAccount"], proposal["freightCost"]),
                         ("USD", "8000", 10))
        self.assertEqual(proposal["lines"][0]["unitOfMeasure"], "BOX")
        self.assertEqual(proposal["lines"][0]["unitCost"], 40)

    def test_installation_checks_all_required_entities(self):
        verify(self.bc)
        self.assertIn("rfqAuditEntries", REQUIRED_ENTITIES)


if __name__ == "__main__":
    unittest.main()
