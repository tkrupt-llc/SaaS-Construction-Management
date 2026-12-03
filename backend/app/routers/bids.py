import hashlib
import logging
import re
import secrets
import uuid
from datetime import date, datetime
from decimal import Decimal
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, HTTPException, Response, UploadFile
from postgrest.exceptions import APIError
from pydantic import AwareDatetime, BaseModel, Field, ValidationError, field_validator

from ..config import get_settings
from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_visible_project

# Task 8.4, simplified: bid packages and invitations. Project editors, and Manage vendors
# on projects they see, run bidding (checked in the database functions); the team reads.
router = APIRouter(prefix="/projects/{project_id}/bids", tags=["bids"])
# The vendor's side: no login, only the link from the email. The token travels in the
# request body, and after # in the link, so it stays out of server logs.
public_router = APIRouter(prefix="/vendor-bids", tags=["vendor bids"])
# The Bids page: packages on every project the person can see.
board_router = APIRouter(prefix="/bids", tags=["bids"])
log = logging.getLogger(__name__)
BUCKET = "bid-files"
SUBMISSIONS = "bid-submissions"
MAX_BID_FILES = 5  # in one submission
MAX_BYTES = 25 * 1024 * 1024
LINK_SECONDS = 60
PDF_PNG_JPG = ((b"%PDF-", "pdf", "application/pdf"), (b"\x89PNG\r\n\x1a\n", "png", "image/png"),
               (b"\xff\xd8\xff", "jpg", "image/jpeg"))
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


class PackageIn(BaseModel):
    """On an update, only the fields sent change."""
    name: str | None = Field(default=None, max_length=200)
    scope: str | None = Field(default=None, max_length=20000)
    trade_id: UUID | None = None
    deadline: AwareDatetime | None = None
    line_ids: list[UUID] = Field(default_factory=list, max_length=200)
    pricing: Literal["lines", "total"] | None = None  # by budget line, or one total for the package

    @field_validator("name")
    @classmethod
    def one_line(cls, value: str | None) -> str | None:
        if value is not None and ("\n" in value or "\r" in value):
            raise ValueError("The name must be one line")
        return value


class InviteIn(BaseModel):
    vendor_ids: list[UUID] = Field(min_length=1, max_length=50)


class DeadlineIn(BaseModel):
    deadline: AwareDatetime


class LinkIn(BaseModel):
    token: str = Field(min_length=20, max_length=200)


class AnswerIn(BaseModel):
    answer: str = Field(min_length=1, max_length=10000)


class QuestionIn(BaseModel):
    token: str = Field(min_length=20, max_length=200)
    question: str = Field(min_length=1, max_length=5000)


class AwardIn(BaseModel):
    bid_id: UUID
    reason: str = Field(default="", max_length=5000)  # needed when the bid is not the lowest
    notify_others: bool = True


class BidPrice(BaseModel):
    line_id: UUID
    amount: Decimal = Field(ge=0, max_digits=15, decimal_places=2)


class BidIn(BaseModel):
    prices: list[BidPrice] = Field(default_factory=list, max_length=200)  # empty when the package takes one total
    total: Decimal | None = Field(default=None, ge=0, max_digits=15, decimal_places=2)
    includes_tax: bool
    start_date: date | None = None
    exclusions: str = Field(default="", max_length=10000)
    notes: str = Field(default="", max_length=10000)
    keep_file_ids: list[UUID] = Field(default_factory=list, max_length=10)


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _params(ctx: Context, project_id: UUID, **extra) -> dict:
    return {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id), **extra, "p_actor": ctx.user_id}


def _packages(ctx: Context, project_id: UUID) -> dict:
    return _rpc("fn_bid_packages", _params(ctx, project_id))


def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _link() -> dict:
    token = secrets.token_urlsafe(32)
    return {"token_hash": _hash(token), "link": f"{get_settings().frontend_url}/?bid#{token}"}


def _bucket(name: str = BUCKET):
    return get_service_client().storage.from_(name)


def _remove(paths: list[str], bucket: str = BUCKET) -> None:
    if paths:
        try:
            _bucket(bucket).remove(paths)
        except Exception:  # an unlisted file is harmless; nobody can reach it
            log.exception("Could not remove bid files from storage")


