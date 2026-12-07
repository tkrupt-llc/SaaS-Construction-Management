"""Phase 9, task 5: the Payments list. Invoices approved for payment, and recording the
payments made outside the app (part payments allowed). For Manage payments only."""
import csv
import io
import logging
import uuid
from datetime import date
from decimal import Decimal
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, HTTPException, Response, UploadFile
from pydantic import BaseModel, Field, ValidationError

from ..context import Context
from ..permissions import require_permission
from .bids import _bucket, _checked, _remove, _rpc, _signed

router = APIRouter(prefix="/payments", tags=["payments"])
log = logging.getLogger(__name__)
MANAGE = "payments.manage"
BUCKET = "payment-files"
INVOICES = "invoice-files"


class PaymentIn(BaseModel):
    invoice_id: UUID
    payment_date: date
    amount: Decimal = Field(gt=0, max_digits=15, decimal_places=2)
    method: Literal["bank_transfer", "wire", "ach", "cheque", "card", "cash", "other"]
    reference: str = Field(min_length=1, max_length=255)
    notes: str = Field(default="", max_length=2000)


class ReverseIn(BaseModel):
    reason: str = Field(min_length=1, max_length=2000)


def _overview(ctx: Context) -> dict:
    return _rpc("fn_payments_overview", {"p_organization_id": ctx.organization_id})


@router.get("")
def list_payments(ctx: Context = Depends(require_permission(MANAGE))):
    return _overview(ctx)


@router.post("", status_code=201)
def record_payment(data: str = Form(max_length=20_000), file: UploadFile | None = File(None),
                   ctx: Context = Depends(require_permission(MANAGE))):
    """Record a payment; the proof (bank receipt, cheque scan) is optional: PDF, PNG or JPEG."""
    try:
        body = PaymentIn.model_validate_json(data)
    except ValidationError as exc:
        raise HTTPException(422, "Check the date, amount, method and reference, then try again") from exc
    if not body.reference.strip():
        raise HTTPException(422, "Enter the payment reference")
    stored = None
    if file is not None and file.filename:
        name, ext, mime, content = _checked(file)
        if ext not in ("pdf", "png", "jpg"):
            raise HTTPException(422, "Attach the proof as a PDF, PNG or JPEG")
        stored = {"name": name, "path": f"{ctx.organization_id}/{uuid.uuid4()}.{ext}"}
        try:
            _bucket(BUCKET).upload(stored["path"], content, {"content-type": mime})
        except Exception as exc:
            log.exception("Payment proof upload failed")
            raise HTTPException(502, "The file could not be stored. Try again.") from exc
    try:
        _rpc("fn_record_payment", {
            "p_organization_id": ctx.organization_id, "p_invoice_id": str(body.invoice_id),
            "p_data": body.model_dump(mode="json", exclude={"invoice_id"}), "p_file": stored, "p_actor": ctx.user_id})
    except Exception:
        if stored:
            _remove([stored["path"]], BUCKET)
        raise
    return _overview(ctx)


@router.post("/{payment_id}/reverse")
def reverse_payment(payment_id: UUID, body: ReverseIn, ctx: Context = Depends(require_permission(MANAGE))):
    """Undo a payment recorded by mistake; it stays on record as undone."""
    _rpc("fn_reverse_payment", {"p_organization_id": ctx.organization_id, "p_payment_id": str(payment_id),
                                "p_reason": body.reason, "p_actor": ctx.user_id})
    return _overview(ctx)


@router.get("/{payment_id}/file")
def payment_file(payment_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    found = _rpc("fn_payment_file", {"p_organization_id": ctx.organization_id, "p_payment_id": str(payment_id)})
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], BUCKET)


@router.get("/invoices/{invoice_id}/file")
def invoice_file(invoice_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    found = _rpc("fn_payable_invoice_file", {"p_organization_id": ctx.organization_id, "p_invoice_id": str(invoice_id)})
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], INVOICES)


# Task 8: CSV downloads for accounting. Columns are (key, heading).
INVOICE_COLUMNS = [("vendor", "Vendor"), ("invoice_number", "Vendor invoice #"), ("our_number", "Our number"),
                   ("type", "Type"), ("invoice_date", "Invoice date"), ("due_date", "Due date"), ("status", "Status"),
                   ("project", "Project"), ("contract", "Contract"), ("cost_code", "Cost code"),
                   ("line_amount", "Line amount"), ("invoice_gross", "Invoice amount"), ("retention", "Retention"),
                   ("tax", "Tax"), ("payable", "To be paid"), ("paid", "Paid"), ("currency", "Currency")]
PAYMENT_COLUMNS = [("payment_date", "Payment date"), ("vendor", "Vendor"), ("invoice_number", "Vendor invoice #"),
                   ("our_number", "Our number"), ("project", "Project"), ("contract", "Contract"), ("amount", "Amount"),
                   ("currency", "Currency"), ("method", "Method"), ("reference", "Reference"), ("status", "Status"),
                   ("undo_reason", "Undo reason"), ("notes", "Notes"), ("recorded_by", "Recorded by")]


def _cell(value) -> str:
    """Text a spreadsheet would run as a formula is opened as text instead."""
    if value is None:
        return ""
    if isinstance(value, (int, float)):
        return str(value)
    text = str(value)
    return "'" + text if text[:1] in ("=", "+", "-", "@", "\t", "\r") else text


def _csv(rows: list[dict], columns: list[tuple[str, str]], name: str) -> Response:
    out = io.StringIO()
    writer = csv.writer(out)
    writer.writerow([heading for _, heading in columns])
    for row in rows:
        writer.writerow([_cell(row.get(key)) for key, _ in columns])
    return Response("\ufeff" + out.getvalue(), media_type="text/csv; charset=utf-8",
                    headers={"Content-Disposition": f'attachment; filename="{name}"'})


def _range(start: date | None, end: date | None) -> dict:
    if start and end and start > end:
        raise HTTPException(422, "The start date must be on or before the end date")
    return {"p_from": start.isoformat() if start else None, "p_to": end.isoformat() if end else None}


@router.get("/export/invoices.csv")
def export_invoices(start: date | None = None, end: date | None = None, ctx: Context = Depends(require_permission(MANAGE))):
    """Approved invoices, a row per billed line, by invoice date."""
    rows = _rpc("fn_export_invoices", {"p_organization_id": ctx.organization_id, **_range(start, end)})
    return _csv(rows, INVOICE_COLUMNS, "approved-invoices.csv")


@router.get("/export/payments.csv")
def export_payments(start: date | None = None, end: date | None = None, ctx: Context = Depends(require_permission(MANAGE))):
    """Payments recorded, including undone ones, by payment date."""
    rows = _rpc("fn_export_payments", {"p_organization_id": ctx.organization_id, **_range(start, end)})
    return _csv(rows, PAYMENT_COLUMNS, "payments.csv")
