"""Extract document content locally and keep company data and price rules in BC."""

import csv
import json
from collections import defaultdict
from decimal import Decimal, InvalidOperation
from io import BytesIO, StringIO
from pathlib import Path

from openpyxl import load_workbook
from pypdf import PdfReader

from worker.bc import is_blocked, odata_text

MAX_DOCUMENT_BYTES = 8 * 1024 * 1024
MAX_EXTRACT_CHARS = 100_000
BC_NUMBER_LENGTH = 20
BC_CATALOG_TEXT_LENGTH = 100
PRICE_LIMIT = Decimal("5")
PRICE_OVERRIDE = "[Price increases approved]"
PRICE_OVERRIDE_ISSUE = "At least one price exceeds BC Last Direct Cost by more than 5%. A price override is required."


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def extract_quote(filename, data):
    """Keep searchable PDF text and spreadsheet rows as evidence in BC's UTF-8 Blob."""
    name = filename.replace("\\", "/").split("/")[-1]
    extension = Path(name).suffix.lower()
    if extension == ".pdf":
        pages = PdfReader(BytesIO(data)).pages
        if len(pages) > 50:
            raise ValueError("PDF files may have up to 50 pages.")
        text = "\n".join(page.extract_text(extraction_mode="layout") or "" for page in pages).strip()
        if not text:
            raise ValueError("The PDF has no selectable text. Upload its Excel or CSV version.")
        result = {"filename": name, "text": text}
    elif extension == ".xlsx":
        workbook = load_workbook(BytesIO(data), read_only=True, data_only=True)
        try:
            result = {
                "filename": name,
                "sheets": [{"name": sheet.title, "rows": budget_rows(sheet.values)}
                           for sheet in workbook.worksheets],
            }
        finally:
            workbook.close()
    elif extension == ".csv":
        try:
            text = data.decode("utf-8-sig")
        except UnicodeDecodeError:
            text = data.decode("cp1252")
        try:
            dialect = csv.Sniffer().sniff(text[:4096], delimiters=",;\t")
        except csv.Error:
            dialect = "excel"
        result = {"filename": name, "sheets": [
            {"name": "CSV", "rows": budget_rows(csv.reader(StringIO(text), dialect))}
        ]}
    else:
        raise ValueError("Upload a PDF, XLSX or CSV file.")
    if "sheets" in result and not any(sheet["rows"] for sheet in result["sheets"]):
        raise ValueError("The spreadsheet is empty.")
    if len(encode(result)) > MAX_EXTRACT_CHARS:
        raise ValueError("The extracted text exceeds the document limit.")
    return result


def budget_rows(rows):
    result, size = [], 0
    for row_no, row in enumerate(rows, 1):
        if row_no > 10_000 or len(row) > 100:
            raise ValueError("Sheets may have up to 10,000 rows and 100 columns.")
        cells = ["" if cell is None else str(cell) for cell in row]
        if any(cells):
            size += len(encode(cells))
            if size > MAX_EXTRACT_CHARS:
                raise ValueError("The extracted rows exceed the document limit.")
            result.append({"row": row_no, "cells": cells})
    return result


def catalog_number(value):
    if not isinstance(value, str):
        return None
    number = value.strip().upper()
    # Both BC catalog numbers are Code[20]. BC validates OData literals
    # against the field length even when a lookup would match no records.
    if number and len(number.encode("utf-16-le", errors="surrogatepass")) <= 2 * BC_NUMBER_LENGTH:
        return number
    return None


def lookup_catalog(bc, entity, text_field, query):
    query = query.strip()
    if not query or len(query.encode("utf-16-le", errors="surrogatepass")) > 2 * BC_CATALOG_TEXT_LENGTH:
        return []
    number = catalog_number(query)
    if number is not None:
        exact = bc.list(entity, **{"$filter": f"no eq {odata_text(number)}", "$top": 1})
        if exact:
            return exact
    # Longer supplier names and item descriptions go directly to their
    # Text[100] fields. Preserve the full phrase for the text search.
    return bc.list(entity, **{"$filter": f"contains({text_field},{odata_text(query)})", "$top": 15})


def lookup_bc_items(bc, query):
    return lookup_catalog(bc, "rfqItems", "description", query)


def lookup_bc_vendors(bc, query):
    return lookup_catalog(bc, "rfqVendors", "name", query)


def decimal_value(raw):
    if isinstance(raw, bool):
        raise ValueError("Expected a decimal value.")
    try:
        value = Decimal(str(raw))
    except (InvalidOperation, ValueError) as exc:
        raise ValueError("Expected a decimal value.") from exc
    if not value.is_finite() or abs(value) > Decimal("1000000000000"):
        raise ValueError("The decimal value is outside supported limits.")
    return value


