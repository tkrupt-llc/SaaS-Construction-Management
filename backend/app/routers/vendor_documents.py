import logging
import re
import uuid
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, HTTPException, Response, UploadFile
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_permission

# Task 8.3, simplified: files on a vendor, for Manage vendors only (a W-9 can hold a
# Social Security number). Files are opened through links that last a minute.
router = APIRouter(prefix="/vendors/{vendor_id}/documents", tags=["vendors"])
log = logging.getLogger(__name__)
MANAGE = "vendors.manage"
BUCKET = "vendor-documents"
MAX_BYTES = 10 * 1024 * 1024
LINK_SECONDS = 60
# What the file really is, from its first bytes.
KINDS = ((b"%PDF-", "pdf", "application/pdf"), (b"\x89PNG\r\n\x1a\n", "png", "image/png"),
         (b"\xff\xd8\xff", "jpg", "image/jpeg"))


def _rpc(name: str, params: dict):
    try:
        return get_service_client().rpc(name, params).execute().data
    except APIError as exc:
        raise db_error(exc) from exc


def _bucket():
    return get_service_client().storage.from_(BUCKET)


def _rows(ctx: Context, vendor_id: UUID) -> list[dict]:
    db = get_service_client()
    if not (db.table("vendors").select("id").eq("id", str(vendor_id)).eq("organization_id", ctx.organization_id)
            .is_("deleted_at", "null").execute().data):
        raise HTTPException(404, "Vendor not found")
    return (db.table("vendor_documents").select("id,document_type,file_name,file_size,uploaded_at")
            .eq("organization_id", ctx.organization_id).eq("vendor_id", str(vendor_id))
            .order("uploaded_at", desc=True).execute().data)


@router.get("")
def list_documents(vendor_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    return _rows(ctx, vendor_id)


@router.post("", status_code=201)
def upload_document(vendor_id: UUID, document_type: Literal["w9", "insurance_certificate", "license", "other"] = Form(...),
                    file: UploadFile = File(...), ctx: Context = Depends(require_permission(MANAGE))):
    _rows(ctx, vendor_id)
    data = file.file.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise HTTPException(413, "The file must be 10 MB or smaller")
    kind = next(((ext, mime) for start, ext, mime in KINDS if data.startswith(start)), None)
    if not kind:
        raise HTTPException(422, "Upload a PDF, PNG or JPEG file")
    name = re.sub(r"[\x00-\x1f\x7f/\\]", "_", (file.filename or "").strip())[-200:] or f"document.{kind[0]}"
    path = f"{ctx.organization_id}/{vendor_id}/{uuid.uuid4()}.{kind[0]}"
    try:
        _bucket().upload(path, data, {"content-type": kind[1]})
    except Exception as exc:
        log.exception("Vendor document upload failed")
        raise HTTPException(502, "The file could not be stored. Try again.") from exc
    try:
        _rpc("fn_add_vendor_document", {
            "p_organization_id": ctx.organization_id, "p_vendor_id": str(vendor_id), "p_type": document_type,
            "p_file_name": name, "p_file_path": path, "p_file_size": len(data), "p_actor": ctx.user_id})
    except Exception:
        _remove(path)
        raise
    return _rows(ctx, vendor_id)


def _remove(path: str) -> None:
    try:
        _bucket().remove([path])
    except Exception:  # an unlisted file is harmless; nobody can reach it
        log.exception("Could not remove %s from storage", path)


@router.get("/{document_id}/link")
def document_link(vendor_id: UUID, document_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    """A link to download the file, valid for a minute."""
    found = (get_service_client().table("vendor_documents").select("file_path,file_name").eq("id", str(document_id))
             .eq("vendor_id", str(vendor_id)).eq("organization_id", ctx.organization_id).execute().data)
    if not found:
        raise HTTPException(404, "Document not found")
    try:
        signed = _bucket().create_signed_url(found[0]["file_path"], LINK_SECONDS, {"download": found[0]["file_name"]})
    except Exception as exc:
        log.exception("Vendor document link failed")
        raise HTTPException(502, "The file could not be opened. Try again.") from exc
    return {"url": signed["signedURL"]}


@router.delete("/{document_id}", status_code=204)
def delete_document(vendor_id: UUID, document_id: UUID, ctx: Context = Depends(require_permission(MANAGE))):
    _remove(_rpc("fn_delete_vendor_document", {
        "p_organization_id": ctx.organization_id, "p_vendor_id": str(vendor_id), "p_document_id": str(document_id),
        "p_actor": ctx.user_id}))
    return Response(status_code=204)
