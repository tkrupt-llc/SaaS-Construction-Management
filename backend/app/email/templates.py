"""Email templates: a subject, a plain-text body and a simple HTML body per
email type, filled in from the values queued with it (email_log.payload).
A company may replace the subject and text of a template; its HTML is then built
from that text with every value escaped, so a company never writes HTML."""
from dataclasses import dataclass
from datetime import date
from decimal import Decimal
from html import escape
import re

APP_NAME = "Bid & Vendor Management"
PLACEHOLDER = re.compile(r"{{\s*([a-zA-Z_][a-zA-Z0-9_]*)\s*}}")

# The built-in wording of the emails a company may reword, written with placeholders,
# shown as the starting point in Settings. Each mirrors its branch in render().
BUILT_IN = {
    "invitation": (
        "{{inviter_name}} invited you to {{organization_name}}",
        "{{inviter_name}} invited you to join {{organization_name}} as {{role_name}}.\n\n"
        "Use the link below to create your account or sign in, then accept the invitation."),
    "approval_waiting": (
        "Waiting for your approval: {{title}}",
        "{{process_label}}: {{title}} is waiting for your decision at the step \"{{step_name}}\".\n\n"
        "Amount: {{amount}} {{currency}}\n\nSubmitted by {{submitter_name}}."),
    "approval_finished": (
        "Request {{outcome}}: {{title}}",
        "Your request {{process_label}}: {{title}} was {{outcome}}.\n\n{{notes}}"),
    "approval_clarification": (
        "Clarification requested: {{title}}",
        "An approver asked a question about your request {{process_label}}: {{title}}\n\n{{notes}}\n\n"
        "Answer it in Approvals so the request can continue."),
    "reminder_approval_due": (
        "Approval due soon: {{title}}",
        "Your approval is due on {{due_on}}.\n\n{{title}}"),
    "reminder_approval_overdue": (
        "Approval overdue: {{title}}",
        "Your approval is {{overdue_days}} day(s) overdue.\n\n{{title}}"),
}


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


def _expiry(item: dict) -> str:
    """"Insurance expires on Dec 2, 2026" or "License expired on Nov 20, 2026"."""
    when = date.fromisoformat(str(item.get("date")))
    verb = "expired" if item.get("expired") else "expires"
    return f"{item.get('document', '')} {verb} on {when:%b} {when.day}, {when.year}"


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