def master_record(bc, entity, number, cache):
    number = catalog_number(number)
    if number is None:
        return None
    key = (entity, number)
    if key not in cache:
        rows = bc.list(entity, **{"$filter": f"no eq {odata_text(number)}", "$top": 1})
        cache[key] = next((row for row in rows if not is_blocked(row)), None)
    return cache[key]


def reviewed_price_quotes(snapshot, documents):
    """Recover the already-mapped net prices from a price-only comparison."""
    matrix = json.loads(snapshot["comparisonMatrixJson"])
    if matrix.get("issues") != [PRICE_OVERRIDE_ISSUE]:
        raise ValueError("The saved comparison still needs clarification.")

    # The matrix only holds offers that passed the currency and net-price
    # checks. Reassess those offers with current BC vendor and item records.
    currency = matrix["currencyCode"]
    quotes = {}
    for supplier in matrix["suppliers"]:
        key = supplier["key"]
        index = int(key)
        if (not 0 <= index < len(documents) or str(index) != key or key in quotes
                or supplier["filename"] != documents[index]["filename"]):
            raise ValueError("The saved price comparison does not match the uploaded quotes.")
        quotes[key] = {
            "documentIndex": index,
            "vendorNo": supplier["vendorNo"],
            "vendorQuoteNo": supplier.get("vendorQuoteNo", ""),
            "currencyCode": None if currency == "LCY" else currency,
            "pricesIncludeTax": False,
            "lines": [],
        }
    if len(quotes) != len(documents):
        raise ValueError("The saved price comparison is missing suppliers.")
    for row in matrix["rows"]:
        for key, offer in row["offers"].items():
            if key not in quotes:
                raise ValueError("The saved price comparison includes an unrecognized supplier.")
            quotes[key]["lines"].append({
                "itemNo": row["itemNo"], "quotedItem": row["description"],
                "quantity": offer["quantity"], "unitCost": offer["unitCost"],
                "unitOfMeasure": row.get("baseUnitOfMeasure"),
            })
    return {"quotes": list(quotes.values()), "confidence": snapshot["confidenceScore"]}


