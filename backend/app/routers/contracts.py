"""Tasks 8.10 (small) and 8.11, option A: contracts made from approved awards.

Those who run bidding on the project create and change them (checked in the database
functions); everyone who sees the project reads them. Draft → Signed → Void."""
import logging
import re
import uuid
from datetime import date
from decimal import Decimal
from pathlib import Path
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, HTTPException, Response, UploadFile
from postgrest.exceptions import APIError
from pydantic import BaseModel, Field, ValidationError, field_validator

from ..contract_fill import FIELDS, fill
from .. import esign
from ..context import Context
from ..db import get_service_client
from ..permissions import require_member, require_permission, require_visible_project
from .bids import MAX_BYTES, LinkIn, _bucket, _checked, _hash, _remove, _rpc, _signed

router = APIRouter(prefix="/projects/{project_id}/contracts", tags=["contracts"])
defaults_router = APIRouter(prefix="/organizations/contract-defaults", tags=["contracts"])
# Phase 9, task 1: the vendor's side of a signed contract. No login, only the emailed link.
vendor_router = APIRouter(prefix="/vendor-contracts", tags=["vendor contracts"])
log = logging.getLogger(__name__)
BUCKET = "contract-files"



class ContractIn(BaseModel):
    package_id: UUID
    contract_type: Literal["subcontract", "purchase_order"] = "subcontract"


class LineIn(BaseModel):
    line_id: UUID
    amount: Decimal = Field(ge=0, max_digits=15, decimal_places=2)


class ContractEdit(BaseModel):
    """Only the fields sent change."""
    contract_type: Literal["subcontract", "purchase_order"] | None = None
    title: str | None = Field(default=None, max_length=200)
    scope: str | None = Field(default=None, max_length=20000)
    start_date: date | None = None
    end_date: date | None = None
    retention_rate: Decimal | None = Field(default=None, ge=0, le=100, max_digits=5, decimal_places=2)
    payment_terms_days: int | None = Field(default=None, ge=0, le=365)
    warranty_months: int | None = Field(default=None, ge=0, le=120)
    delay_penalty_per_day: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
    lines: list[LineIn] | None = Field(default=None, max_length=200)


class MilestoneIn(BaseModel):
    line_id: UUID
    name: str = Field(min_length=1, max_length=200)
    due_date: date | None = None
    amount: Decimal = Field(gt=0, max_digits=15, decimal_places=2)


class InvoiceLineIn(BaseModel):
    line_id: UUID
    amount: Decimal = Field(gt=0, max_digits=15, decimal_places=2)


class InvoiceIn(BaseModel):
    invoice_number: str = Field(min_length=1, max_length=100)
    invoice_date: date
    tax_amount: Decimal = Field(default=Decimal(0), ge=0, max_digits=15, decimal_places=2)
    notes: str = Field(default="", max_length=5000)
    lines: list[InvoiceLineIn] = Field(min_length=1, max_length=200)

    @field_validator("lines")
    @classmethod
    def each_line_once(cls, value: list[InvoiceLineIn]) -> list[InvoiceLineIn]:
        # Each line is checked against what it can bill, so a line listed twice could bill it twice.
        if len({line.line_id for line in value}) != len(value):
            raise ValueError("Bill each line once")
        return value


INVOICES = "invoice-files"
PHOTOS = "milestone-photos"


def _invoice_pdf(organization_id: str, file: UploadFile) -> dict:
    """Store the invoice PDF; returns {name, path}."""
    name, ext, mime, data = _checked(file)
    if ext != "pdf":
        raise HTTPException(422, "Attach the invoice as a PDF")
    path = f"{organization_id}/{uuid.uuid4()}.pdf"
    try:
        _bucket(INVOICES).upload(path, data, {"content-type": mime})
    except Exception as exc:
        log.exception("Invoice upload failed")
        raise HTTPException(502, "The invoice could not be stored. Try again.") from exc
    return {"name": name, "path": path}


def _invoice_body(data: str) -> dict:
    try:
        return InvoiceIn.model_validate_json(data).model_dump(mode="json")
    except ValidationError as exc:
        raise HTTPException(422, "Check the invoice number, date and amounts, then try again") from exc


class DoneIn(BaseModel):
    done: bool


class RejectIn(BaseModel):
    reason: str = Field(min_length=1, max_length=2000)


class SignIn(BaseModel):
    signed_on: date


class VoidIn(BaseModel):
    reason: str = Field(max_length=2000)


class DefaultsIn(BaseModel):
    retention_rate: Decimal = Field(ge=0, le=100, max_digits=5, decimal_places=2)
    payment_terms_days: int = Field(ge=0, le=365)
    # Left out: kept as they are.
    reminder_days: int | None = Field(default=None, ge=0, le=30)   # 0 = no e-signature reminders
    expire_days: int | None = Field(default=None, ge=1, le=365)
    warranty_months: int | None = Field(default=None, ge=0, le=120)
    delay_penalty_per_day: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)  # 0 = none


