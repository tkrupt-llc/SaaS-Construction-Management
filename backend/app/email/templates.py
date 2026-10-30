"""Email templates: a subject, a plain-text body and a simple HTML body per
email type, filled in from the values queued with it (email_log.payload).
Organizations edit their own wording in Task 4.5b."""
from dataclasses import dataclass
from decimal import Decimal
from html import escape

APP_NAME = "Bid & Vendor Management"


@dataclass(frozen=True)
class Rendered:
    subject: str
    text: str
    html: str


def _amount(values: dict) -> str:
    if values.get("amount") is None:
        return ""
    amount = f"{Decimal(str(values['amount'])):,.2f}"
    return f"{amount} {values['currency']}" if values.get("currency") else amount


def _html(paragraphs: list[str], link: tuple[str, str] | None) -> str:
    body = "".join(f"<p>{escape(p)}</p>" for p in paragraphs if p)
    if link:
        body += f'<p><a href="{escape(link[1], quote=True)}">{escape(link[0])}</a></p>'
    return (f'<div style="font-family:Arial,sans-serif;font-size:14px;line-height:1.5;color:#1f2933">{body}'
            f'<p style="color:#6b7280;font-size:12px">Sent by {escape(APP_NAME)}</p></div>')


def _build(subject: str, paragraphs: list[str], link: tuple[str, str] | None) -> Rendered:
    lines = [p for p in paragraphs if p]
    if link:
        lines.append(f"{link[0]}: {link[1]}")
    return Rendered(subject, "\n\n".join(lines + [f"Sent by {APP_NAME}"]), _html(paragraphs, link))


def render(template: str, values: dict) -> Rendered:
    v = {key: ("" if value is None else value) for key, value in values.items()}
    request = f"{v.get('process_label', 'Request')}: {v.get('title', '')}"
    amount = _amount(values)
    link = ("Open approvals", v["request_url"]) if v.get("request_url") else None

    if template == "invitation":
        return _build(
            f"{v['inviter_name']} invited you to {v['organization_name']}",
            [f"{v['inviter_name']} invited you to join {v['organization_name']} as {v['role_name']} on {APP_NAME}.",
             "Use the link below to create your account or sign in, then accept the invitation."],
            ("Accept the invitation", v["accept_url"]))
    if template == "approval_waiting":
        return _build(
            f"Waiting for your approval: {v.get('title', '')}",
            [f"{request} is waiting for your decision at the step \"{v.get('step_name', '')}\".",
             f"Amount: {amount}" if amount else "", f"Submitted by {v.get('submitter_name', '')}."],
            link)
    if template == "approval_finished":
        outcome = "approved" if v.get("outcome") == "approved" else "rejected"
        return _build(
            f"{'Approved' if outcome == 'approved' else 'Rejected'}: {v.get('title', '')}",
            [f"Your request {request} was {outcome}.", f"Amount: {amount}" if amount else "",
             f"Reason: {v['notes']}" if v.get("notes") else ""],
            link)
    if template == "approval_clarification":
        return _build(
            f"Clarification requested: {v.get('title', '')}",
            [f"An approver asked a question about your request {request}:", str(v.get("notes", "")),
             "Answer it in Approvals so the request can continue."],
            link)
    raise ValueError(f"Unknown email template: {template}")
