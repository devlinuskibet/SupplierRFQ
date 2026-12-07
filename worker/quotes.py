"""Turn uploaded documents into evidence and compare offers using BC data.

Extraction proposes matches. This module verifies those matches and applies
the pricing rules before returning a review and a possible purchase proposal.
"""

import csv
import json
import os
from collections import defaultdict
from datetime import date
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
    """Serialize evidence and proposals as compact JSON for BC text fields."""
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def extract_quote(filename, data):
    """Keep searchable PDF text and spreadsheet rows as evidence in BC's UTF-8 Blob."""
    name = filename.replace("\\", "/").split("/")[-1]
    extension = Path(name).suffix.lower()
    if extension == ".pdf":
        pages = PdfReader(BytesIO(data)).pages
        if len(pages) > 50:
            raise ValueError("PDF files may have up to 50 pages.")
        page_text = [{"page": number, "text": page.extract_text(extraction_mode="layout") or ""}
                     for number, page in enumerate(pages, 1)]
        if not any(page["text"].strip() for page in page_text):
            raise ValueError("The PDF has no selectable text. Upload its Excel or CSV version.")
        result = {"filename": name, "pages": page_text}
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
    """Keep sheet row numbers for evidence links and bound extraction size."""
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
    """Normalize a candidate code to the size supported by BC catalog fields."""
    if not isinstance(value, str):
        return None
    number = value.strip().upper()
    # Both BC catalog numbers are Code[20]. BC validates OData literals
    # against the field length even when a lookup would match no records.
    if number and len(number.encode("utf-16-le", errors="surrogatepass")) <= 2 * BC_NUMBER_LENGTH:
        return number
    return None


def lookup_catalog(bc, entity, text_field, query):
    """Try an exact BC code first, then search the catalog's descriptive field."""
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
    """Look up potential item matches by BC item number or description."""
    return lookup_catalog(bc, "rfqItems", "description", query)


def lookup_bc_vendors(bc, query):
    """Look up potential suppliers by BC vendor number or name."""
    return lookup_catalog(bc, "rfqVendors", "name", query)


def decimal_value(raw):
    """Convert a price or quantity to a finite decimal for purchasing calculations."""
    if isinstance(raw, bool):
        raise ValueError("Expected a decimal value.")
    try:
        value = Decimal(str(raw))
    except (InvalidOperation, ValueError) as exc:
        raise ValueError("Expected a decimal value.") from exc
    if not value.is_finite() or abs(value) > Decimal("1000000000000"):
        raise ValueError("The decimal value is outside supported limits.")
    return value


def quote_number(raw, default=0, maximum=Decimal("1000000000000")):
    """Read an optional nonnegative quote term with a field-specific bound."""
    value = decimal_value(default if raw is None else raw)
    if not 0 <= value <= maximum:
        raise ValueError("A quote amount, quantity, or discount is outside supported limits.")
    return value


def source_reference(document, pointer):
    """Build the reviewer-visible excerpt from an actual page or sheet row."""
    if not isinstance(pointer, dict):
        return None
    for page in document.get("pages", []):
        if type(pointer.get("page")) is int and pointer["page"] == page["page"]:
            return {"label": f"page {page['page']}", "text": page["text"][:3000]}
    for sheet in document.get("sheets", []):
        if pointer.get("sheet") != sheet["name"] or type(pointer.get("row")) is not int:
            continue
        for row in sheet["rows"]:
            if pointer["row"] == row["row"]:
                return {"label": f"{sheet['name']}, row {row['row']}", "text": " | ".join(row["cells"])[:1000]}
    return None


def master_record(bc, entity, number, cache):
    """Verify a proposed match and reuse the result for this assessment."""
    number = catalog_number(number)
    if number is None:
        return None
    key = (entity, number)
    if key not in cache:
        rows = bc.list(entity, **{"$filter": f"no eq {odata_text(number)}", "$top": 1})
        cache[key] = next((row for row in rows if not is_blocked(row) and not row.get("purchasingBlocked")), None)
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