def _params(ctx: Context, project_id: UUID, **extra) -> dict:
    return {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id), **extra, "p_actor": ctx.user_id}


def _detail(ctx: Context, project_id: UUID, contract_id: UUID | str) -> dict:
    return _rpc("fn_contract", _params(ctx, project_id, p_contract_id=str(contract_id)))


@router.get("")
def list_contracts(project_id: UUID, ctx: Context = Depends(require_member)):
    return _rpc("fn_contracts", _params(ctx, project_id))


@router.post("", status_code=201)
def create_contract(project_id: UUID, body: ContractIn, ctx: Context = Depends(require_member)):
    made = _rpc("fn_create_contract", _params(ctx, project_id, p_package_id=str(body.package_id),
                                              p_contract_type=body.contract_type))
    return _detail(ctx, project_id, made)


@router.get("/{contract_id}")
def get_contract(project_id: UUID, contract_id: UUID, ctx: Context = Depends(require_member)):
    return _detail(ctx, project_id, contract_id)


@router.patch("/{contract_id}")
def update_contract(project_id: UUID, contract_id: UUID, body: ContractEdit, ctx: Context = Depends(require_member)):
    _rpc("fn_save_contract", _params(ctx, project_id, p_contract_id=str(contract_id),
                                     p_data=body.model_dump(mode="json", exclude_unset=True)))
    return _detail(ctx, project_id, contract_id)


@router.post("/{contract_id}/sign")
def sign_contract(project_id: UUID, contract_id: UUID, body: SignIn, ctx: Context = Depends(require_member)):
    _rpc("fn_sign_contract", _params(ctx, project_id, p_contract_id=str(contract_id), p_signed_on=body.signed_on.isoformat()))
    return _detail(ctx, project_id, contract_id)


@router.post("/{contract_id}/void")
def void_contract(project_id: UUID, contract_id: UUID, body: VoidIn, ctx: Context = Depends(require_member)):
    _rpc("fn_void_contract", _params(ctx, project_id, p_contract_id=str(contract_id), p_reason=body.reason))
    return _detail(ctx, project_id, contract_id)


@router.post("/{contract_id}/milestones", status_code=201)
def add_milestone(project_id: UUID, contract_id: UUID, body: MilestoneIn, ctx: Context = Depends(require_member)):
    """Phase 9, task 2: a payable step of a signed contract's line."""
    _rpc("fn_save_contract_milestone", _params(ctx, project_id, p_contract_id=str(contract_id), p_milestone_id=None,
                                               p_data=body.model_dump(mode="json")))
    return _detail(ctx, project_id, contract_id)


@router.put("/{contract_id}/milestones/{milestone_id}")
def edit_milestone(project_id: UUID, contract_id: UUID, milestone_id: UUID, body: MilestoneIn,
                   ctx: Context = Depends(require_member)):
    _rpc("fn_save_contract_milestone", _params(ctx, project_id, p_contract_id=str(contract_id),
                                               p_milestone_id=str(milestone_id), p_data=body.model_dump(mode="json")))
    return _detail(ctx, project_id, contract_id)


@router.delete("/{contract_id}/milestones/{milestone_id}")
def delete_milestone(project_id: UUID, contract_id: UUID, milestone_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_delete_contract_milestone", _params(ctx, project_id, p_contract_id=str(contract_id),
                                                 p_milestone_id=str(milestone_id)))
    return _detail(ctx, project_id, contract_id)


@router.put("/{contract_id}/milestones/{milestone_id}/done")
def milestone_done(project_id: UUID, contract_id: UUID, milestone_id: UUID, body: DoneIn,
                   ctx: Context = Depends(require_member)):
    """Done makes the milestone's amount billable."""
    _rpc("fn_set_contract_milestone_done", _params(ctx, project_id, p_contract_id=str(contract_id),
                                                   p_milestone_id=str(milestone_id), p_done=body.done))
    return _detail(ctx, project_id, contract_id)


@router.put("/{contract_id}/milestones/{milestone_id}/reject")
def reject_milestone(project_id: UUID, contract_id: UUID, milestone_id: UUID, body: RejectIn,
                     ctx: Context = Depends(require_member)):
    """Send a vendor's sign-off request back with what needs fixing."""
    _rpc("fn_reject_contract_milestone", _params(ctx, project_id, p_contract_id=str(contract_id),
                                                 p_milestone_id=str(milestone_id), p_reason=body.reason))
    return _detail(ctx, project_id, contract_id)


