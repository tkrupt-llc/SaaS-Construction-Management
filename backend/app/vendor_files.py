"""Reading and writing vendor spreadsheets (onboarding).

read_vendors turns a file into rows to preview and the vendors to add. A company
already on the list is skipped; rows with the same company name are one vendor
with several contacts.
"""
import io
from datetime import date, datetime

from openpyxl import Workbook

from .cost_code_files import MAX_BYTES, MAX_ROWS, TEXT, _table, _text
from .schemas.vendors import EMAIL

COLUMNS = ("Company name", "Contact name", "Email", "Phone", "Trades", "Address", "City", "State", "ZIP code",
           "License number", "License expires", "Insurance expires")
# Plain text columns, the vendor field each fills and its longest value.
_FIELDS = {"address": ("address", 500), "city": ("city", 100), "state": ("state", 50), "zip code": ("zip_code", 20),
           "license number": ("license_number", 80)}
_DATES = {"license expires": "license_expires_on", "insurance expires": "insurance_expires_on"}


def _date(value) -> str | None:
    """An ISO date, None for a blank cell. ValueError when it is not a date."""
    if value is None or (isinstance(value, str) and not value.strip()):
        return None
    if isinstance(value, datetime):
        return value.date().isoformat()
    if isinstance(value, date):
        return value.isoformat()
    for form in ("%Y-%m-%d", "%m/%d/%Y", "%m/%d/%y"):
        try:
            return datetime.strptime(str(value).strip(), form).date().isoformat()
        except ValueError:
            continue
    raise ValueError


def read_vendors(filename: str, data: bytes, existing: list[str], trades: dict[str, str]) -> dict:
    """{rows, vendors, added, skipped, errors}. existing: company names on the list;
    trades: lower-case name -> id. ValueError, for the user, when the file can't be read."""
    if len(data) > MAX_BYTES:
        raise ValueError("The file is larger than 2 MB")
    table = _table(filename, data)
    if not table:
        raise ValueError("The file is empty")
    header = [(_text(h) or "").strip().lower() for h in table[0]]
    if "company name" not in header:
        raise ValueError("The file needs a Company name column")
    have = {name.strip().lower() for name in existing}
    rows: list[dict] = []
    vendors: dict[str, dict] = {}

    for number, line in enumerate(table[1:], start=2):
        if all(v is None or (isinstance(v, str) and not v.strip()) for v in line):
            continue
        if len(rows) >= MAX_ROWS:
            raise ValueError("A file can hold at most 2,000 rows")

        def raw(column: str):
            i = header.index(column) if column in header else -1
            return line[i] if 0 <= i < len(line) else None

        def cell(column: str) -> str:
            return (_text(raw(column)) or "").strip()

        name, email, contact, phone = cell("company name"), cell("email").lower(), cell("contact name"), cell("phone")
        errors, notes = [], []
        fields: dict = {}
        if not name:
            errors.append("Company name is required")
        elif len(name) > 255:
            errors.append("Company name is too long")
        for column, (field, longest) in _FIELDS.items():
            if len(cell(column)) > longest:
                errors.append(f"{column.capitalize()} is too long")
            elif cell(column):
                fields[field] = cell(column)
        for column, field in _DATES.items():
            try:
                if (value := _date(raw(column))):
                    fields[field] = value
            except ValueError:
                errors.append(f"{column.capitalize()} is not a date, such as 2027-06-30")
        if email and not EMAIL.fullmatch(email):
            errors.append("Email is not valid")
        if len(contact) > 255 or len(email) > 255 or len(phone) > 50:
            errors.append("Contact name, email or phone is too long")
        if contact and not email:
            notes.append("Contact left out: no email")
        ids = []
        for trade in (t.strip() for t in cell("trades").replace(";", ",").split(",")):
            if trade and trade.lower() in trades:
                ids.append(trades[trade.lower()])
            elif trade:
                notes.append(f"Trade not on your list: {trade}")

        key = name.lower()
        row = {"row_number": number, "name": name or None, "contact": contact or email or None,
               "action": "add", "error": None, "note": "; ".join(notes) or None}
        if errors:
            row |= {"action": "error", "error": "; ".join(errors)}
        elif key in have:
            row |= {"action": "skip", "note": "Already on your list"}
        else:
            vendor = vendors.setdefault(key, {"company_name": name, "trade_ids": [], "contacts": []})
            vendor.update({f: v for f, v in fields.items() if f not in vendor})
            vendor["trade_ids"] += [i for i in ids if i not in vendor["trade_ids"]]
            if email and not any(c["email"] == email for c in vendor["contacts"]):
                vendor["contacts"].append({"full_name": contact or email, "email": email, "phone": phone or None,
                                           "is_primary": not vendor["contacts"]})
            elif phone and "phone" not in vendor:
                vendor["phone"] = phone
        rows.append(row)

    return {"rows": rows, "vendors": list(vendors.values()), "added": len(vendors),
            "skipped": sum(r["action"] == "skip" for r in rows), "errors": sum(r["action"] == "error" for r in rows)}


def build_template() -> bytes:
    """An empty workbook in the import layout."""
    book = Workbook()
    sheet = book.active
    sheet.title = "Vendors"
    sheet.append(list(COLUMNS))
    for i, title in enumerate(COLUMNS):
        column = sheet.column_dimensions[chr(65 + i)]
        column.width = 30 if i == 0 else 20
        if title in ("Phone", "ZIP code", "License number"):
            column.number_format = TEXT
    out = io.BytesIO()
    book.save(out)
    return out.getvalue()