def render(template: str, values: dict, override: dict | None = None) -> Rendered:
    v = {key: ("" if value is None else value) for key, value in values.items()}
    request = f"{v.get('process_label', 'Request')}: {v.get('title', '')}"
    amount = _amount(values)
    link = ("Open approvals", v["request_url"]) if v.get("request_url") else None

    if override:
        if values.get("amount") is not None:
            v["amount"] = f"{Decimal(str(values['amount'])):,.2f}"

        def fill(source: str, one_line: bool = False) -> str:
            def replace(match):
                value = str(v.get(match.group(1), ""))
                return " ".join(value.split()) if one_line else value
            return PLACEHOLDER.sub(replace, source)
        subject = " ".join(fill(override["subject_template"], one_line=True).split())
        paragraphs = [p.strip() for p in re.split(r"\n\s*\n", fill(override["text_template"])) if p.strip()]
        target = v.get("accept_url") or v.get("request_url")
        return _build(subject, paragraphs, ("Open in " + APP_NAME, target) if target else None)

    if template == "invitation":
        return _build(
            f"{v['inviter_name']} invited you to {v['organization_name']}",
            [f"{v['inviter_name']} invited you to join {v['organization_name']} as {v['role_name']} on {APP_NAME}.",
             "Use the link below to create your account or sign in, then accept the invitation."],
            ("Accept the invitation", v["accept_url"]))
    if template == "bid_invitation":
        return _build(
            f"{v.get('organization_name', '')} invites you to bid: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} invites you to bid on {v.get('package_name', '')} for {v.get('project_name', '')}.",
             f"Bids are due by {v.get('deadline', '')}.",
             "The link below shows the scope and files. It is personal to you, so please do not forward it."],
            ("View the bid package", v["accept_url"]))
    if template == "bid_deadline_changed":
        return _build(
            f"New bid deadline: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} changed the deadline for {v.get('package_name', '')} on {v.get('project_name', '')}.",
             f"Bids are now due by {v.get('deadline', '')}."],
            ("View the bid package", v["accept_url"]))
    if template == "bid_received":
        return _build(
            f"Bid received: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} received your bid for {v.get('package_name', '')} on {v.get('project_name', '')}"
             f" at {v.get('submitted', '')}." + (f" It replaces your earlier bid (version {v['version']})." if v.get("version", 1) > 1 else ""),
             f"Bids stay sealed until the deadline, {v.get('deadline', '')}. Until then you can replace yours with the link in your invitation."],
            None)
    if template == "bid_cancelled":
        return _build(
            f"Bid cancelled: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} cancelled the bid for {v.get('package_name', '')} on {v.get('project_name', '')}.",
             "You do not need to do anything."], None)
    if template == "bid_reminder":
        return _build(
            f"Reminder: bids due {v.get('deadline', '')} for {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} has not received your bid for {v.get('package_name', '')} on {v.get('project_name', '')} yet.",
             f"Bids are due by {v.get('deadline', '')}. If you do not plan to bid, you can ignore this email."],
            ("View the bid package", v["accept_url"]))
    if template == "bid_question":
        return _build(
            f"Question from {v.get('vendor_name', '')}: {v.get('package_name', '')}",
            [f"{v.get('vendor_name', '')} asked a question about {v.get('package_name', '')} on {v.get('project_name', '')}:",
             v.get("question", ""),
             "Answer it on the package's Questions tab. The answer goes to every invited vendor, without the vendor's name."],
            ("Open the app", v["request_url"]) if v.get("request_url") else None)
    if template == "bid_answer":
        return _build(
            f"Question answered: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} answered a question about {v.get('package_name', '')} on {v.get('project_name', '')}. "
             "It goes to every invited vendor.",
             f"Question: {v.get('question', '')}", f"Answer: {v.get('answer', '')}",
             f"Bids are due by {v.get('deadline', '')}."],
            ("View the bid package", v["accept_url"]))
    if template == "bid_addendum":
        files = int(v.get("files") or 0)
        return _build(
            f"{v.get('addendum_number', 'Addendum')}: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} issued {v.get('addendum_number', 'an addendum')} for {v.get('package_name', '')} "
             f"on {v.get('project_name', '')}: {v.get('title', '')}.",
             v.get("description", ""),
             f"It has {files} new file{'' if files == 1 else 's'}." if files else "",
             f"Please take it into account in your bid. Bids are due by {v.get('deadline', '')}."],
            ("View the bid package", v["accept_url"]))
    if template == "invoice_received":
        return _build(
            f"Invoice {v.get('invoice_number', '')} from {v.get('vendor_name', '')}",
            [f"{v.get('vendor_name', '')} sent invoice {v.get('invoice_number', '')} for {amount} "
             f"against {v.get('contract_number', '')} on {v.get('project_name', '')}.",
             "Open the contract's Invoices tab to review it."],
            ("Open the app", v["request_url"]) if v.get("request_url") else None)
    if template == "invoice_decided":
        outcome = values.get("outcome")
        who = v.get("organization_name", "")
        head = {"approved_for_payment": "approved", "rejected": "rejected", "revision_requested": "returned for changes"}.get(outcome, "decided")
        body = {
            "approved_for_payment": f"{who} approved it for payment of {amount}"
                                    + (f", due by {v.get('due_date')}." if v.get("due_date") else "."),
            "rejected": f"{who} rejected it. Reason: {v.get('reason', '')}",
            "revision_requested": f"{who} asked for changes: {v.get('reason', '')} "
                                  "Send a corrected invoice from your contract link; it replaces this one.",
        }.get(outcome, "")
        return _build(
            f"Invoice {v.get('invoice_number', '')} {head}",
            [f"Hello {v.get('contact_name', '')},",
             f"Your invoice {v.get('invoice_number', '')} on {v.get('contract_number', '')} for {v.get('project_name', '')}:",
             body,
             "Open your contract link from the earlier email to see your invoices."], None)
    if template == "milestone_requested":
        return _build(
            f"Sign-off requested: {v.get('milestone', '')}",
            [f"{v.get('vendor_name', '')} says {v.get('milestone', '')} ({amount}) is done on "
             f"{v.get('contract_number', '')}, {v.get('project_name', '')}.",
             *([f"Their note: {v.get('note')}"] if v.get("note") else []),
             "Open the contract's Milestones tab to see the photos, then approve or reject it."],
            ("Open the app", v["request_url"]) if v.get("request_url") else None)
    if template == "milestone_decided":
        approved = values.get("outcome") == "approved"
        who = v.get("organization_name", "")
        where = f"{v.get('milestone', '')} on {v.get('contract_number', '')} for {v.get('project_name', '')}"
        return _build(
            f"{v.get('milestone', '')} {'approved' if approved else 'needs changes'}",
            [f"Hello {v.get('contact_name', '')},",
             f"{who} signed off {where}. You can now invoice {amount}." if approved else
             f"{who} could not sign off {where}. Reason: {v.get('reason', '')}",
             "Open your contract link from the earlier email to send the invoice." if approved else
             "Once it is fixed, open your contract link from the earlier email and ask for sign-off again."], None)
    if template == "payment_made":
        remaining = Decimal(str(values.get("remaining") or 0))
        left = (f"{_amount({'amount': remaining, 'currency': values.get('currency')})} is still to be paid on it."
                if remaining > 0 else "It is now paid in full.")
        return _build(
            f"Payment sent for invoice {v.get('invoice_number', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} paid {amount} on {v.get('payment_date', '')} for your invoice "
             f"{v.get('invoice_number', '')} on {v.get('contract_number', '')} ({v.get('project_name', '')}). "
             f"Reference: {v.get('reference', '')}.",
             left,
             "Open your contract link from the earlier email to see your invoices and payments."], None)
    if template == "contract_link":
        link = f"{v.get('request_url', '')}/?contract#{values.get('contract_token', '')}"
        return _build(
            f"Your contract {v.get('contract_number', '')} with {v.get('organization_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} has signed contract {v.get('contract_number', '')} ({v.get('title', '')}) "
             f"for {v.get('project_name', '')}.",
             "The link below shows the contract, its files and approved changes. It is personal to you, so please do not forward it. "
             "Any earlier link to this contract no longer works."],
            ("View your contract", link))
    if template == "bid_awarded":
        return _build(
            f"Bid awarded: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} awarded {v.get('package_name', '')} on {v.get('project_name', '')} to you, "
             f"for {amount}." if amount else f"{v.get('organization_name', '')} awarded {v.get('package_name', '')} on {v.get('project_name', '')} to you.",
             f"{v.get('organization_name', '')} will be in touch about the contract."], None)
    if template == "bid_not_selected":
        return _build(
            f"Bid outcome: {v.get('package_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"Thank you for your bid on {v.get('package_name', '')} for {v.get('project_name', '')}. "
             f"{v.get('organization_name', '')} has awarded this work, and your bid was not selected this time.",
             "We hope to invite you again."], None)
    if template == "vendor_documents_expiring":
        return _build(
            f"Please send updated documents: {v.get('vendor_name', '')}",
            [f"Hello {v.get('contact_name', '')},",
             f"{v.get('organization_name', '')} has these documents on file for {v.get('vendor_name', '')}:",
             *(_expiry(i) for i in values.get("items") or []),
             "Please send the renewed certificate or license by replying to this email. "
             "This reminder repeats daily until the dates on file are updated."], None)
    if template == "vendor_expiry_list":
        listed = values.get("vendors") or []
        return _build(
            f"{len(listed)} vendor{'' if len(listed) == 1 else 's'} with expiring insurance or licenses",
            ["These vendors' documents have expired or expire within 14 days:",
             *(f"{x.get('vendor_name', '')}: " + "; ".join(_expiry(i) for i in x.get("items") or []) for x in listed),
             "Update the dates in Vendors once the new documents arrive."],
            ("Open the app", v["request_url"]) if v.get("request_url") else None)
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
    if template == "reminder_approval_due":
        return _build("Approval due soon: " + str(v.get("title", "")),
                      [f"Your approval is due on {v.get('due_on', '')}.", str(v.get("title", ""))],
                      ("Open approvals", v["request_url"]) if v.get("request_url") else None)
    if template == "reminder_approval_overdue":
        return _build("Approval overdue: " + str(v.get("title", "")),
                      [f"Your approval is {v.get('overdue_days', '')} day(s) overdue.", str(v.get("title", ""))],
                      ("Open approvals", v["request_url"]) if v.get("request_url") else None)
    if template == "reminder_bid_deadline":
        return _build("Bid deadline approaching",
                      [f"The bid deadline is {v.get('deadline', '')}.", f"{v.get('days_before', '')} day(s) remain."], None)
    if template == "reminder_payment_due":
        return _build("Payment due soon: " + str(v.get("invoice_number", "")),
                      [f"Invoice {v.get('invoice_number', '')} is due on {v.get('due_date', '')}.",
                       f"Amount: {v.get('amount', '')} {v.get('currency', '')}"], None)
    if template == "reminder_payment_overdue":
        return _build("Payment overdue: " + str(v.get("invoice_number", "")),
                      [f"Invoice {v.get('invoice_number', '')} is {v.get('days_overdue', '')} day(s) overdue.",
                       f"Amount: {v.get('amount', '')} {v.get('currency', '')}"], None)
    if template == "reminder_defect_liability_ending":
        return _build("Defect liability period ending",
                      [f"The defect liability period ends on {v.get('ends_on', '')}."], None)
    if template == "budget_alert":
        return _build(str(v.get("title", "Budget alert")),
                      [f"The forecast for {v.get('project_name', 'a project')} is {v.get('forecast', '')} {v.get('currency', '')}"
                       f" against a budget of {v.get('budget', '')} {v.get('currency', '')}.",
                       f"That is {v.get('variance_percent', '')}% over; your alert level is {v.get('alert_percent', '')}%."],
                      ("Open the project", v["request_url"]) if v.get("request_url") else None)
    if template == "reminder_trial_ending":
        return _build("Your trial is ending",
                      [f"Your trial ends on {str(v.get('trial_ends_at', ''))[:10]}."], None)
    raise ValueError(f"Unknown email template: {template}")