def _signed(path: str, name: str, bucket: str = BUCKET) -> dict:
    try:
        return {"url": _bucket(bucket).create_signed_url(path, LINK_SECONDS, {"download": name})["signedURL"]}
    except Exception as exc:
        log.exception("Bid file link failed")
        raise HTTPException(502, "The file could not be opened. Try again.") from exc


def _checked(file: UploadFile) -> tuple[str, str, str, bytes]:
    """The file's name, extension, type and content; the content decides what it is."""
    data = file.file.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise HTTPException(413, "The file must be 25 MB or smaller")
    name = re.sub(r"[\x00-\x1f\x7f/\\]", "_", (file.filename or "").strip())[-200:]
    kind = next(((ext, mime) for start, ext, mime in PDF_PNG_JPG if data.startswith(start)), None)
    if not kind and data.startswith(b"PK\x03\x04") and name.lower().endswith(".xlsx"):
        kind = ("xlsx", XLSX)
    if not kind:
        raise HTTPException(422, "Upload a PDF, PNG, JPEG or Excel (.xlsx) file")
    return name or f"file.{kind[0]}", kind[0], kind[1], data


@router.get("")
def list_packages(project_id: UUID, ctx: Context = Depends(require_member)):
    """The project's packages with their lines, files and invitations, newest first."""
    require_visible_project(ctx, project_id)
    return _packages(ctx, project_id)


@router.post("", status_code=201)
def create_package(project_id: UUID, body: PackageIn, ctx: Context = Depends(require_member)):
    saved = _rpc("fn_save_bid_package", _params(ctx, project_id, p_package_id=None,
                                                p_data=body.model_dump(mode="json", exclude_unset=True)))
    return {"id": saved, **_packages(ctx, project_id)}


@router.patch("/{package_id}")
def update_package(project_id: UUID, package_id: UUID, body: PackageIn, ctx: Context = Depends(require_member)):
    _rpc("fn_save_bid_package", _params(ctx, project_id, p_package_id=str(package_id),
                                        p_data=body.model_dump(mode="json", exclude_unset=True)))
    return _packages(ctx, project_id)


@router.delete("/{package_id}", status_code=204)
def delete_package(project_id: UUID, package_id: UUID, ctx: Context = Depends(require_member)):
    _remove(_rpc("fn_delete_bid_package", _params(ctx, project_id, p_package_id=str(package_id))) or [])
    return Response(status_code=204)


@router.post("/{package_id}/files", status_code=201)
def upload_file(project_id: UUID, package_id: UUID, file: UploadFile = File(...), ctx: Context = Depends(require_member)):
    _rpc("fn_save_bid_package", _params(ctx, project_id, p_package_id=str(package_id), p_data={}))  # may they, and is it a draft
    name, ext, mime, data = _checked(file)
    path = f"{ctx.organization_id}/{package_id}/{uuid.uuid4()}.{ext}"
    try:
        _bucket().upload(path, data, {"content-type": mime})
    except Exception as exc:
        log.exception("Bid file upload failed")
        raise HTTPException(502, "The file could not be stored. Try again.") from exc
    try:
        _rpc("fn_add_bid_file", _params(ctx, project_id, p_package_id=str(package_id), p_file_name=name,
                                        p_file_path=path, p_file_size=len(data)))
    except Exception:
        _remove([path])
        raise
    return _packages(ctx, project_id)


@router.get("/{package_id}/files/{file_id}/link")
def file_link(project_id: UUID, package_id: UUID, file_id: UUID, ctx: Context = Depends(require_member)):
    """A link to download the file, valid for a minute."""
    require_visible_project(ctx, project_id)
    found = (get_service_client().table("bid_package_files").select("file_path,file_name,bid_packages!inner(project_id)")
             .eq("id", str(file_id)).eq("bid_package_id", str(package_id)).eq("organization_id", ctx.organization_id)
             .eq("bid_packages.project_id", str(project_id)).execute().data)
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found[0]["file_path"], found[0]["file_name"])


@router.delete("/{package_id}/files/{file_id}", status_code=204)
def delete_file(project_id: UUID, package_id: UUID, file_id: UUID, ctx: Context = Depends(require_member)):
    _remove([_rpc("fn_delete_bid_file", _params(ctx, project_id, p_package_id=str(package_id), p_file_id=str(file_id)))])
    return Response(status_code=204)


