"""Block B: sender name and reply-to, template wording, notification preferences
and SES delivery events. Every email comes from the platform address."""
import base64
import datetime
import json
import uuid

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding, rsa
from cryptography.x509.oid import NameOID
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_email import FakeProvider
from test_roles_permissions import add_member, headers

from app.config import get_settings
from app.email import sns
from app.email.templates import render
from app.email.worker import process_due
from app.main import app

api = TestClient(app)


@pytest.fixture()
def org(service):
    return _make_tenant(service, "es")


def queue(service, org, to, template="invitation", recipient_type="invitee", payload=None):
    return service.rpc("fn_queue_email", {
        "p_organization_id": org.org_id, "p_recipient_email": to, "p_recipient_type": recipient_type,
        "p_email_type": "general" if template == "invitation" else template, "p_template": template,
        "p_payload": payload or {"organization_name": "Acme", "inviter_name": "Ann", "role_name": "PM",
                                 "accept_url": "https://x.test/accept"},
        "p_reference_type": None, "p_reference_id": None}).execute().data


def test_sender_name_and_reply_to(service, org):
    member = add_member(service, org.org_id, "project_manager")
    assert api.get("/email-settings", headers=headers(org.client)).json() == {"sender": None}
    body = {"sender_name": "Acme Builders", "reply_to_email": " Office@Acme.test "}
    assert api.put("/email-settings/sender", headers=headers(member.client), json=body).status_code == 403
    saved = api.put("/email-settings/sender", headers=headers(org.client), json=body)
    assert saved.status_code == 200, saved.text
    assert saved.json()["sender"]["reply_to_email"] == "office@acme.test"
    assert api.get("/email-settings", headers=headers(member.client)).json()["sender"]["sender_name"] == "Acme Builders"
    for bad in ({"sender_name": "A\nB"}, {"sender_name": "Acme", "reply_to_email": "not-an-email"},
                {"sender_name": " "}):
        assert api.put("/email-settings/sender", headers=headers(org.client), json=bad).status_code == 422, bad

    to = f"invitee-{uuid.uuid4().hex[:6]}@example.com"
    queue(service, org, to)
    provider = FakeProvider()
    process_due(provider, organization_id=org.org_id)
    sent = [m for m in provider.sent if m.to == to][0]
    assert sent.from_name.startswith("Acme Builders via ") and sent.reply_to == "office@acme.test"


def test_without_settings_the_company_name_is_shown(service, org):
    to = f"invitee-{uuid.uuid4().hex[:6]}@example.com"
    queue(service, org, to)
    provider = FakeProvider()
    process_due(provider, organization_id=org.org_id)
    sent = [m for m in provider.sent if m.to == to][0]
    assert sent.from_name.startswith("Acme via ") and sent.reply_to is None


def test_template_wording_is_escaped_and_checked(service, org):
    member = add_member(service, org.org_id, "project_manager")
    listed = api.get("/email-settings/templates", headers=headers(member.client)).json()
    assert {t["key"] for t in listed} >= {"invitation", "approval_waiting"}
    body = {"subject_template": "Join {{organization_name}}", "text_template": "Hi.\n\n{{inviter_name}} asks you to join."}
    assert api.put("/email-settings/templates/invitation", headers=headers(member.client), json=body).status_code == 403
    assert api.put("/email-settings/templates/invitation", headers=headers(org.client),
                   json={**body, "text_template": "{{secret}}"}).status_code == 422
    assert api.put("/email-settings/templates/nope", headers=headers(org.client), json=body).status_code == 404
    assert api.put("/email-settings/templates/invitation", headers=headers(org.client),
                   json={**body, "subject_template": "Two\nlines"}).status_code == 422
    saved = api.put("/email-settings/templates/invitation", headers=headers(org.client), json=body)
    assert saved.status_code == 200, saved.text
    assert next(t for t in saved.json() if t["key"] == "invitation")["custom"]["subject_template"] == body["subject_template"]

    to = f"invitee-{uuid.uuid4().hex[:6]}@example.com"
    queue(service, org, to, payload={"organization_name": "Acme\nInc", "inviter_name": "<script>x</script>",
                                     "role_name": "PM", "accept_url": "https://x.test/accept"})
    provider = FakeProvider()
    process_due(provider, organization_id=org.org_id)
    sent = [m for m in provider.sent if m.to == to][0]
    assert sent.subject == "Join Acme Inc"
    assert "<script>" not in sent.html and "&lt;script&gt;" in sent.html
    assert "<script>x</script> asks you to join." in sent.text
    assert "https://x.test/accept" in sent.html

    assert api.delete("/email-settings/templates/invitation", headers=headers(org.client)).status_code == 204
    listed = api.get("/email-settings/templates", headers=headers(org.client)).json()
    assert next(t for t in listed if t["key"] == "invitation")["custom"] is None


