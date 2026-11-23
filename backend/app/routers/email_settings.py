"""Block B: a company's sender name and reply-to address, its wording for the
built-in emails, and each member's notification preferences. Emails always come
from the platform address, so a company never sends as a domain it does not own."""
import re

from fastapi import APIRouter, Depends, HTTPException, Response
from postgrest.exceptions import APIError
from pydantic import BaseModel, Field, field_validator

from ..context import Context
from ..db import get_service_client
from ..email.templates import BUILT_IN, PLACEHOLDER
from ..errors import db_error
from ..permissions import require_member, require_permission

router = APIRouter(prefix="/email-settings", tags=["email settings"])

# The built-in emails a company may reword, and the values each one can use.
TEMPLATES = {
    "invitation": ("Workspace invitation", {"inviter_name", "organization_name", "role_name", "accept_url"}),
    "approval_waiting": ("Approval needed", {"title", "process_label", "step_name", "amount", "currency",
                                             "submitter_name", "request_url"}),
    "approval_finished": ("Approval outcome", {"title", "process_label", "outcome", "amount", "currency", "notes",
                                               "request_url"}),
    "approval_clarification": ("Clarification requested", {"title", "process_label", "notes", "request_url"}),
    "reminder_approval_due": ("Approval due reminder", {"title", "due_on", "request_url", "organization_name",
                                                        "recipient_name"}),
    "reminder_approval_overdue": ("Approval overdue reminder", {"title", "overdue_days", "request_url",
                                                                "organization_name", "recipient_name"}),
}
EMAIL = re.compile(r"[^\s@<>,;\"]+@(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}")


def _one_line(value: str) -> str:
    if "\r" in value or "\n" in value:
        raise ValueError("Must be one line")
    return value.strip()


class SenderIn(BaseModel):
    sender_name: str = Field(min_length=1, max_length=120)
    reply_to_email: str | None = Field(default=None, max_length=255)

    _name = field_validator("sender_name")(lambda cls, v: _one_line(v))

    @field_validator("reply_to_email")
    @classmethod
    def clean_reply_to(cls, value: str | None) -> str | None:
        if value is None or not value.strip():
            return None
        value = value.strip().lower()
        if not EMAIL.fullmatch(value):
            raise ValueError("Enter a valid email address")
        return value


class TemplateIn(BaseModel):
    subject_template: str = Field(min_length=1, max_length=500)
    text_template: str = Field(min_length=1, max_length=10000)

    _subject = field_validator("subject_template")(lambda cls, v: _one_line(v))


class PreferenceIn(BaseModel):
    """None returns that channel to the catalog default."""
    email_enabled: bool | None = None
    in_app_enabled: bool | None = None


def _sender(organization_id: str) -> dict | None:
    rows = (get_service_client().table("organization_email_settings").select("sender_name,reply_to_email,updated_at")
            .eq("organization_id", organization_id).execute().data)
    return rows[0] if rows else None


@router.get("")
def get_email_settings(ctx: Context = Depends(require_member)):
    """The company's sender name and reply-to address; null until set."""
    return {"sender": _sender(ctx.organization_id)}


@router.put("/sender")
def save_sender(body: SenderIn, ctx: Context = Depends(require_permission("organization.manage"))):
    try:
        get_service_client().table("organization_email_settings").upsert({
            "organization_id": ctx.organization_id, "sender_name": body.sender_name,
            "reply_to_email": body.reply_to_email, "updated_by": ctx.user_id,
        }, on_conflict="organization_id").execute()
    except APIError as exc:
        raise db_error(exc) from exc
    return {"sender": _sender(ctx.organization_id)}


def _templates(organization_id: str) -> list[dict]:
    rows = (get_service_client().table("email_template_overrides")
            .select("template_key,subject_template,text_template,updated_at")
            .eq("organization_id", organization_id).execute().data)
    custom = {row["template_key"]: row for row in rows}
    return [{"key": key, "label": label, "fields": sorted(fields), "custom": custom.get(key),
             "built_in": {"subject_template": BUILT_IN[key][0], "text_template": BUILT_IN[key][1]}}
            for key, (label, fields) in TEMPLATES.items()]


@router.get("/templates")
def list_templates(ctx: Context = Depends(require_member)):
    return _templates(ctx.organization_id)


@router.put("/templates/{template_key}")
def save_template(template_key: str, body: TemplateIn,
                  ctx: Context = Depends(require_permission("organization.manage"))):
    if template_key not in TEMPLATES:
        raise HTTPException(404, "Email template not found")
    used = set(PLACEHOLDER.findall(body.subject_template + "\n" + body.text_template))
    unknown = sorted(used - TEMPLATES[template_key][1])
    if unknown:
        raise HTTPException(422, f"Unknown placeholders: {', '.join(unknown)}")
    try:
        get_service_client().table("email_template_overrides").upsert({
            "organization_id": ctx.organization_id, "template_key": template_key,
            "subject_template": body.subject_template, "text_template": body.text_template,
            "updated_by": ctx.user_id,
        }, on_conflict="organization_id,template_key").execute()
    except APIError as exc:
        raise db_error(exc) from exc
    return _templates(ctx.organization_id)


@router.delete("/templates/{template_key}", status_code=204)
def reset_template(template_key: str, ctx: Context = Depends(require_permission("organization.manage"))):
    """Return a template to the built-in wording."""
    if template_key not in TEMPLATES:
        raise HTTPException(404, "Email template not found")
    (get_service_client().table("email_template_overrides").delete()
     .eq("organization_id", ctx.organization_id).eq("template_key", template_key).execute())
    return Response(status_code=204)


def _preferences(ctx: Context) -> list[dict]:
    db = get_service_client()
    catalog = (db.table("notification_catalog")
               .select("key,label,description,email_available,in_app_available,email_default,in_app_default")
               .order("sort_order").execute().data)
    chosen = (db.table("notification_preferences").select("notification_key,email_enabled,in_app_enabled")
              .eq("organization_id", ctx.organization_id).eq("user_id", ctx.user_id).execute().data)
    by_key = {row["notification_key"]: row for row in chosen}
    return [{**item, "email_enabled": by_key.get(item["key"], {}).get("email_enabled"),
             "in_app_enabled": by_key.get(item["key"], {}).get("in_app_enabled")} for item in catalog]


@router.get("/notifications")
def list_preferences(ctx: Context = Depends(require_member)):
    """The caller's own choices; null means the catalog default."""
    return _preferences(ctx)


@router.put("/notifications/{key}")
def set_preference(key: str, body: PreferenceIn, ctx: Context = Depends(require_member)):
    db = get_service_client()
    found = db.table("notification_catalog").select("email_available,in_app_available").eq("key", key).execute().data
    if not found:
        raise HTTPException(404, "Notification type not found")
    if body.email_enabled is not None and not found[0]["email_available"]:
        raise HTTPException(422, "Email is not offered for this notification")
    if body.in_app_enabled is not None and not found[0]["in_app_available"]:
        raise HTTPException(422, "In-app is not offered for this notification")
    if body.email_enabled is None and body.in_app_enabled is None:
        (db.table("notification_preferences").delete().eq("organization_id", ctx.organization_id)
         .eq("user_id", ctx.user_id).eq("notification_key", key).execute())
    else:
        db.table("notification_preferences").upsert({
            "organization_id": ctx.organization_id, "user_id": ctx.user_id, "notification_key": key,
            "email_enabled": body.email_enabled, "in_app_enabled": body.in_app_enabled,
        }, on_conflict="organization_id,user_id,notification_key").execute()
    return next(row for row in _preferences(ctx) if row["key"] == key)