@router.post("/{package_id}/invitations", status_code=201)
def invite(project_id: UUID, package_id: UUID, body: InviteIn, ctx: Context = Depends(require_member)):
    """Email each vendor's primary contact a link. All of them, or none."""
    invites = [{"vendor_id": str(v), **_link()} for v in dict.fromkeys(body.vendor_ids)]
    _rpc("fn_invite_vendors", _params(ctx, project_id, p_package_id=str(package_id), p_invites=invites))
    return _packages(ctx, project_id)


@router.post("/{package_id}/invitations/{invitation_id}/resend")
def resend(project_id: UUID, package_id: UUID, invitation_id: UUID, ctx: Context = Depends(require_member)):
    """A new link to the vendor; the old ones stop working."""
    link = _link()
    _rpc("fn_resend_bid_invitation", _params(ctx, project_id, p_package_id=str(package_id),
                                             p_invitation_id=str(invitation_id), p_token_hash=link["token_hash"],
                                             p_link=link["link"]))
    return _packages(ctx, project_id)


def _links(ctx: Context, package_id: UUID) -> list[dict]:
    """A fresh link for every invited vendor of the package, for an email to all of them."""
    invitations = (get_service_client().table("bid_invitations").select("id").eq("bid_package_id", str(package_id))
                   .eq("organization_id", ctx.organization_id).execute().data)
    return [{"invitation_id": i["id"], **_link()} for i in invitations]


@router.put("/{package_id}/deadline")
def change_deadline(project_id: UUID, package_id: UUID, body: DeadlineIn, ctx: Context = Depends(require_member)):
    """Move an open package's deadline and email every invited vendor."""
    links = _links(ctx, package_id)
    deadline: datetime = body.deadline
    _rpc("fn_change_bid_deadline", _params(ctx, project_id, p_package_id=str(package_id),
                                           p_deadline=deadline.isoformat(), p_links=links))
    return _packages(ctx, project_id)


@router.post("/{package_id}/questions/{question_id}/answer")
def answer_question(project_id: UUID, package_id: UUID, question_id: UUID, body: AnswerIn,
                    ctx: Context = Depends(require_member)):
    """Answer a vendor's question. Every invited vendor is emailed the answer, without the asker's name."""
    _rpc("fn_answer_bid_question", _params(ctx, project_id, p_package_id=str(package_id), p_question_id=str(question_id),
                                           p_answer=body.answer, p_links=_links(ctx, package_id)))
    return _packages(ctx, project_id)


@router.post("/{package_id}/addenda", status_code=201)
def add_addendum(project_id: UUID, package_id: UUID, title: str = Form(min_length=1, max_length=200),
                 description: str = Form(default="", max_length=10000), files: list[UploadFile] = File(default=[]),
                 ctx: Context = Depends(require_member)):
    """Issue a numbered addendum while bidding is open: a note and up to 5 files, emailed to every invited vendor."""
    require_visible_project(ctx, project_id)
    if len(files) > MAX_BID_FILES:
        raise HTTPException(422, f"Add up to {MAX_BID_FILES} files to an addendum")
    checked = [_checked(f) for f in files]
    stored: list[dict] = []
    try:
        for name, ext, mime, data in checked:
            path = f"{ctx.organization_id}/{package_id}/{uuid.uuid4()}.{ext}"
            try:
                _bucket().upload(path, data, {"content-type": mime})
            except Exception as exc:
                log.exception("Addendum file upload failed")
                raise HTTPException(502, "A file could not be stored. Try again.") from exc
            stored.append({"name": name, "path": path, "size": len(data)})
        _rpc("fn_add_bid_addendum", _params(ctx, project_id, p_package_id=str(package_id), p_title=title,
                                            p_description=description, p_files=stored, p_links=_links(ctx, package_id)))
    except Exception:
        _remove([f["path"] for f in stored])
        raise
    return _packages(ctx, project_id)


@router.post("/{package_id}/cancel")
def cancel(project_id: UUID, package_id: UUID, ctx: Context = Depends(require_member)):
    _rpc("fn_cancel_bid_package", _params(ctx, project_id, p_package_id=str(package_id)))
    return _packages(ctx, project_id)


@router.post("/{package_id}/open")
def open_bids(project_id: UUID, package_id: UUID, ctx: Context = Depends(require_member)):
    """Unseal the bids after the deadline, which can then no longer move."""
    _rpc("fn_open_bids", _params(ctx, project_id, p_package_id=str(package_id)))
    return _packages(ctx, project_id)