@router.get("/{contract_id}/milestones/{milestone_id}/photos")
def milestone_photos(project_id: UUID, contract_id: UUID, milestone_id: UUID, ctx: Context = Depends(require_member)):
    """The photos a vendor sent, with short-lived links that open in the browser."""
    found = _rpc("fn_contract_milestone_photos", _params(ctx, project_id, p_contract_id=str(contract_id),
                                                         p_milestone_id=str(milestone_id)))
    if not found:
        return []
    try:
        urls = {u["path"]: u["signedURL"] for u in _bucket(PHOTOS).create_signed_urls([f["file_path"] for f in found], 600)}
    except Exception as exc:
        log.exception("Milestone photo links failed")
        raise HTTPException(502, "The photos could not be opened. Try again.") from exc
    return [{"id": f["id"], "file_name": f["file_name"], "mime_type": f["mime_type"], "created_at": f["created_at"],
             "url": urls.get(f["file_path"])} for f in found]


@router.post("/{contract_id}/invoices", status_code=201)
def enter_invoice(project_id: UUID, contract_id: UUID, data: str = Form(max_length=100_000), file: UploadFile = File(...),
                  ctx: Context = Depends(require_member)):
    """Phase 9, task 3: enter a vendor's invoice for them (a paper or emailed invoice)."""
    body = _invoice_body(data)
    _rpc("fn_contract_for_billing", _params(ctx, project_id, p_contract_id=str(contract_id)))  # may they, before storing
    stored = _invoice_pdf(ctx.organization_id, file)
    try:
        _rpc("fn_enter_invoice", _params(ctx, project_id, p_contract_id=str(contract_id), p_data=body, p_file=stored))
    except Exception:
        _remove([stored["path"]], INVOICES)
        raise
    return _detail(ctx, project_id, contract_id)


class ReleaseIn(BaseModel):
    notes: str = Field(default="", max_length=2000)


@router.post("/{contract_id}/retention-release", status_code=201)
def release_retention(project_id: UUID, contract_id: UUID, body: ReleaseIn, ctx: Context = Depends(require_member)):
    """Phase 9, task 6: ask to release all the retention held, once the work is finished. Approved, it is paid
    from the Payments list like an invoice."""
    _rpc("fn_request_retention_release", _params(ctx, project_id, p_contract_id=str(contract_id), p_notes=body.notes))
    return _detail(ctx, project_id, contract_id)


@router.get("/{contract_id}/invoices/{invoice_id}/file")
def invoice_file(project_id: UUID, contract_id: UUID, invoice_id: UUID, ctx: Context = Depends(require_member)):
    found = _rpc("fn_team_invoice_file", _params(ctx, project_id, p_contract_id=str(contract_id), p_invoice_id=str(invoice_id)))
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], INVOICES)


@vendor_router.post("/invoices", status_code=201)
def submit_vendor_invoice(token: str = Form(min_length=20, max_length=200), data: str = Form(max_length=100_000),
                          file: UploadFile = File(...)):
    """The vendor's invoice against their signed contract."""
    found = _rpc("fn_contract_link_contract", {"p_token_hash": _hash(token)})
    if not found or not found.get("id"):
        raise HTTPException(404, "This link is not valid. Use the link in your most recent email.")
    body = _invoice_body(data)
    stored = _invoice_pdf(found["organization_id"], file)
    try:
        _rpc("fn_submit_vendor_invoice", {"p_token_hash": _hash(token), "p_data": body, "p_file": stored})
    except Exception:
        _remove([stored["path"]], INVOICES)
        raise
    return open_vendor_contract(LinkIn(token=token))


@vendor_router.post("/milestones/{milestone_id}/request", status_code=201)
def request_sign_off(milestone_id: UUID, token: str = Form(min_length=20, max_length=200),
                     note: str = Form(default="", max_length=2000), files: list[UploadFile] = File(...)):
    """The vendor says a milestone's work is done, with photos."""
    ask = {"p_token_hash": _hash(token), "p_milestone_id": str(milestone_id)}
    milestone = _rpc("fn_milestone_for_request", ask)  # may they, before storing
    if len(files) > 10:
        raise HTTPException(422, "Add 1 to 10 photos")
    stored: list[dict] = []
    try:
        for file in files:
            name, ext, mime, data = _checked(file)
            if ext == "xlsx":
                raise HTTPException(422, "Upload photos (PNG or JPEG) or a PDF")
            path = f"{milestone['organization_id']}/{milestone_id}/{uuid.uuid4()}.{ext}"
            try:
                _bucket(PHOTOS).upload(path, data, {"content-type": mime})
            except Exception as exc:
                log.exception("Milestone photo upload failed")
                raise HTTPException(502, "The photos could not be stored. Try again.") from exc
            stored.append({"name": name, "path": path, "mime": mime})
        _rpc("fn_request_milestone_sign_off", {**ask, "p_note": note, "p_files": stored})
    except Exception:
        _remove([f["path"] for f in stored], PHOTOS)
        raise
    return open_vendor_contract(LinkIn(token=token))


