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
