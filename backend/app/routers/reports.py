"""Task 10.2: reports. The printable project report (as data; the page prints it) and Excel downloads
of a project's figures and of the portfolio."""
import io
import re
from datetime import date
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Response
from openpyxl import Workbook
from openpyxl.styles import Font
from openpyxl.utils import get_column_letter

from ..context import Context
from ..permissions import require_member
from .bids import _params, _rpc

router = APIRouter(tags=["reports"])

XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
MONEY = "#,##0.00"

# Each column: (key, heading, money?). A sheet with totals sums its money columns.
BUDGET = [("cost_code", "Cost code", False), ("name", "Name", False), ("original", "Original", True),
          ("changes", "Changes", True), ("budget", "Budget", True), ("committed", "Committed", True),
          ("approved", "Approved cost", True), ("paid", "Paid", True), ("forecast", "Forecast", True),
          ("variance", "Variance", True)]
CONTRACTS = [("number", "Contract", False), ("title", "Title", False), ("vendor", "Vendor", False),
             ("status", "Status", False), ("original", "Original value", True), ("value", "Current value", True),
             ("billed", "Billed", True), ("retention_held", "Retention held", True), ("paid", "Paid", True),
             ("percent_billed", "% billed", False)]
CHANGES = [("date", "Approved", False), ("kind", "Kind", False), ("number", "Number", False), ("title", "Title", False),
           ("detail", "Detail", False), ("amount", "Amount", True)]
INVOICES = [("number", "Our number", False), ("vendor_number", "Vendor's number", False), ("vendor", "Vendor", False),
            ("contract", "Contract", False), ("type", "Type", False), ("date", "Invoice date", False),
            ("due_date", "Due", False), ("status", "Status", False), ("gross", "Gross", True),
            ("retention", "Retention", True), ("tax", "Tax", True), ("payable", "Payable", True), ("paid", "Paid", True)]
PAYMENTS = [("date", "Date", False), ("vendor", "Vendor", False), ("invoice", "Invoice", False),
            ("contract", "Contract", False), ("amount", "Amount", True), ("method", "Method", False),
            ("reference", "Reference", False)]
PORTFOLIO = [("project_name", "Project", False), ("status", "Status", False), ("budget", "Budget", True),
             ("committed", "Committed", True), ("approved_cost", "Approved cost", True), ("paid", "Paid", True),
             ("payables", "Payables", True), ("retention_held", "Retention held", True), ("forecast", "Forecast", True),
             ("variance", "Variance", True), ("variance_percent", "% over", False),
             ("in_review", "In review", True), ("overdue_amount", "Overdue", True),
             ("pending_change_amount", "Pending changes", True), ("late_tasks", "Late tasks", False)]
SUMMARY = [("original_budget", "Original budget"), ("budget", "Current budget"), ("committed", "Committed"),
           ("uncommitted", "Not yet committed"), ("in_review", "Invoices in review"), ("approved_cost", "Approved cost"),
           ("paid", "Paid"), ("payables", "Approved, not yet paid"), ("retention_held", "Retention held"),
           ("forecast", "Forecast at completion"), ("variance", "Variance (budget less forecast)"),
           ("cost_to_complete", "Cost to complete")]


def _value(v):
    """Dates arrive as ISO text: write them as dates so Excel can sort and filter them."""
    if isinstance(v, str) and len(v) == 10 and v[4] == "-" and v[7] == "-":
        try:
            return date.fromisoformat(v)
        except ValueError:
            return v
    return v


def _sheet(wb: Workbook, title: str, columns, rows: list[dict], totals: bool = False):
    ws = wb.create_sheet(title)
    ws.append([heading for _, heading, _ in columns])
    for cell in ws[1]:
        cell.font = Font(bold=True)
    for row in rows:
        ws.append([_value(row.get(key)) for key, _, _ in columns])
    if totals and rows:
        ws.append(["Total"] + [sum(float(r.get(key) or 0) for r in rows) if money else None
                               for key, _, money in columns[1:]])
        for cell in ws[ws.max_row]:
            cell.font = Font(bold=True)
    for i, (key, heading, money) in enumerate(columns, start=1):
        letter = get_column_letter(i)
        if money:
            for cell in ws[letter][1:]:
                cell.number_format = MONEY
        elif any(isinstance(c.value, date) for c in ws[letter][1:]):
            for cell in ws[letter][1:]:
                cell.number_format = "yyyy-mm-dd"
        width = max([len(heading)] + [len(str(r.get(key) or "")) for r in rows])
        ws.column_dimensions[letter].width = min(max(width + 2, 10), 50)
    ws.freeze_panes = "A2"


def _download(wb: Workbook, filename: str) -> Response:
    out = io.BytesIO()
    wb.save(out)
    return Response(out.getvalue(), media_type=XLSX, headers={"Content-Disposition": f'attachment; filename="{filename}"'})


def _report(ctx: Context, project_id: UUID, start: date | None, end: date | None) -> dict:
    if start and end and start > end:
        raise HTTPException(422, "The start date is after the end date")
    return _rpc("fn_project_report", _params(ctx, project_id, p_from=start and start.isoformat(),
                                             p_to=end and end.isoformat()))


@router.get("/projects/{project_id}/report")
def project_report(project_id: UUID, start: date | None = None, end: date | None = None,
                   ctx: Context = Depends(require_member)):
    """The project report for a period: changes, invoices and payments in it; the rest as of today."""
    return _report(ctx, project_id, start, end)


@router.get("/projects/{project_id}/export.xlsx")
def export_project(project_id: UUID, ctx: Context = Depends(require_member)):
    """Everything on the project in one workbook, a sheet per part."""
    r = _report(ctx, project_id, None, None)
    wb = Workbook()
    ws = wb.active
    ws.title = "Summary"
    ws.append([r["project"]["name"]])
    ws["A1"].font = Font(bold=True, size=14)
    ws.append([f"{r['organization']} · as of {r['today']} · {r['currency']}"])
    ws.append([])
    for key, label in SUMMARY:
        ws.append([label, r["money"].get(key)])
        ws.cell(ws.max_row, 2).number_format = MONEY
    ws.column_dimensions["A"].width = 34
    ws.column_dimensions["B"].width = 18
    _sheet(wb, "Budget", BUDGET, r["budget"], totals=True)
    _sheet(wb, "Contracts", CONTRACTS, r["contracts"], totals=True)
    _sheet(wb, "Changes", CHANGES, r["changes"])
    _sheet(wb, "Invoices", INVOICES, r["invoices"], totals=True)
    _sheet(wb, "Payments", PAYMENTS, r["payments"], totals=True)
    name = re.sub(r"[^A-Za-z0-9]+", "-", r["project"]["name"]).strip("-") or "project"
    return _download(wb, f"{name}-{r['today']}.xlsx")


@router.get("/portfolio/export.xlsx")
def export_portfolio(ctx: Context = Depends(require_member)):
    """The portfolio as on the Home page: every project the member can see, with totals."""
    p = _rpc("fn_portfolio", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})
    wb = Workbook()
    wb.remove(wb.active)
    _sheet(wb, "Portfolio", PORTFOLIO, p["projects"], totals=True)
    return _download(wb, "portfolio.xlsx")
