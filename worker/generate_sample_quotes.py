"""Generate two PDF quotes and an Excel price list from the live BC280 company."""

from decimal import Decimal, ROUND_HALF_UP
from pathlib import Path

from openpyxl import Workbook
from pypdf import PdfWriter
from pypdf.generic import DecodedStreamObject, DictionaryObject, NameObject

from worker.bc import BusinessCentral, is_blocked
from worker.quotes import decimal_value

OUTPUT = Path(__file__).resolve().parents[1] / "sample_quotes"
HEADINGS = ["Item No.", "Description", "Quantity", "Unit of measure", "Unit cost"]


def write_pdf(path, lines):
    """Write a supplier sample with selectable text for the PDF upload path."""
    # Use a standard PDF font and a selectable text layer. This exercises the
    # same pypdf path a supplier's searchable PDF uses without another dependency.
    writer = PdfWriter()
    page = writer.add_blank_page(width=612, height=792)
    font = DictionaryObject({
        NameObject("/Type"): NameObject("/Font"),
        NameObject("/Subtype"): NameObject("/Type1"),
        NameObject("/BaseFont"): NameObject("/Courier"),
        NameObject("/Encoding"): NameObject("/WinAnsiEncoding"),
    })
    page[NameObject("/Resources")] = DictionaryObject({
        NameObject("/Font"): DictionaryObject({NameObject("/F1"): font}),
    })
    commands = ["BT", "/F1 9 Tf", "14 TL", "32 744 Td"]
    for line in lines:
        text = line.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
        commands += [f"({text}) Tj", "T*"]
    stream = DecodedStreamObject()
    stream.set_data(("\n".join(commands) + "\nET\n").encode("cp1252", errors="replace"))
    page.replace_contents(stream)
    writer.write(path)


def write_xlsx(path, metadata, rows):
    """Write the same quote structure into a workbook for the Excel upload path."""
    workbook = Workbook()
    sheet = workbook.active
    sheet.title = "Supplier Price List"
    for title in metadata:
        sheet.append([title])
    sheet.append(HEADINGS)
    for number, description, quantity, uom, cost in rows:
        sheet.append([number, description, quantity, uom, float(cost)])
        sheet.cell(sheet.max_row, 5).number_format = "0.0000"
    for column, width in zip("ABCDE", [24, 42, 14, 20, 16]):
        sheet.column_dimensions[column].width = width
    workbook.save(path)
    workbook.close()


def main():
    """Read sample master data from BC and write three quotes locally."""
    bc = BusinessCentral()
    items = [
        item for item in bc.list("rfqItems", **{"$filter": "lastDirectCost gt 0", "$orderby": "no"})
        if not is_blocked(item) and decimal_value(item["lastDirectCost"]) >= Decimal("0.10")
    ][:2]
    vendors = [vendor for vendor in bc.list("rfqVendors", **{"$orderby": "no"}) if not is_blocked(vendor)][:3]
    if len(items) < 2 or len(vendors) < 3:
        raise SystemExit("Sample generation needs two active items with historical costs and three active vendors.")
    setup = bc.list("rfqCompanySettings", **{"$top": 1})
    currency = setup[0]["localCurrencyCode"] if setup else ""
    OUTPUT.mkdir(exist_ok=True)

    # Vary the offers so the buyer can see both a price increase and a quote
    # with a description that needs matching to the BC catalog.
    for index, (letter, vendor, factors) in enumerate(zip(
        "ABC", vendors, [("0.98", "1.01"), ("1.12", "0.99"), ("1.02", "1.02")]
    )):
        rows = []
        for item_index, (item, factor) in enumerate(zip(items, factors)):
            code, description = item["no"], item["description"]
            if letter == "C" and item_index == 1:
                # Remove the code to exercise description-based lookup.
                description = description.replace(",", " ").strip().lower() + " (shop stock)"
                code = ""
            cost = (decimal_value(item["lastDirectCost"]) * Decimal(factor)).quantize(
                Decimal("0.0001"), rounding=ROUND_HALF_UP,
            )
            rows.append((code, description, 10, item["baseUnitOfMeasure"], cost))
        metadata = [
            f"Supplier: {vendor['name']}", f"BC Vendor No.: {vendor['no']}",
            f"Quote Ref.: DEMO-{letter}", "Unit prices exclude VAT.",
        ]
        if currency:
            metadata.append(f"Currency: {currency}")
        if index == 1:
            path = OUTPUT / "VendorB_PriceList.xlsx"
            write_xlsx(path, metadata, rows)
        else:
            path = OUTPUT / f"Vendor{letter}_Quote.pdf"
            tabular = [" | ".join(HEADINGS)] + [" | ".join(map(str, row)) for row in rows]
            write_pdf(path, metadata + [""] + tabular)
        print(path)


if __name__ == "__main__":
    main()