def effective_rate(bc, currency, lcy, as_of, cache):
    """Find the BC rate effective on the comparison date for one quote currency."""
    if not currency or currency == lcy:
        return Decimal(1)
    if len(currency) > 10:
        raise ValueError("Verify the currency code.")
    key = ("exchangeRate", currency)
    if key not in cache:
        records = bc.list("rfqCurrencyRates", **{
            "$filter": f"currencyCode eq {odata_text(currency)} and startingDate le {as_of}",
            "$orderby": "startingDate desc", "$top": 1,
        })
        cache[key] = quote_number(records[0]["localAmountPerUnit"]) if records else Decimal(0)
    if cache[key] <= 0:
        raise ValueError(f"No BC exchange rate for {currency} on {as_of}.")
    return cache[key]


def unit_factor(bc, item_no, uom, base_uom, cache):
    """Read how many base units BC counts in one unit of the quoted measure."""
    if not uom or uom == base_uom:
        return Decimal(1)
    if len(uom) > 10:
        raise ValueError(f"Verify the BC unit of measure for {item_no}.")
    key = ("uom", item_no, uom)
    if key not in cache:
        records = bc.list("rfqItemUnitsOfMeasure", **{
            "$filter": f"itemNo eq {odata_text(item_no)} and code eq {odata_text(uom)}", "$top": 1,
        })
        cache[key] = quote_number(records[0]["quantityPerUnit"]) if records else Decimal(0)
    if cache[key] <= 0:
        raise ValueError(f"BC has no {uom} unit of measure for {item_no}.")
    return cache[key]


def active_agreement(bc, item, vendor_no, base_quantity, as_of, lcy, cache):
    """Find the lowest applicable BC agreement cost per base unit."""
    item_no = item["no"]
    key = ("agreement", item_no)
    if key not in cache:
        cache[key] = bc.list("rfqPurchasePrices", **{"$filter": f"itemNo eq {odata_text(item_no)}"})
    base_uom = item.get("baseUnitOfMeasure") or ""
    prices, discounts = [], []
    # Agreement terms must apply to the vendor, work date, and quantity.
    # Convert the agreement quantity break and cost with the same BC units.
    for line in cache[key]:
        source = line["sourceType"].lower().replace("_x0020_", "").replace("_", "").replace(" ", "")
        specific_vendor = source == "vendor" and line["sourceNo"] == vendor_no
        if not (specific_vendor or source == "allvendors") or line["variantCode"]:
            continue
        if line["startingDate"] not in (None, "", "0001-01-01") and line["startingDate"] > as_of:
            continue
        if line["endingDate"] not in (None, "", "0001-01-01") and line["endingDate"] < as_of:
            continue
        try:
            uom = line["unitOfMeasureCode"]
            factor = unit_factor(bc, item_no, uom, base_uom, cache)
            if base_quantity < decimal_value(line["minimumQuantity"]) * factor:
                continue
            rate = effective_rate(bc, line["currencyCode"], lcy, as_of, cache)
            discount = quote_number(line["lineDiscountPct"], maximum=100)
            amount_type = line["amountType"].lower().replace("_", "")
            if amount_type in {"discount", "any"} and discount:
                discounts.append((discount, line["currencyCode"], uom))
            if amount_type in {"price", "any"} and line.get("canCompareUnitCost", True):
                cost = quote_number(line.get("netUnitCost", line["unitCost"])) * rate / factor
                prices.append((cost, discount, line))
        except ValueError:
            continue
    if not prices:
        return None
    choices = []
    for cost, discount, line in prices:
        # A matching standalone discount can apply when the price permits it.
        if line["allowLineDiscount"]:
            applicable_discounts = (amount for amount, currency, uom in discounts
                                    if currency in ("", line["currencyCode"])
                                    and uom in ("", line["unitOfMeasureCode"]))
            discount = max(discount, max(applicable_discounts, default=0))
        choices.append((cost * (1 - discount / 100), line))
    cost, line = min(choices, key=lambda choice: (choice[0], choice[1]["priceListCode"]))
    return {"priceListCode": line["priceListCode"], "unitCost": float(cost),
            "minimumQuantity": line["minimumQuantity"], "unitOfMeasure": line["unitOfMeasureCode"] or base_uom}


