"""Sends queued emails: claims due rows from email_log, renders and sends them,
and records the outcome (fn_complete_email retries a failure later, up to 5
attempts). run_forever is started with the app; tests call process_due."""
import asyncio
import logging

from ..config import get_settings
from ..db import get_service_client
from .providers import EmailMessage, Provider, get_provider
from .templates import APP_NAME, render

log = logging.getLogger(__name__)
INTERVAL_SECONDS = 30


def process_due(provider: Provider, limit: int = 20, organization_id: str | None = None) -> int:
    """Send up to `limit` due emails; returns how many were attempted."""
    db = get_service_client()
    rows = db.rpc("fn_claim_emails", {"p_limit": limit, "p_organization_id": organization_id}).execute().data
    frontend = get_settings().frontend_url
    for row in rows:
        subject = None
        try:
            if not row.get("template"):
                raise ValueError("No template on this email")
            rendered = render(row["template"], {"request_url": frontend, **row["payload"]})
            subject = rendered.subject
            org = row["payload"].get("organization_name")
            message_id = provider.send(EmailMessage(
                to=row["recipient_email"], subject=rendered.subject, text=rendered.text, html=rendered.html,
                from_name=f"{org} via {APP_NAME}" if org else APP_NAME, reference=row["id"]))
            db.rpc("fn_complete_email", {"p_id": row["id"], "p_ok": True, "p_subject": subject,
                                         "p_provider_message_id": message_id, "p_error": None}).execute()
        except Exception as exc:  # recorded on the row and retried; one bad email never stops the rest
            log.warning("Email %s failed: %s", row["id"], exc)
            db.rpc("fn_complete_email", {"p_id": row["id"], "p_ok": False, "p_subject": subject,
                                         "p_provider_message_id": None, "p_error": str(exc)}).execute()
    return len(rows)


async def run_forever() -> None:
    provider = get_provider()
    while True:
        try:
            await asyncio.to_thread(process_due, provider)
        except Exception:  # the database may be briefly unreachable; try again next round
            log.exception("Email worker round failed")
        await asyncio.sleep(INTERVAL_SECONDS)