@router.post("/{package_id}/award", status_code=201)
def request_award(project_id: UUID, package_id: UUID, body: AwardIn, ctx: Context = Depends(require_member)):
    """Task 8.9: ask to award the package to one opened bid. It goes for approval."""
    require_visible_project(ctx, project_id)
    run = _rpc("fn_request_award", _params(ctx, project_id, p_package_id=str(package_id), p_submission_id=str(body.bid_id),
                                         p_reason=body.reason, p_notify_others=body.notify_others))
    return {"run_id": run}


@router.get("/{package_id}/comparison")
def comparison(project_id: UUID, package_id: UUID, ctx: Context = Depends(require_member)):
    """The opened bids side by side, for those who run bidding."""
    return _rpc("fn_bid_comparison", _params(ctx, project_id, p_package_id=str(package_id)))


@router.get("/{package_id}/bid-files/{file_id}/link")
def bid_file_link(project_id: UUID, package_id: UUID, file_id: UUID, ctx: Context = Depends(require_member)):
    """A file a vendor sent with an opened bid."""
    found = _rpc("fn_bid_submission_file", _params(ctx, project_id, p_package_id=str(package_id), p_file_id=str(file_id)))
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"], SUBMISSIONS)


@public_router.post("/open")
def open_link(body: LinkIn):
    """What an invited vendor sees. Nothing about the budget or other vendors."""
    found = _rpc("fn_open_bid_link", {"p_token_hash": _hash(body.token)})
    if not found:
        raise HTTPException(404, "This link is not valid. Use the link in your most recent email.")
    return found


@public_router.post("/files/{file_id}")
def open_file(file_id: UUID, body: LinkIn):
    found = _rpc("fn_bid_link_file", {"p_token_hash": _hash(body.token), "p_file_id": str(file_id)})
    if not found:
        raise HTTPException(404, "File not found")
    return _signed(found["file_path"], found["file_name"])


@public_router.post("/questions")
def ask_question(body: QuestionIn):
    """A vendor's question while bidding is open. The team answers it for every vendor."""
    _rpc("fn_ask_bid_question", {"p_token_hash": _hash(body.token), "p_question": body.question})
    return open_link(LinkIn(token=body.token))


@public_router.post("/submit")
def submit_bid(token: str = Form(min_length=20, max_length=200), bid: str = Form(max_length=100_000),
               files: list[UploadFile] = File(default=[])):
    """The vendor's prices. Submitting again before the deadline replaces the bid."""
    current = open_link(LinkIn(token=token))
    if current["status"] != "open":
        raise HTTPException(409, "This bid is closed")
    try:
        body = BidIn.model_validate_json(bid)
    except ValidationError as exc:
        raise HTTPException(422, "Check the prices and answers, then try again") from exc
    if len(files) > MAX_BID_FILES:
        raise HTTPException(422, f"Add up to {MAX_BID_FILES} files at a time")
    checked = [_checked(f) for f in files]
    stored: list[dict] = []
    try:
        for name, ext, mime, data in checked:
            path = f"{uuid.uuid4()}.{ext}"
            try:
                _bucket(SUBMISSIONS).upload(path, data, {"content-type": mime})
            except Exception as exc:
                log.exception("Bid upload failed")
                raise HTTPException(502, "A file could not be stored. Try again.") from exc
            stored.append({"name": name, "path": path, "size": len(data), "type": mime})
        _rpc("fn_submit_bid", {"p_token_hash": _hash(token), "p_bid": {**body.model_dump(mode="json"), "files": stored}})
    except Exception:
        _remove([f["path"] for f in stored], SUBMISSIONS)
        raise
    return open_link(LinkIn(token=token))


@board_router.get("")
def bid_board(ctx: Context = Depends(require_member)):
    """Every package on the projects you can see, without prices."""
    return _rpc("fn_bid_board", {"p_organization_id": ctx.organization_id, "p_actor": ctx.user_id})


def send_bid_reminders(organization_id: str | None = None) -> int:
    """One reminder to each invited vendor that has not bid, 48 hours before the deadline.
    The email worker calls it; tests pass one organization. Returns how many were sent."""
    due = _rpc("fn_bid_reminders_due", {"p_organization_id": organization_id}) or []
    sent = 0
    for row in due:
        link = _link()
        if _rpc("fn_send_bid_reminder", {"p_invitation_id": row["invitation_id"], "p_token_hash": link["token_hash"],
                                         "p_link": link["link"]}):
            sent += 1
    return sent