@vendor_router.post("/invoices/{invoice_id}/file")
def vendor_invoice_file(invoice_id: UUID, body: LinkIn):
    found = _rpc("fn_contract_link_invoice_file", {"p_token_hash": _hash(body.token), "p_invoice_id": str(invoice_id)})
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], INVOICES)


@router.post("/{contract_id}/vendor-link")
def resend_vendor_link(project_id: UUID, contract_id: UUID, ctx: Context = Depends(require_member)):
    """Email the vendor a new link to the signed contract; the old one stops working."""
    _rpc("fn_resend_contract_link", _params(ctx, project_id, p_contract_id=str(contract_id)))
    return _detail(ctx, project_id, contract_id)


@vendor_router.post("/open")
def open_vendor_contract(body: LinkIn):
    """What the vendor sees: the signed contract, without budgets or bids."""
    found = _rpc("fn_open_contract_link", {"p_token_hash": _hash(body.token)})
    if not found:
        raise HTTPException(404, "This link is not valid. Use the link in your most recent email.")
    return found


@vendor_router.post("/files/{file_id}")
def open_vendor_contract_file(file_id: UUID, body: LinkIn):
    found = _rpc("fn_contract_link_file", {"p_token_hash": _hash(body.token), "p_file_id": str(file_id)})
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], found["bucket"])


@router.post("/{contract_id}/files", status_code=201)
def upload_file(project_id: UUID, contract_id: UUID, file: UploadFile = File(...), ctx: Context = Depends(require_member)):
    _rpc("fn_contract_for_edit", _params(ctx, project_id, p_contract_id=str(contract_id)))  # may they, before storing
    name, ext, mime, data = _checked(file)
    path = f"{ctx.organization_id}/{contract_id}/{uuid.uuid4()}.{ext}"
    try:
        _bucket(BUCKET).upload(path, data, {"content-type": mime})
    except Exception as exc:
        log.exception("Contract file upload failed")
        raise HTTPException(502, "The file could not be stored. Try again.") from exc
    try:
        _rpc("fn_add_contract_file", _params(ctx, project_id, p_contract_id=str(contract_id), p_file_name=name,
                                             p_file_path=path, p_file_size=len(data)))
    except Exception:
        _remove([path], BUCKET)
        raise
    return _detail(ctx, project_id, contract_id)


@router.get("/{contract_id}/files/{file_id}/link")
def file_link(project_id: UUID, contract_id: UUID, file_id: UUID, ctx: Context = Depends(require_member)):
    """A link to download the file, valid for a minute. The package's files open from the package."""
    require_visible_project(ctx, project_id)
    found = (get_service_client().table("contract_files").select("file_path,file_name,contracts!inner(project_id)")
             .eq("id", str(file_id)).eq("contract_id", str(contract_id)).eq("organization_id", ctx.organization_id)
             .eq("contracts.project_id", str(project_id)).execute().data)
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found[0]["file_path"], found[0]["file_name"], BUCKET)


@router.delete("/{contract_id}/files/{file_id}", status_code=204)
def delete_file(project_id: UUID, contract_id: UUID, file_id: UUID, ctx: Context = Depends(require_member)):
    _remove([_rpc("fn_delete_contract_file", _params(ctx, project_id, p_contract_id=str(contract_id),
                                                     p_file_id=str(file_id)))], BUCKET)
    return Response(status_code=204)



# Task 10.3: closeout. The vendor's final lien waiver goes on file before retention is paid;
# the contract closes once it is fully paid and settled.
@router.post("/{contract_id}/lien-waiver")
def add_lien_waiver(project_id: UUID, contract_id: UUID, file: UploadFile = File(...), ctx: Context = Depends(require_member)):
    _rpc("fn_contract_for_edit", _params(ctx, project_id, p_contract_id=str(contract_id)))  # may they, before storing
    name, ext, mime, data = _checked(file)
    if ext not in ("pdf", "png", "jpg"):
        raise HTTPException(422, "Attach the lien waiver as a PDF, PNG or JPEG")
    path = f"{ctx.organization_id}/{contract_id}/lien-waiver-{uuid.uuid4()}.{ext}"
    try:
        _bucket(BUCKET).upload(path, data, {"content-type": mime})
    except Exception as exc:
        log.exception("Lien waiver upload failed")
        raise HTTPException(502, "The file could not be stored. Try again.") from exc
    try:
        old = _rpc("fn_set_lien_waiver", _params(ctx, project_id, p_contract_id=str(contract_id), p_name=name, p_path=path))
    except Exception:
        _remove([path], BUCKET)
        raise
    if old:
        _remove([old], BUCKET)
    return _detail(ctx, project_id, contract_id)


@router.get("/{contract_id}/lien-waiver/link")
def lien_waiver_link(project_id: UUID, contract_id: UUID, ctx: Context = Depends(require_member)):
    found = _rpc("fn_lien_waiver_file", _params(ctx, project_id, p_contract_id=str(contract_id)))
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], BUCKET)