def test_every_editable_email_shows_its_built_in_wording(org):
    from app.routers.email_settings import TEMPLATES
    from app.email.templates import PLACEHOLDER
    listed = api.get("/email-settings/templates", headers=headers(org.client)).json()
    assert {t["key"] for t in listed} == set(TEMPLATES)
    for item in listed:
        wording = item["built_in"]
        used = set(PLACEHOLDER.findall(wording["subject_template"] + wording["text_template"]))
        assert used and used <= set(item["fields"]), item["key"]
        # The built-in wording is accepted as it stands.
        saved = api.put(f"/email-settings/templates/{item['key']}", headers=headers(org.client), json=wording)
        assert saved.status_code == 200, (item["key"], saved.text)


def test_override_render_builds_html_from_text():
    rendered = render("approval_waiting", {"title": "<b>", "request_url": "https://x.test"},
                      {"subject_template": "Re: {{title}}", "text_template": "One {{title}}\n\nTwo"})
    assert rendered.subject == "Re: <b>"
    assert rendered.html.count("<p>") >= 2 and "&lt;b&gt;" in rendered.html and "<b>" not in rendered.html
    money = render("approval_waiting", {"title": "X", "amount": 5000, "currency": "USD"},
                   {"subject_template": "{{title}}", "text_template": "Amount: {{amount}} {{currency}}"})
    assert "Amount: 5,000.00 USD" in money.text


def test_preferences_steer_approval_emails(service, org):
    member = add_member(service, org.org_id, "project_manager")
    prefs = api.get("/email-settings/notifications", headers=headers(member.client)).json()
    waiting = next(p for p in prefs if p["key"] == "approval_waiting")
    assert waiting["email_enabled"] is None and waiting["email_default"] is True

    payload = {"title": "Budget X", "process_label": "Budget", "request_url": "https://x.test"}
    assert queue(service, org, member.email, "approval_waiting", "user", payload)   # default: emailed
    changed = api.put("/email-settings/notifications/approval_waiting", headers=headers(member.client),
                      json={"email_enabled": False, "in_app_enabled": True})
    assert changed.status_code == 200 and changed.json()["email_enabled"] is False
    assert queue(service, org, member.email, "approval_waiting", "user", payload) is None
    bell = (service.table("notifications").select("title,notification_type").eq("user_id", member.user_id)
            .eq("notification_type", "approval_waiting").execute().data)
    assert len(bell) == 2 and bell[0]["title"] == "Waiting for your approval: Budget X"

    # The bell links an approval entry to its request, as it does for reminders.
    run_id = str(uuid.uuid4())
    service.rpc("fn_queue_email", {
        "p_organization_id": org.org_id, "p_recipient_email": member.email, "p_recipient_type": "user",
        "p_email_type": "approval_waiting", "p_template": "approval_waiting", "p_payload": payload,
        "p_reference_type": "approval_runs", "p_reference_id": run_id}).execute()
    linked = api.get("/notifications", headers=headers(member.client)).json()
    assert any(n["reference_id"] == run_id and n["reference_type"] == "approval_run" for n in linked)
    assert api.get("/notifications/unread-count", headers=headers(member.client)).json()["count"] >= 3

    cleared = api.put("/email-settings/notifications/approval_waiting", headers=headers(member.client), json={})
    assert cleared.json()["email_enabled"] is None
    assert api.put("/email-settings/notifications/nope", headers=headers(member.client), json={}).status_code == 404
    # Invitations are not member notifications, so they always send.
    assert queue(service, org, member.email)


def test_preferences_are_per_member(service, org):
    first = add_member(service, org.org_id, "project_manager")
    second = add_member(service, org.org_id, "project_manager")
    api.put("/email-settings/notifications/approval_finished", headers=headers(first.client), json={"email_enabled": False})
    theirs = api.get("/email-settings/notifications", headers=headers(second.client)).json()
    assert next(p for p in theirs if p["key"] == "approval_finished")["email_enabled"] is None
    assert first.client.table("notification_preferences").select("user_id").execute().data == [{"user_id": first.user_id}]
    assert second.client.table("notification_preferences").select("user_id").execute().data == []


