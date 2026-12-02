"""A Documents area in each project (option B): folders one level deep, files with
versions. Everyone who sees the project reads; project editors change (checked in
the database functions)."""
import logging
import re
import uuid
from uuid import UUID

from fastapi import APIRouter, Depends, File, Form, HTTPException, Response, UploadFile
from pydantic import BaseModel, Field

from ..context import Context
from ..db import get_service_client
from ..permissions import require_member
from .bids import _remove, _rpc, _signed

router = APIRouter(prefix="/projects/{project_id}/documents", tags=["documents"])
log = logging.getLogger(__name__)
BUCKET = "project-documents"
MAX_BYTES = 50 * 1024 * 1024
DOCX = "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


class FolderIn(BaseModel):
    name: str = Field(max_length=100)


class DocumentEdit(BaseModel):
    """Only the fields sent change."""
    name: str | None = Field(default=None, max_length=200)
    folder_id: UUID | None = None


def _params(ctx: Context, project_id: UUID, **extra) -> dict:
    return {"p_organization_id": ctx.organization_id, "p_project_id": str(project_id), **extra, "p_actor": ctx.user_id}


def _listing(ctx: Context, project_id: UUID) -> dict:
    return _rpc("fn_project_documents", _params(ctx, project_id))


def _checked(file: UploadFile) -> tuple[str, str, str, bytes]:
    """The file's name, extension, type and content; the content decides what it is.
    PDF, PNG, JPEG, Word (.docx), Excel (.xlsx) or AutoCAD drawings (.dwg), up to 50 MB."""
    data = file.file.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise HTTPException(413, "The file must be 50 MB or smaller")
    if not data:
        raise HTTPException(422, "The file is empty")
    name = re.sub(r"[\x00-\x1f\x7f/\\]", "_", (file.filename or "").strip())[-200:]
    lower = name.lower()
    if data.startswith(b"%PDF-"):
        kind = ("pdf", "application/pdf")
    elif data.startswith(b"\x89PNG\r\n\x1a\n"):
        kind = ("png", "image/png")
    elif data.startswith(b"\xff\xd8\xff"):
        kind = ("jpg", "image/jpeg")
    elif data.startswith(b"PK\x03\x04") and lower.endswith(".docx"):
        kind = ("docx", DOCX)
    elif data.startswith(b"PK\x03\x04") and lower.endswith(".xlsx"):
        kind = ("xlsx", XLSX)
    elif data.startswith(b"AC10") and lower.endswith(".dwg"):
        kind = ("dwg", "application/acad")
    else:
        raise HTTPException(422, "Upload a PDF, PNG, JPEG, Word (.docx), Excel (.xlsx) or drawing (.dwg) file")
    return name or f"file.{kind[0]}", kind[0], kind[1], data


def _store(ctx: Context, project_id: UUID, file: UploadFile) -> tuple[str, str, int]:
    name, ext, mime, data = _checked(file)
    path = f"{ctx.organization_id}/{project_id}/{uuid.uuid4()}.{ext}"
    try:
        get_service_client().storage.from_(BUCKET).upload(path, data, {"content-type": mime})
    except Exception as exc:
        log.exception("Document upload failed")
        raise HTTPException(502, "The file could not be stored. Try again.") from exc
    return name, path, len(data)


@router.get("")
def list_documents(project_id: UUID, ctx: Context = Depends(require_member)):
    """Folders with their documents, each at its latest version."""
    return _listing(ctx, project_id)


@router.post("/folders", status_code=201)
def add_folder(project_id: UUID, body: FolderIn, ctx: Context = Depends(require_member)):
    _rpc("fn_save_project_folder", _params(ctx, project_id, p_folder_id=None, p_name=body.name))
    return _listing(ctx, project_id)


@router.patch("/folders/{folder_id}")
def rename_folder(project_id: UUID, folder_id: UUID, body: FolderIn, ctx: Context = Depends(require_member)):
    _rpc("fn_save_project_folder", _params(ctx, project_id, p_folder_id=str(folder_id), p_name=body.name))
    return _listing(ctx, project_id)


@router.delete("/folders/{folder_id}")
def delete_folder(project_id: UUID, folder_id: UUID, ctx: Context = Depends(require_member)):
    """Only an empty folder."""
    _rpc("fn_delete_project_folder", _params(ctx, project_id, p_folder_id=str(folder_id)))
    return _listing(ctx, project_id)


@router.post("", status_code=201)
def add_document(project_id: UUID, folder_id: UUID = Form(), name: str = Form(default="", max_length=200),
                 note: str = Form(default="", max_length=500), file: UploadFile = File(...),
                 ctx: Context = Depends(require_member)):
    """A new document; its name defaults to the file's name."""
    _rpc("fn_documents_project", _params(ctx, project_id, p_edit=True))  # may they, before storing
    file_name, path, size = _store(ctx, project_id, file)
    try:
        _rpc("fn_add_project_document", _params(ctx, project_id, p_folder_id=str(folder_id),
                                                p_name=name.strip() or file_name, p_file_name=file_name,
                                                p_file_path=path, p_file_size=size, p_note=note))
    except Exception:
        _remove([path], BUCKET)
        raise
    return _listing(ctx, project_id)


@router.post("/{document_id}/versions", status_code=201)
def add_version(project_id: UUID, document_id: UUID, note: str = Form(default="", max_length=500),
                file: UploadFile = File(...), ctx: Context = Depends(require_member)):
    """A new version; the earlier ones stay downloadable."""
    _rpc("fn_documents_project", _params(ctx, project_id, p_edit=True))
    file_name, path, size = _store(ctx, project_id, file)
    try:
        _rpc("fn_add_project_document_version", _params(ctx, project_id, p_document_id=str(document_id),
                                                        p_file_name=file_name, p_file_path=path, p_file_size=size,
                                                        p_note=note))
    except Exception:
        _remove([path], BUCKET)
        raise
    return _listing(ctx, project_id)


@router.get("/{document_id}/versions")
def versions(project_id: UUID, document_id: UUID, ctx: Context = Depends(require_member)):
    return _rpc("fn_project_document_versions", _params(ctx, project_id, p_document_id=str(document_id)))


@router.get("/{document_id}/versions/{version_id}/link")
def version_link(project_id: UUID, document_id: UUID, version_id: UUID, ctx: Context = Depends(require_member)):
    """A link to download that version, valid for a minute."""
    found = _rpc("fn_project_document_file", _params(ctx, project_id, p_document_id=str(document_id),
                                                     p_version_id=str(version_id)))
    return _signed(found["file_path"], found["file_name"], BUCKET)


@router.patch("/{document_id}")
def update_document(project_id: UUID, document_id: UUID, body: DocumentEdit, ctx: Context = Depends(require_member)):
    """Rename or move to another folder."""
    _rpc("fn_update_project_document", _params(ctx, project_id, p_document_id=str(document_id),
                                               p_data=body.model_dump(mode="json", exclude_unset=True)))
    return _listing(ctx, project_id)


@router.delete("/{document_id}", status_code=204)
def delete_document(project_id: UUID, document_id: UUID, ctx: Context = Depends(require_member)):
    """The document and all its versions."""
    _remove(_rpc("fn_delete_project_document", _params(ctx, project_id, p_document_id=str(document_id))) or [], BUCKET)
    return Response(status_code=204)