def assess(bc, documents, extraction, note):
    """Cross-check model claims against BC, then compare equivalent quote baskets."""
    extracted = extraction.get("quotes")
    if not isinstance(extracted, list) or any(not isinstance(quote, dict) for quote in extracted):
        raise ValueError("The model did not return a supplier quote array.")

    # Use each upload's index because suppliers can submit files with identical names.
    by_document = defaultdict(list)
    for quote in extracted:
        index = quote.get("documentIndex")
        if type(index) is int and 0 <= index < len(documents):
            by_document[index].append(quote)

    settings = bc.list("rfqCompanySettings", **{"$top": 1})
    if not settings:
        raise ValueError("Business Central General Ledger Setup is missing.")
    lcy = settings[0].get("localCurrencyCode", "").upper()
    issues, items, suppliers, cache = [], {}, [], {}
    has_alert = False
    for index, doc in enumerate(documents):
        filename = doc["filename"]
        if len(by_document[index]) != 1:
            issues.append(f"{filename}: could not identify one supplier quote.")
            continue
        quote = by_document[index][0]
        vendor = master_record(bc, "rfqVendors", quote.get("vendorNo"), cache)
        if not vendor:
            issues.append(f"{filename}: confirm the BC vendor number.")
        currency = str(quote.get("currencyCode") or "").strip().upper()
        comparable_currency = not currency or currency == lcy
        if not comparable_currency:
            issues.append(f"{filename}: supply a quote in {lcy or 'company currency'} for comparison.")
        net_price = quote.get("pricesIncludeTax") is not True
        if not net_price:
            issues.append(f"{filename}: provide prices excluding tax.")
        lines = quote.get("lines")
        supplier = {
            "key": str(index), "filename": filename,
            "vendorNo": vendor["no"] if vendor else "",
            "vendorName": vendor["name"] if vendor else filename,
            "vendorQuoteNo": str(quote.get("vendorQuoteNo") or ""),
            "lines": {},
        }
        suppliers.append(supplier)
        if not isinstance(lines, list) or not lines:
            issues.append(f"{filename}: confirm the quoted items and prices.")
            continue
        for line in lines:
            if not isinstance(line, dict):
                issues.append(f"{filename}: one quoted row could not be read.")
                continue
            description = str(line.get("quotedItem") or line.get("itemNo") or "Unidentified row")
            label = f"{filename} / {description}"
            item = master_record(bc, "rfqItems", line.get("itemNo"), cache)
            if not item:
                issues.append(f"{label}: provide the exact BC item number.")
                continue
            item_no = item["no"]
            baseline = decimal_value(item["lastDirectCost"])
            uom = str(line.get("unitOfMeasure") or "").strip().upper()
            base_uom = (item.get("baseUnitOfMeasure") or "").strip().upper()
            items[item_no] = {"itemNo": item_no, "description": item["description"],
                              "historicalCost": float(baseline), "baseUnitOfMeasure": base_uom}
            if uom and uom != base_uom:
                issues.append(f"{label}: confirm the price per BC base unit ({base_uom}).")
                continue
            try:
                quantity = decimal_value(line.get("quantity"))
                cost = decimal_value(line.get("unitCost"))
                if quantity <= 0 or cost < 0:
                    raise ValueError("Quantity must be positive and cost nonnegative.")
            except ValueError:
                issues.append(f"{label}: verify the quoted quantity and unit cost.")
                continue
            if not comparable_currency or not net_price:
                continue
            variance = (cost - baseline) * 100 / baseline if baseline > 0 else None
            alert = variance is not None and variance > PRICE_LIMIT
            has_alert |= alert
            if item_no in supplier["lines"]:
                issues.append(f"{label}: clarify the duplicate line for {item_no}.")
                continue
            supplier["lines"][item_no] = {
                "quantity": quantity, "unitCost": cost, "variance": variance, "priceAlert": alert,
            }

    # Totals only rank suppliers quoting every item at the same quantities.
    # Otherwise a partial offer could win solely by omitting expensive lines.
    rows = []
    for item_no, item in items.items():
        offers = {s["key"]: s["lines"][item_no] for s in suppliers if item_no in s["lines"]}
        quantities = {offer["quantity"] for offer in offers.values()}
        if len(quantities) > 1:
            issues.append(f"{item_no}: resolve the different quoted quantities.")
        line_winner = min(offers, key=lambda key: offers[key]["unitCost"]) if offers and len(quantities) == 1 else None
        rows.append({
            **item, "winningSupplierKey": line_winner,
            "offers": {key: {k: float(v) if isinstance(v, Decimal) else v for k, v in offer.items()}
                       for key, offer in offers.items()},
        })

    candidates = []
    for supplier in suppliers:
        lines = supplier["lines"]
        if supplier["vendorNo"] and items and lines.keys() == items.keys():
            supplier["totalCost"] = sum(line["quantity"] * line["unitCost"] for line in lines.values())
            candidates.append(supplier)
    winner = min(candidates, key=lambda supplier: (supplier["totalCost"], supplier["vendorNo"])) if candidates else None
    if not winner:
        issues.append("No identified BC vendor quoted the full basket.")
    if has_alert and not note.startswith(PRICE_OVERRIDE + "\n"):
        issues.append(PRICE_OVERRIDE_ISSUE)
    matrix = {
        "currencyCode": lcy or "LCY",
        "suppliers": [{"key": s["key"], "vendorNo": s["vendorNo"], "vendorName": s["vendorName"],
                       "filename": s["filename"], "vendorQuoteNo": s["vendorQuoteNo"],
                       "totalCost": float(s["totalCost"]) if "totalCost" in s else None}
                      for s in suppliers],
        "rows": rows, "issues": issues,
        "winningSupplierKey": winner["key"] if winner and not issues else None,
    }
    proposal = {}
    if not issues:
        proposal = {
            "vendorNo": winner["vendorNo"],
            "vendorQuoteNo": winner["vendorQuoteNo"] if len(winner["vendorQuoteNo"]) <= 35 else "",
            "lines": [{"itemNo": item, "quantity": float(line["quantity"]), "unitCost": float(line["unitCost"])}
                      for item, line in winner["lines"].items()],
        }
    decision = " ".join(issues) if issues else (
        f"{winner['vendorName']} has the lowest total among complete quotes."
    )
    try:
        confidence = float(decimal_value(extraction.get("confidence", 0)))
    except ValueError:
        confidence = 0.0
    return {
        "status": "InterventionRequired" if issues else "PendingReview",
        "selectedVendorNo": proposal.get("vendorNo", ""),
        "hasPriceAlert": has_alert, "confidenceScore": min(1.0, max(0.0, confidence)),
        "agentReasoning": decision[:2048], "errorMessage": "",
        "comparisonMatrixJson": encode(matrix), "proposedPoJson": encode(proposal),
    }

