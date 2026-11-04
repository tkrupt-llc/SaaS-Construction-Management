"""Reading and writing cost code spreadsheets (Task 7.2).

The import template and the export share one layout: Code, Name, Parent code,
Active. Validation of the rows themselves happens in fn_import_cost_codes; this
module only turns a file into rows and rows into a workbook.
"""
import csv
import io
import zipfile

from openpyxl import Workbook, load_workbook
from openpyxl.utils.exceptions import InvalidFileException

COLUMNS = ("Code", "Name", "Parent code", "Active")
MAX_ROWS = 2000
MAX_BYTES = 2 * 1024 * 1024
TEXT = "@"   # Excel's text format: keeps "01" from becoming 1

_TRUE = {"yes", "y", "true", "1"}
_FALSE = {"no", "n", "false", "0"}


def _text(value) -> str | None:
    """A cell as text. Excel stores codes typed as 5 or 5.0 as numbers: give them back as "5"."""
    if value is None:
        return None
    if isinstance(value, bool):
        return "yes" if value else "no"
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    return str(value)


def _active(value) -> bool | None:
    """True for blank or yes/true/1, False for no/false/0, None for anything else."""
    if value is None or (isinstance(value, str) and not value.strip()):
        return True
    if isinstance(value, bool):
        return value
    text = _text(value).strip().lower()
    return True if text in _TRUE else False if text in _FALSE else None


def _table(filename: str, data: bytes) -> list[list]:
    name = filename.lower()
    if name.endswith(".xlsx"):
        try:
            book = load_workbook(io.BytesIO(data), read_only=True, data_only=True)
        except (InvalidFileException, zipfile.BadZipFile, KeyError, OSError) as exc:
            raise ValueError("This file could not be read as an Excel workbook") from exc
        return [list(row) for row in book.worksheets[0].iter_rows(values_only=True)]
    if name.endswith(".csv"):
        try:
            text = data.decode("utf-8-sig")   # Excel's "CSV UTF-8" starts with a byte-order mark
        except UnicodeDecodeError as exc:
            raise ValueError("Save the CSV file as UTF-8 and try again") from exc
        try:
            dialect = csv.Sniffer().sniff(text[:4096], delimiters=",;\t")
        except csv.Error:
            dialect = csv.excel
        return [list(row) for row in csv.reader(io.StringIO(text), dialect)]
    raise ValueError("Upload an Excel (.xlsx) or CSV file")


def read_rows(filename: str, data: bytes) -> list[dict]:
    """The file's rows as {row_number, code, name, parent_code?, is_active?}; blank rows are skipped.
    parent_code and is_active are present only when the file has that column.

    Raises ValueError, with a message for the user, for a file that is too large, of
    the wrong type, without Code and Name columns, or with more than MAX_ROWS rows."""
    if len(data) > MAX_BYTES:
        raise ValueError("The file is larger than 2 MB")
    table = _table(filename, data)
    if not table:
        raise ValueError("The file is empty")
    header = [(_text(h) or "").strip().lower() for h in table[0]]
    index = {name.lower(): header.index(name.lower()) for name in COLUMNS if name.lower() in header}
    if "code" not in index or "name" not in index:
        raise ValueError("The file needs a Code and a Name column")

    def cell(row: list, column: str):
        i = index.get(column)
        return row[i] if i is not None and i < len(row) else None

    rows = []
    for number, row in enumerate(table[1:], start=2):
        if all(v is None or (isinstance(v, str) and not v.strip()) for v in row):
            continue
        item = {"row_number": number, "code": _text(cell(row, "code")), "name": _text(cell(row, "name"))}
        # A column the file does not have is left out, so existing codes keep that value.
        if "parent code" in index:
            item["parent_code"] = _text(cell(row, "parent code"))
        if "active" in index:
            item["is_active"] = _active(cell(row, "active"))
        rows.append(item)
        if len(rows) > MAX_ROWS:
            raise ValueError("A file can hold at most 2,000 rows")
    return rows


def build_workbook(rows: list[dict]) -> bytes:
    """A workbook in the import layout. rows: {code, name, parent_code, is_active}."""
    book = Workbook()
    sheet = book.active
    sheet.title = "Cost codes"
    sheet.append(list(COLUMNS))
    for row in rows:
        sheet.append([row["code"], row["name"], row.get("parent_code"), "yes" if row["is_active"] else "no"])
    # Text format on the code columns, for these rows and for rows people add later.
    for column in ("A", "C"):
        sheet.column_dimensions[column].number_format = TEXT
        for (cell,) in sheet.iter_rows(min_row=2, min_col=ord(column) - 64, max_col=ord(column) - 64):
            cell.number_format = TEXT
    for column, width in zip("ABCD", (14, 40, 14, 8)):
        sheet.column_dimensions[column].width = width
    out = io.BytesIO()
    book.save(out)
    return out.getvalue()
