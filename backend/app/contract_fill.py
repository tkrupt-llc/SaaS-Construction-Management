"""Fills a company's Word contract template with a contract's details.

Placeholders are written in the document as {{name}}. Word often splits typed text
into several runs, so each paragraph is read whole; a paragraph with a placeholder
keeps the formatting of its first run. A paragraph holding only {{lines}} becomes a
table of the contract's budget lines. Unknown placeholders are left as they are."""
import io
import re
from copy import deepcopy
from datetime import date
from decimal import Decimal

from docx import Document
from docx.text.paragraph import Paragraph

PLACEHOLDER = re.compile(r"{{\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*}}")
LINES = re.compile(r"^\s*{{\s*lines\s*}}\s*$")

# Shown on the Templates page, so people know what they can write.
FIELDS = {
    "contract_number": "Contract number, such as CON-0001",
    "contract_type": "Subcontract or Purchase order",
    "title": "Contract title",
    "organization_name": "Your company",
    "project_name": "Project",
    "vendor_name": "Vendor",
    "vendor_address": "Vendor's address",
    "vendor_contact": "Vendor's primary contact",
    "vendor_email": "Primary contact's email",
    "amount": "Contract amount, with currency",
    "scope": "Scope of work",
    "retention_rate": "Retention, such as 10%",
    "payment_terms_days": "Payment terms in days",
    "warranty_months": "Warranty in months",
    "delay_penalty": "Delay penalty per day, with currency (blank when there is none)",
    "start_date": "Start date",
    "end_date": "End date",
    "today": "Today's date",
    "lines": "On a line of its own: a table of budget lines and amounts",
}


def money(amount, currency: str) -> str:
    return f"{Decimal(str(amount)):,.2f} {currency}"


def day(value: str | None) -> str:
    if not value:
        return ""
    d = date.fromisoformat(str(value)[:10])
    return f"{d:%b} {d.day}, {d.year}"


def values_for(contract: dict, extra: dict) -> dict[str, str]:
    """Placeholder values from fn_contract's JSON and the organization, project and vendor."""
    rate = contract.get("retention_rate")
    return {
        "contract_number": contract["contract_number"],
        "contract_type": {"subcontract": "Subcontract", "purchase_order": "Purchase order"}[contract["contract_type"]],
        "title": contract.get("title") or "",
        "amount": money(contract["amount"], contract["currency"]),
        "scope": contract.get("scope") or "",
        "retention_rate": "" if rate is None else f"{Decimal(str(rate)).normalize():f}%",
        "payment_terms_days": "" if contract.get("payment_terms_days") is None else str(contract["payment_terms_days"]),
        "warranty_months": "" if contract.get("warranty_months") is None else str(contract["warranty_months"]),
        "delay_penalty": money(contract["delay_penalty_per_day"], contract["currency"])
                         if contract.get("delay_penalty_per_day") else "",
        "start_date": day(contract.get("start_date")),
        "end_date": day(contract.get("end_date")),
        "vendor_name": contract["vendor_name"],
        "today": day(date.today().isoformat()),
        **extra,
    }


def _fill_paragraph(paragraph: Paragraph, values: dict[str, str]) -> None:
    runs = paragraph.runs
    text = "".join(r.text for r in runs)
    if "{{" not in text:
        return
    filled = PLACEHOLDER.sub(lambda m: values.get(m.group(1), m.group(0)), text)
    if filled != text:
        runs[0].text = filled  # a "\n" in a value becomes a line break
        for run in runs[1:]:
            run.text = ""


def _lines_table(paragraph: Paragraph, lines: list[dict], currency: str) -> None:
    """Puts a table of the lines where the paragraph is, then removes the paragraph."""
    shown = [x for x in lines if Decimal(str(x["amount"])) != 0]
    table = Document().add_table(rows=1, cols=2)
    try:
        table.style = "Table Grid"
    except (KeyError, ValueError):  # a template without that style keeps the plain table
        pass
    table.rows[0].cells[0].text, table.rows[0].cells[1].text = "Budget line", "Amount"
    for x in shown:
        cells = table.add_row().cells
        cells[0].text, cells[1].text = x["label"], money(x["amount"], currency)
    cells = table.add_row().cells
    cells[0].text = "Total"
    cells[1].text = money(sum((Decimal(str(x["amount"])) for x in shown), Decimal(0)), currency)
    element = deepcopy(table._tbl)
    paragraph._p.addnext(element)
    paragraph._p.getparent().remove(paragraph._p)


def _walk(paragraphs, tables, values, lines, currency, body: bool) -> None:
    for paragraph in list(paragraphs):
        if body and LINES.match(paragraph.text):
            _lines_table(paragraph, lines, currency)
        else:
            _fill_paragraph(paragraph, values)
    for table in tables:
        for row in table.rows:
            for cell in row.cells:
                _walk(cell.paragraphs, cell.tables, values, lines, currency, body=False)


def fill(template: bytes, contract: dict, extra: dict) -> bytes:
    """The template with the contract's details in place of its placeholders."""
    document = Document(io.BytesIO(template))
    values = values_for(contract, extra)
    lines = contract.get("lines") or []
    # Anywhere but on a line of its own, {{lines}} is a short list.
    values["lines"] = "; ".join(f"{x['label']}: {money(x['amount'], contract['currency'])}"
                                for x in lines if Decimal(str(x["amount"])) != 0)
    _walk(document.paragraphs, document.tables, values, lines, contract["currency"], body=True)
    for section in document.sections:
        for part in (section.header, section.footer, section.first_page_header, section.first_page_footer):
            _walk(part.paragraphs, part.tables, values, lines, contract["currency"], body=False)
    out = io.BytesIO()
    document.save(out)
    return out.getvalue()