def assess(bc, documents, extraction, note):
    """Cross-check model claims against BC, then compare equivalent quote baskets."""
    extracted = extraction.get("quotes")
    if not isinstance(extracted, list) or any(not isinstance(quote, dict) for quote in extracted):
        raise ValueError("The model did not return a supplier quote array.")

    # Use upload position to associate model output with the original evidence.
    # Suppliers can submit files that share a filename.
    by_document = defaultdict(list)
    for quote in extracted:
        index = quote.get("documentIndex")
        if type(index) is int and 0 <= index < len(documents):
            by_document[index].append(quote)

    settings = bc.list("rfqCompanySettings", **{"$top": 1})
    if not settings:
        raise ValueError("Business Central General Ledger Setup is missing.")
    lcy = settings[0].get("localCurrencyCode", "").upper()
    as_of = settings[0].get("purchasingWorkDate") or date.today().isoformat()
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
        lines = quote.get("lines")
        supplier = {
            "key": str(index), "filename": filename,
            "vendorNo": vendor["no"] if vendor else "",
            "vendorName": vendor["name"] if vendor else filename,
            "vendorQuoteNo": str(quote.get("vendorQuoteNo") or ""),
            "currencyCode": "" if currency == lcy else currency,
            "lines": {},
        }
        suppliers.append(supplier)
        # A supplier's currency and tax treatment apply across its quote.
        try:
            rate = effective_rate(bc, currency, lcy, as_of, cache)
            vat_factor = Decimal(1)
            if quote.get("pricesIncludeTax") is True:
                if quote.get("taxPct") is None:
                    raise ValueError("Supply the VAT percentage, or prices excluding VAT.")
                vat_factor += quote_number(quote["taxPct"], maximum=100) / 100
            freight = quote_number(quote.get("freight")) / vat_factor
        except ValueError as error:
            issues.append(f"{filename}: {error}")
            continue
        supplier["freight"] = freight
        supplier["freightLocal"] = freight * rate
        if quote.get("commercialNote"):
            issues.append(f"{filename}: clarify the commercial terms ({str(quote['commercialNote'])[:200]}).")
        if not isinstance(lines, list) or not lines:
            issues.append(f"{filename}: confirm the quoted items and prices.")
            continue
        for line in lines:
            if not isinstance(line, dict):
                issues.append(f"{filename}: one quoted row could not be read.")
                continue
            description = str(line.get("quotedItem") or line.get("itemNo") or "Unidentified row")
            evidence = source_reference(doc, line.get("evidence"))
            label = f"{filename} / {description}" + (f" ({evidence['label']})" if evidence else "")
            item = master_record(bc, "rfqItems", line.get("itemNo"), cache)
            if not item:
                issues.append(f"{label}: provide the exact BC item number.")
                continue
            item_no = item["no"]
            baseline = decimal_value(item["lastDirectCost"])
            base_uom = (item.get("baseUnitOfMeasure") or "").strip().upper()
            uom = str(line.get("unitOfMeasure") or base_uom).strip().upper()
            items[item_no] = {"itemNo": item_no, "description": item["description"],
                              "historicalCost": float(baseline), "baseUnitOfMeasure": base_uom}
            try:
                factor = unit_factor(bc, item_no, uom, base_uom, cache)
                quantity = decimal_value(line.get("quantity"))
                cost = decimal_value(line.get("unitCost")) / vat_factor
                discount = quote_number(line.get("discountPct"), maximum=100)
                minimum = quote_number(line.get("minimumQuantity"))
                if quantity <= 0 or cost < 0 or quantity < minimum:
                    raise ValueError("Verify the quoted price, quantity and quantity break.")
            except ValueError as error:
                issues.append(f"{label}: {error}")
                continue
            # Preserve the original order units and net quoted cost for the
            # proposal. Base units and local currency are for comparison.
            base_quantity = quantity * factor
            net_cost = cost * (1 - discount / 100) * rate / factor
            variance = (net_cost - baseline) * 100 / baseline if baseline > 0 else None
            alert = variance is not None and variance > PRICE_LIMIT
            has_alert |= alert
            if item_no in supplier["lines"]:
                issues.append(f"{label}: clarify the duplicate line for {item_no}.")
                continue
            supplier["lines"][item_no] = {
                "quantity": quantity, "baseQuantity": base_quantity, "quotedUnitCost": cost,
                "unitCost": net_cost, "discountPct": discount, "unitOfMeasure": uom,
                "currencyCode": currency or lcy or "LCY", "variance": variance, "priceAlert": alert,
                "agreement": active_agreement(bc, item, vendor["no"], base_quantity, as_of, lcy, cache) if vendor else None,
                "evidence": evidence,
            }

    # Totals only rank suppliers quoting every item at the same quantities.
    # Otherwise a partial offer could win solely by omitting expensive lines.
    rows = []
    for item_no, item in items.items():
        offers = {s["key"]: s["lines"][item_no] for s in suppliers if item_no in s["lines"]}
        quantities = {offer["baseQuantity"] for offer in offers.values()}
        if len(quantities) > 1:
            issues.append(f"{item_no}: resolve the different quoted quantities.")
        line_winner = min(offers, key=lambda key: offers[key]["unitCost"]) if offers and len(quantities) == 1 else None
        rows.append({
            **item, "winningSupplierKey": line_winner,
            "offers": {key: {k: float(v) if isinstance(v, Decimal) else v for k, v in offer.items()}
                       for key, offer in offers.items()},
        })

    # Rank the complete baskets by landed cost, including supplier freight.
    candidates = []
    for supplier in suppliers:
        lines = supplier["lines"]
        if supplier["vendorNo"] and items and lines.keys() == items.keys():
            supplier["totalCost"] = supplier["freightLocal"] + sum(
                line["baseQuantity"] * line["unitCost"] for line in lines.values()
            )
            candidates.append(supplier)
    winner = min(candidates, key=lambda supplier: (supplier["totalCost"], supplier["vendorNo"])) if candidates else None
    freight_account = catalog_number(os.getenv("BC_FREIGHT_GL_ACCOUNT", ""))
    if not winner:
        issues.append("No identified BC vendor quoted the full basket.")
    elif winner["freight"] and not freight_account:
        issues.append("Configure BC_FREIGHT_GL_ACCOUNT to put the winning quote's freight on the order.")
    if has_alert and not note.startswith(PRICE_OVERRIDE + "\n"):
        issues.append(PRICE_OVERRIDE_ISSUE)
    matrix = {
        "currencyCode": lcy or "LCY",
        "asOfDate": as_of,
        "suppliers": [{"key": s["key"], "vendorNo": s["vendorNo"], "vendorName": s["vendorName"],
                       "filename": s["filename"], "vendorQuoteNo": s["vendorQuoteNo"],
                       "freightLocal": float(s.get("freightLocal", 0)),
                       "totalCost": float(s["totalCost"]) if "totalCost" in s else None}
                      for s in suppliers],
        "rows": rows, "issues": issues,
        "winningSupplierKey": winner["key"] if winner and not issues else None,
    }
    # The browser can display the matrix during intervention. A purchase
    # proposal becomes available once all assessment issues are resolved.
    proposal = {}
    if not issues:
        proposal = {
            "vendorNo": winner["vendorNo"],
            "currencyCode": winner["currencyCode"],
            "vendorQuoteNo": winner["vendorQuoteNo"] if len(winner["vendorQuoteNo"]) <= 35 else "",
            "lines": [{"itemNo": item, "quantity": float(line["quantity"]), "unitCost": float(line["quotedUnitCost"]),
                       "unitOfMeasure": line["unitOfMeasure"], "discountPct": float(line["discountPct"])}
                      for item, line in winner["lines"].items()],
        }
        if winner["freight"]:
            proposal.update(freightCost=float(winner["freight"]), freightAccount=freight_account)
    decision = " ".join(issues) if issues else (
        f"{winner['vendorName']} has the lowest landed cost among complete quotes."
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