@router.post("/{contract_id}/close")
def close_contract(project_id: UUID, contract_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_close_contract", _params(ctx, project_id, p_contract_id=str(contract_id)))
    return _detail(ctx, project_id, contract_id)

def _defaults(ctx: Context) -> dict:
    row = (get_service_client().table("organization_settings")
           .select("default_retention_rate,payment_terms_days,esign_reminder_days,esign_expire_days,"
                   "default_warranty_months,default_delay_penalty_per_day")
           .eq("organization_id", ctx.organization_id).execute().data)
    row = row[0] if row else {"default_retention_rate": 0, "payment_terms_days": 30, "esign_reminder_days": 3,
                              "esign_expire_days": 120, "default_warranty_months": 12, "default_delay_penalty_per_day": 0}
    return {"retention_rate": row["default_retention_rate"], "payment_terms_days": row["payment_terms_days"],
            "reminder_days": row["esign_reminder_days"], "expire_days": row["esign_expire_days"],
            "warranty_months": row["default_warranty_months"], "delay_penalty_per_day": row["default_delay_penalty_per_day"]}


@defaults_router.get("")
def get_defaults(ctx: Context = Depends(require_member)):
    """Retention and payment terms that new contracts start with."""
    return _defaults(ctx)


@defaults_router.put("")
def save_defaults(body: DefaultsIn, ctx: Context = Depends(require_permission("organization.manage"))):
    now = _defaults(ctx)
    keep = lambda value, key: now[key] if value is None else value  # noqa: E731
    _rpc("fn_save_contract_defaults", {"p_organization_id": ctx.organization_id, "p_retention_rate": str(body.retention_rate),
                                       "p_payment_terms_days": body.payment_terms_days,
                                       "p_reminder_days": keep(body.reminder_days, "reminder_days"),
                                       "p_expire_days": keep(body.expire_days, "expire_days"),
                                       "p_warranty_months": keep(body.warranty_months, "warranty_months"),
                                       "p_delay_penalty_per_day": str(keep(body.delay_penalty_per_day, "delay_penalty_per_day")),
                                       "p_actor": ctx.user_id})
    return _defaults(ctx)


# Task 8.10, option A: the company's own contract documents, by contract type. Everyone
# reads them (a contract offers its type's templates); Manage templates changes them.
templates_router = APIRouter(prefix="/contract-templates", tags=["contracts"])
DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
TEMPLATE_FIELDS = "id,contract_type,name,file_name,file_size,created_at"


def _template_file(file: UploadFile) -> tuple[str, str, str, bytes]:
    """A Word (.docx) or PDF file; the content decides what it is."""
    data = file.file.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise HTTPException(413, "The file must be 25 MB or smaller")
    name = re.sub(r"[\x00-\x1f\x7f/\\]", "_", (file.filename or "").strip())[-200:]
    if data.startswith(b"%PDF-"):
        kind = ("pdf", "application/pdf")
    elif data.startswith(b"PK\x03\x04") and name.lower().endswith(".docx"):
        kind = ("docx", DOCX)
    else:
        raise HTTPException(422, "Upload a Word (.docx) or PDF file")
    return name or f"template.{kind[0]}", kind[0], kind[1], data


def _templates(ctx: Context) -> list[dict]:
    return (get_service_client().table("contract_templates").select(TEMPLATE_FIELDS)
            .eq("organization_id", ctx.organization_id).order("contract_type").order("name").execute().data)


@templates_router.get("")
def list_templates(ctx: Context = Depends(require_member)):
    return _templates(ctx)


@templates_router.post("", status_code=201)
def add_template(name: str = Form(max_length=200), contract_type: Literal["subcontract", "purchase_order"] = Form(),
                 file: UploadFile = File(...), ctx: Context = Depends(require_permission("templates.manage"))):
    name = " ".join(name.split())
    if not name:
        raise HTTPException(422, "Give the template a name")
    db = get_service_client()
    taken = (db.table("contract_templates").select("id,name").eq("organization_id", ctx.organization_id)
             .eq("contract_type", contract_type).execute().data)
    if any(t["name"].lower() == name.lower() for t in taken):
        raise HTTPException(409, "A template of this type already has that name")
    file_name, ext, mime, data = _template_file(file)
    path = f"{ctx.organization_id}/templates/{uuid.uuid4()}.{ext}"
    try:
        _bucket(BUCKET).upload(path, data, {"content-type": mime})
    except Exception as exc:
        log.exception("Contract template upload failed")
        raise HTTPException(502, "The file could not be stored. Try again.") from exc
    try:
        row = db.table("contract_templates").insert({
            "organization_id": ctx.organization_id, "contract_type": contract_type, "name": name, "file_name": file_name,
            "file_path": path, "file_size": len(data), "uploaded_by": ctx.user_id}).execute().data[0]
    except APIError as exc:
        _remove([path], BUCKET)
        raise HTTPException(409, "A template of this type already has that name") from exc
    return {k: row[k] for k in TEMPLATE_FIELDS.split(",")}


@templates_router.get("/{template_id}/link")
def template_link(template_id: UUID, ctx: Context = Depends(require_member)):
    found = (get_service_client().table("contract_templates").select("file_path,file_name")
             .eq("id", str(template_id)).eq("organization_id", ctx.organization_id).execute().data)
    if not found:
        raise HTTPException(404, "Template not found")
    return _signed(found[0]["file_path"], found[0]["file_name"], BUCKET)


@templates_router.delete("/{template_id}", status_code=204)
def delete_template(template_id: UUID, ctx: Context = Depends(require_permission("templates.manage"))):
    gone = (get_service_client().table("contract_templates").delete()
            .eq("id", str(template_id)).eq("organization_id", ctx.organization_id).execute().data)
    if not gone:
        raise HTTPException(404, "Template not found")
    _remove([gone[0]["file_path"]], BUCKET)
    return Response(status_code=204)


@templates_router.get("/placeholders")
def placeholders(ctx: Context = Depends(require_member)):
    """What a Word template can contain, as {{name}}."""
    return [{"name": k, "description": v} for k, v in FIELDS.items()]


@router.get("/{contract_id}/templates/{template_id}/filled")
def filled_template(project_id: UUID, contract_id: UUID, template_id: UUID, ctx: Context = Depends(require_member)):
    """The company's Word template with this contract's details filled in."""
    document, name = _filled(ctx, project_id, _detail(ctx, project_id, contract_id), template_id)
    return Response(document, media_type=DOCX, headers={"Content-Disposition": f'attachment; filename="{name}.docx"'})


def _filled(ctx: Context, project_id: UUID, contract: dict, template_id: UUID) -> tuple[bytes, str]:
    """A Word template filled in for the contract, and a file name for it (without .docx)."""
    db = get_service_client()
    found = (db.table("contract_templates").select("file_path,name,contract_type")
             .eq("id", str(template_id)).eq("organization_id", ctx.organization_id).execute().data)
    if not found:
        raise HTTPException(404, "Template not found")
    template = found[0]
    if not template["file_path"].endswith(".docx"):
        raise HTTPException(422, "Only Word (.docx) templates can be filled in; download the PDF as it is")
    try:
        data = _bucket(BUCKET).download(template["file_path"])
    except Exception as exc:
        log.exception("Contract template download failed")
        raise HTTPException(502, "The template could not be opened. Try again.") from exc

    organization = db.table("organizations").select("name").eq("id", ctx.organization_id).execute().data[0]
    project = db.table("projects").select("name").eq("id", str(project_id)).execute().data[0]
    vendor = (db.table("vendors").select("address,city,state,zip_code,vendor_contacts(full_name,email,is_primary)")
              .eq("id", contract["vendor_id"]).execute().data[0])
    primary = next((c for c in vendor.get("vendor_contacts") or [] if c["is_primary"]), None)
    extra = {
        "organization_name": organization["name"],
        "project_name": project["name"],
        "vendor_address": ", ".join(x for x in (vendor.get("address"), vendor.get("city"),
                                                " ".join(filter(None, (vendor.get("state"), vendor.get("zip_code")))))
                                    if x),
        "vendor_contact": primary["full_name"] if primary else "",
        "vendor_email": primary["email"] if primary else "",
    }
    try:
        document = fill(data, contract, extra)
    except Exception as exc:  # a damaged or unusual file
        log.exception("Filling contract template %s failed", template_id)
        raise HTTPException(422, "This Word file could not be filled in. Check that it opens in Word.") from exc
    name = re.sub(r"[^A-Za-z0-9 ._-]", "", f"{contract['contract_number']} {template['name']}").strip() or "contract"
    return document, name


# Starter templates, the way Autodesk offers a sample per document type: plain documents
# with the placeholders in place, to download or add to the company's templates.
STARTERS = {
    "subcontract": ("Starter subcontract", "subcontract.docx"),
    "purchase_order": ("Starter purchase order", "purchase_order.docx"),
}
STARTER_DIR = Path(__file__).resolve().parents[1] / "starter_templates"


@templates_router.get("/starters")
def starters(ctx: Context = Depends(require_member)):
    return [{"contract_type": k, "name": name, "file_name": file} for k, (name, file) in STARTERS.items()]


@templates_router.get("/starters/{contract_type}")
def download_starter(contract_type: Literal["subcontract", "purchase_order"], ctx: Context = Depends(require_member)):
    name, file = STARTERS[contract_type]
    return Response((STARTER_DIR / file).read_bytes(), media_type=DOCX,
                    headers={"Content-Disposition": f'attachment; filename="{name}.docx"'})


@templates_router.post("/starters/{contract_type}", status_code=201)
def add_starter(contract_type: Literal["subcontract", "purchase_order"],
                ctx: Context = Depends(require_permission("templates.manage"))):
    """Adds the starter to the company's templates, to use as it is or replace later."""
    name, file = STARTERS[contract_type]
    data = (STARTER_DIR / file).read_bytes()
    db = get_service_client()
    taken = (db.table("contract_templates").select("name").eq("organization_id", ctx.organization_id)
             .eq("contract_type", contract_type).execute().data)
    if any(t["name"].lower() == name.lower() for t in taken):
        raise HTTPException(409, "The starter is already in your templates")
    path = f"{ctx.organization_id}/templates/{uuid.uuid4()}.docx"
    try:
        _bucket(BUCKET).upload(path, data, {"content-type": DOCX})
    except Exception as exc:
        log.exception("Starter template upload failed")
        raise HTTPException(502, "The template could not be stored. Try again.") from exc
    try:
        row = db.table("contract_templates").insert({
            "organization_id": ctx.organization_id, "contract_type": contract_type, "name": name,
            "file_name": f"{name}.docx", "file_path": path, "file_size": len(data), "uploaded_by": ctx.user_id}).execute().data[0]
    except APIError as exc:
        _remove([path], BUCKET)
        raise HTTPException(409, "The starter is already in your templates") from exc
    return {k: row[k] for k in TEMPLATE_FIELDS.split(",")}


# ---------------------------------------------------------------------------
# E-signature (Phase Decisions: one platform DocuSign account; the upload stays as the
# fallback). The vendor's primary contact signs first, then the company signer.
# ---------------------------------------------------------------------------
signers_router = APIRouter(prefix="/contract-signers", tags=["contracts"])


class SignerIn(BaseModel):
    full_name: str = Field(max_length=255)
    email: str = Field(max_length=255, pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$")
    title: str | None = Field(default=None, max_length=255)
    is_active: bool = True


class SendIn(BaseModel):
    signer_id: UUID
    template_id: UUID | None = None  # a Word template, filled in for this contract
    file_id: UUID | None = None      # or a file already on the contract
    message: str = Field(default="", max_length=2000)


class CancelIn(BaseModel):
    reason: str = Field(max_length=2000)


class SimulateIn(BaseModel):
    event: Literal["vendor_signed", "completed", "declined"]


@signers_router.get("")
def list_signers(ctx: Context = Depends(require_member)):
    return _rpc("fn_contract_signers", {"p_organization_id": ctx.organization_id})


def _save_signer(ctx: Context, signer_id: UUID | None, body: SignerIn):
    _rpc("fn_save_contract_signer", {"p_organization_id": ctx.organization_id,
                                     "p_signer_id": str(signer_id) if signer_id else None,
                                     "p_full_name": body.full_name, "p_email": body.email, "p_title": body.title,
                                     "p_is_active": body.is_active, "p_actor": ctx.user_id})
    return _rpc("fn_contract_signers", {"p_organization_id": ctx.organization_id})


@signers_router.post("", status_code=201)
def add_signer(body: SignerIn, ctx: Context = Depends(require_permission("organization.manage"))):
    return _save_signer(ctx, None, body)


@signers_router.put("/{signer_id}")
def update_signer(signer_id: UUID, body: SignerIn, ctx: Context = Depends(require_permission("organization.manage"))):
    return _save_signer(ctx, signer_id, body)


@router.post("/{contract_id}/signature/send")
def send_for_signature(project_id: UUID, contract_id: UUID, body: SendIn, ctx: Context = Depends(require_member)):
    """Sends the document to the vendor's primary contact, then the company signer."""
    if (body.template_id is None) == (body.file_id is None):
        raise HTTPException(422, "Choose a template or a file to send")
    who = _rpc("fn_esign_prepare", _params(ctx, project_id, p_contract_id=str(contract_id), p_signer_id=str(body.signer_id)))
    contract = _detail(ctx, project_id, contract_id)
    if body.template_id:
        document, name = _filled(ctx, project_id, contract, body.template_id)
        file_name = f"{name}.docx"
    else:
        found = next((f for f in contract["files"] if f["id"] == str(body.file_id)), None)
        if not found:
            raise HTTPException(404, "File not found")
        if not found["file_name"].lower().endswith((".pdf", ".docx")):
            raise HTTPException(422, "Send a PDF or Word file")
        path = (get_service_client().table("contract_files").select("file_path").eq("id", str(body.file_id))
                .execute().data[0]["file_path"])
        try:
            document = _bucket(BUCKET).download(path)
        except Exception as exc:
            log.exception("Contract file download failed")
            raise HTTPException(502, "The file could not be opened. Try again.") from exc
        file_name = found["file_name"]
    provider = esign.get_provider()
    timing = _defaults(ctx)
    subject = f"Please sign: {who['contract_number']} {who['title'] or ''}".strip()
    message = body.message.strip() or f"{who['organization_name']} has sent you {who['contract_number']} to sign."
    try:
        envelope_id = provider.send(esign.SignRequest(document, file_name, subject, message, [
            esign.Signer(who["vendor_name"] or who["vendor_company"], who["vendor_email"], "/vendor_sig/"),
            esign.Signer(who["signer_name"], who["signer_email"], "/owner_sig/")],
            reminder_days=timing["reminder_days"], expire_days=timing["expire_days"]))
    except Exception as exc:
        log.exception("Sending contract %s for signature failed", contract_id)
        raise HTTPException(502, f"The contract could not be sent for signature: {exc}") from exc
    try:
        _rpc("fn_esign_record", _params(ctx, project_id, p_contract_id=str(contract_id), p_signer_id=str(body.signer_id),
                                        p_provider=provider.name, p_envelope_id=envelope_id, p_document_name=file_name))
        get_service_client().table("docusign_envelopes").update(
            {"reminder_days": timing["reminder_days"], "expire_days": timing["expire_days"]}).eq("envelope_id", envelope_id).execute()
    except Exception:
        try:
            provider.void(envelope_id, "Could not be recorded")
        except Exception:
            log.exception("Could not void envelope %s after a failed record", envelope_id)
        raise
    return _detail(ctx, project_id, contract_id)


@router.post("/{contract_id}/signature/cancel")
def cancel_signature(project_id: UUID, contract_id: UUID, body: CancelIn, ctx: Context = Depends(require_member)):
    """Voids the envelope; the contract is a draft that can change again."""
    gone = _rpc("fn_esign_cancel", _params(ctx, project_id, p_contract_id=str(contract_id), p_reason=body.reason))
    try:
        esign.get_provider(gone["provider"]).void(gone["envelope_id"], body.reason.strip())
    except Exception:  # recorded as voided here; the provider's envelope expires on its own
        log.exception("Could not void envelope %s", gone["envelope_id"])
    return _detail(ctx, project_id, contract_id)


def _active(ctx: Context, project_id: UUID, contract_id: UUID) -> dict:
    contract = _detail(ctx, project_id, contract_id)
    signature = contract.get("signature")
    if not signature or signature["status"] not in esign.ACTIVE:
        raise HTTPException(409, "The contract is not out for signature")
    row = (get_service_client().table("docusign_envelopes").select("envelope_id,provider")
           .eq("id", signature["id"]).execute().data[0])
    return {**row, "contract": contract}


@router.post("/{contract_id}/signature/refresh")
def refresh_signature(project_id: UUID, contract_id: UUID, ctx: Context = Depends(require_member)):
    """Asks the provider where the signing is now."""
    found = _active(ctx, project_id, contract_id)
    try:
        esign.sync(found["envelope_id"], found["provider"], ctx.organization_id, str(contract_id))
    except Exception as exc:
        log.exception("Could not follow envelope %s", found["envelope_id"])
        raise HTTPException(502, "Could not reach the signing service. Try again.") from exc
    return _detail(ctx, project_id, contract_id)


@router.post("/{contract_id}/signature/simulate")
def simulate_signature(project_id: UUID, contract_id: UUID, body: SimulateIn, ctx: Context = Depends(require_member)):
    """Test stand-in only: plays the vendor or the company signer."""
    found = _active(ctx, project_id, contract_id)
    if found["provider"] != "console" or not found["contract"]["can_edit"]:
        raise HTTPException(403, "Only test envelopes can be signed this way")
    try:
        esign.get_provider("console").simulate(found["envelope_id"], body.event)
    except ValueError as exc:
        raise HTTPException(409, str(exc)) from exc
    esign.sync(found["envelope_id"], "console", ctx.organization_id, str(contract_id))
    return _detail(ctx, project_id, contract_id)


# ---------------------------------------------------------------------------
# Task 8.12: change orders on signed contracts, decided through the Change order approval.
# ---------------------------------------------------------------------------
class ChangeLineIn(BaseModel):
    line_id: UUID
    amount: Decimal = Field(ge=-10**13, le=10**13, max_digits=15, decimal_places=2)  # + adds, - takes away


class ChangeOrderIn(BaseModel):
    title: str = Field(max_length=200)
    description: str = Field(default="", max_length=10000)
    schedule_days: int = Field(default=0, ge=-3650, le=3650)
    lines: list[ChangeLineIn] = Field(default_factory=list, max_length=200)


@router.post("/{contract_id}/change-orders", status_code=201)
def request_change_order(project_id: UUID, contract_id: UUID, body: ChangeOrderIn, ctx: Context = Depends(require_member)):
    """Starts the Change order approval; nothing changes on the contract until it is approved."""
    run = _rpc("fn_request_change_order", _params(ctx, project_id, p_contract_id=str(contract_id),
                                                  p_data=body.model_dump(mode="json")))
    return {"run_id": run}
