"""Sends queued emails: claims due rows from email_log, renders and sends them,
and records the outcome (fn_complete_email retries a failure later, up to 5
attempts). run_forever is started with the app; tests call process_due."""
import asyncio
import logging
import time

from .. import esign
from ..config import get_settings
from ..db import get_service_client
from .providers import EmailMessage, Provider, get_provider
from .templates import APP_NAME, render

log = logging.getLogger(__name__)
INTERVAL_SECONDS = 30
EXPIRY_CHECK_SECONDS = 15 * 60
ESIGN_CHECK_SECONDS = 2 * 60  # contracts out for signature, followed without a webhook  # the emails go once a day; checking often catches each company's morning


def _link(frontend: str, row: dict) -> str:
    """Approval emails open their request; the rest open the app."""
    if row.get("reference_type") in ("approval_runs", "approval_run") and row.get("reference_id"):
        return f"{frontend}/approvals/{row['reference_id']}"
    if row.get("reference_type") == "project" and row.get("reference_id"):
        return f"{frontend}/projects/{row['reference_id']}"
    return frontend


def process_due(provider: Provider, limit: int = 20, organization_id: str | None = None) -> int:
    """Send up to `limit` due emails; returns how many were attempted."""
    db = get_service_client()
    rows = db.rpc("fn_claim_emails", {"p_limit": limit, "p_organization_id": organization_id}).execute().data
    frontend = get_settings().frontend_url
    org_settings: dict[str, dict] = {}
    template_overrides: dict[tuple[str, str], dict] = {}
    for row in rows:
        subject = None
        try:
            if not row.get("template"):
                raise ValueError("No template on this email")
            org_id = row["organization_id"]
            if org_id not in org_settings:
                found = (db.table("organization_email_settings").select("sender_name,reply_to_email")
                         .eq("organization_id", org_id).execute().data)
                org_settings[org_id] = found[0] if found else {}
            template_key = (org_id, row["template"])
            if template_key not in template_overrides:
                found = (db.table("email_template_overrides").select("subject_template,text_template")
                         .eq("organization_id", org_id).eq("template_key", row["template"]).execute().data)
                template_overrides[template_key] = found[0] if found else {}
            override = template_overrides[template_key] or None
            rendered = render(row["template"], {"request_url": _link(frontend, row), **row["payload"]}, override)
            subject = rendered.subject
            sender = org_settings[org_id]
            name = sender.get("sender_name") or row["payload"].get("organization_name")
            message_id = provider.send(EmailMessage(
                to=row["recipient_email"], subject=rendered.subject, text=rendered.text, html=rendered.html,
                from_name=f"{name} via {APP_NAME}" if name else APP_NAME,
                reference=row["id"], reply_to=sender.get("reply_to_email") or None))
            db.rpc("fn_complete_email", {"p_id": row["id"], "p_ok": True, "p_subject": subject,
                                         "p_provider_message_id": message_id, "p_error": None}).execute()
        except Exception as exc:  # recorded on the row and retried; one bad email never stops the rest
            log.warning("Email %s failed: %s", row["id"], exc)
            db.rpc("fn_complete_email", {"p_id": row["id"], "p_ok": False, "p_subject": subject,
                                         "p_provider_message_id": None, "p_error": str(exc)}).execute()
    return len(rows)


def process_due_reminders(limit: int = 50) -> int:
    """Move due reminder rows into the email outbox, honoring their resolved channel."""
    db = get_service_client()
    rows = db.rpc("fn_claim_due_reminders", {"p_limit": limit}).execute().data
    completed = 0
    for row in rows:
        email_log_id = None
        try:
            if row["channel"] in ("email", "both"):
                template = f"reminder_{row['kind']}"
                payload = {
                    "organization_name": row["organization_name"],
                    "recipient_name": row["recipient_name"] or "",
                    "timezone": row["organization_timezone"],
                    "request_url": get_settings().frontend_url,
                    **(row.get("payload") or {}),
                }
                email_log_id = db.rpc("fn_queue_email", {
                    "p_organization_id": row["organization_id"],
                    "p_recipient_email": row["recipient_email"],
                    "p_recipient_type": row["recipient_type"],
                    "p_email_type": "general",
                    "p_template": template,
                    "p_payload": payload,
                    "p_reference_type": row["entity_type"],
                    "p_reference_id": row["entity_id"],
                }).execute().data
            db.rpc("fn_complete_reminder", {
                "p_reminder_id": row["reminder_id"], "p_success": True,
                "p_email_log_id": email_log_id,
            }).execute()
            completed += 1
        except Exception as exc:
            log.warning("Reminder %s could not be queued: %s", row["reminder_id"], exc)
            try:
                db.rpc("fn_complete_reminder", {
                    "p_reminder_id": row["reminder_id"], "p_success": False, "p_error": str(exc),
                }).execute()
            except Exception:
                log.exception("Could not report reminder %s failure", row["reminder_id"])
    return completed


def send_bid_reminders() -> int:
    """Reminders to vendors that have not bid, 48 hours before the deadline."""
    from ..routers.bids import send_bid_reminders as send  # the links are made there
    return send()


def queue_budget_alerts() -> int:
    """Task 10.1: one alert per project that newly runs over the organization's alert level."""
    return get_service_client().rpc("fn_queue_budget_alerts", {}).execute().data


def queue_vendor_expiry_emails() -> int:
    """Queue today's expiring-document emails; the database sends each one once a day."""
    return get_service_client().rpc("fn_queue_vendor_expiry_emails", {}).execute().data


async def run_forever() -> None:
    provider = get_provider()
    last_expiry_check = 0.0
    last_esign_check = 0.0
    while True:
        try:
            if time.monotonic() - last_expiry_check >= EXPIRY_CHECK_SECONDS:
                await asyncio.to_thread(queue_vendor_expiry_emails)
                await asyncio.to_thread(send_bid_reminders)
                await asyncio.to_thread(queue_budget_alerts)
                last_expiry_check = time.monotonic()
            if time.monotonic() - last_esign_check >= ESIGN_CHECK_SECONDS:
                await asyncio.to_thread(esign.sync_active)
                last_esign_check = time.monotonic()
            await asyncio.to_thread(process_due_reminders)
            await asyncio.to_thread(process_due, provider)
        except Exception:  # the database may be briefly unreachable; try again next round
            log.exception("Email worker round failed")
        await asyncio.sleep(INTERVAL_SECONDS)