# ---- SES events through SNS -------------------------------------------------------

TOPIC = "arn:aws:sns:us-east-1:123456789012:ses-events"


@pytest.fixture()
def signer(monkeypatch):
    """A key and certificate standing in for Amazon's, and the topic configured."""
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "sns.amazonaws.com")])
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(1).not_valid_before(now).not_valid_after(now + datetime.timedelta(days=1))
            .sign(key, hashes.SHA256()))
    monkeypatch.setattr(sns, "_certificate", lambda url: cert)
    monkeypatch.setattr(get_settings(), "ses_sns_topic_arn", TOPIC)
    return key


def signed(key, message: dict) -> dict:
    fields = sns._FIELDS[message["Type"]]
    text = "".join(f"{k}\n{message[k]}\n" for k in fields if k in message)
    signature = key.sign(text.encode(), padding.PKCS1v15(), hashes.SHA256())
    return {**message, "SignatureVersion": "2", "Signature": base64.b64encode(signature).decode(),
            "SigningCertURL": "https://sns.us-east-1.amazonaws.com/SimpleNotificationService-abc.pem"}


def notification(message_id: str, kind: str = "Delivery") -> dict:
    return {"Type": "Notification", "MessageId": str(uuid.uuid4()), "TopicArn": TOPIC,
            "Timestamp": "2026-11-23T10:00:00.000Z",
            "Message": json.dumps({"eventType": kind, "mail": {"messageId": message_id}})}


def test_ses_events_need_a_topic(monkeypatch):
    monkeypatch.setattr(get_settings(), "ses_sns_topic_arn", "")
    assert api.post("/webhooks/ses/events", json={"Type": "Notification"}).status_code == 503


def test_ses_events_update_the_email_log(service, org, signer):
    row_id = queue(service, org, f"invitee-{uuid.uuid4().hex[:6]}@example.com")
    message_id = f"ses-{uuid.uuid4()}"
    service.table("email_log").update({"status": "sent", "provider_message_id": message_id}).eq("id", row_id).execute()

    assert api.post("/webhooks/ses/events", json=signed(signer, notification(message_id))).status_code == 204
    status = lambda: service.table("email_log").select("status").eq("id", row_id).execute().data[0]["status"]
    assert status() == "delivered"
    assert api.post("/webhooks/ses/events", json=signed(signer, notification(message_id, "Complaint"))).status_code == 204
    assert status() == "complained"
    # A late delivery event never undoes a complaint.
    api.post("/webhooks/ses/events", json=signed(signer, notification(message_id)))
    assert status() == "complained"


def test_ses_events_must_be_signed_for_the_topic(service, org, signer):
    row_id = queue(service, org, f"invitee-{uuid.uuid4().hex[:6]}@example.com")
    message_id = f"ses-{uuid.uuid4()}"
    service.table("email_log").update({"status": "sent", "provider_message_id": message_id}).eq("id", row_id).execute()
    good = signed(signer, notification(message_id))

    tampered = {**good, "Message": json.dumps({"eventType": "Bounce", "mail": {"messageId": message_id}})}
    other_topic = signed(signer, {**notification(message_id), "TopicArn": TOPIC + "-other"})
    unsigned = {k: v for k, v in good.items() if k != "Signature"}
    for body in (tampered, other_topic, unsigned):
        assert api.post("/webhooks/ses/events", json=body).status_code == 403
    assert api.post("/webhooks/ses/events", content=b"not json", headers={"content-type": "application/json"}).status_code == 400
    assert service.table("email_log").select("status").eq("id", row_id).execute().data[0]["status"] == "sent"


def test_certificate_url_must_be_amazon():
    for url in ("http://sns.us-east-1.amazonaws.com/SimpleNotificationService-a.pem",
                "https://evil.test/SimpleNotificationService-a.pem",
                "https://sns.us-east-1.amazonaws.com.evil.test/SimpleNotificationService-a.pem",
                "https://sns.us-east-1.amazonaws.com/other.pem"):
        with pytest.raises(sns.InvalidSnsMessage):
            sns._certificate(url)
