"""Phase 4 Task 4.5a: the email service.

Emails are queued in email_log by the action that causes them, and a worker
sends them through a provider. Tests send with fake providers and only process
their own organization's queue (other tests leave queued rows behind)."""
from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide, save, start
from test_roles_permissions import add_member, headers

from app.email.providers import ConsoleProvider, EmailMessage
from app.email.templates import render
from app.email.worker import process_due
from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "em")
    service.table("roles").insert({"organization_id": tenant.org_id, "key": "staff", "name": "Staff"}).execute()
    return tenant


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def colleague(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def requester(service, org):
    return add_member(service, org.org_id, "staff")


class FakeProvider:
    def __init__(self, fail=False):
        self.sent: list[EmailMessage] = []
        self.fail = fail

    def send(self, message: EmailMessage) -> str:
        if self.fail:
            raise RuntimeError("provider down")
        self.sent.append(message)
        return f"fake-{len(self.sent)}"


def emails(service, org, **match) -> list[dict]:
    query = service.table("email_log").select("*").eq("organization_id", org.org_id)
    for column, value in match.items():
        query = query.eq(column, value)
    return query.order("created_at").execute().data


def email_of(service, user_id) -> str:
    return service.table("users").select("email").eq("id", user_id).execute().data[0]["email"].lower()


PM_STEP = [{"name": "PM review", "approver_role": "project_manager", "allowed_actions": ["clarification_requested"]}]


def test_templates_fill_in_and_escape():
    rendered = render("invitation", {"organization_name": "Tkrupt <Builders>", "inviter_name": "Alex",
                                     "role_name": "Project Manager", "accept_url": "https://app/?invite=abc"})
    assert "Tkrupt <Builders>" in rendered.subject
    assert "https://app/?invite=abc" in rendered.text
    assert "Tkrupt &lt;Builders&gt;" in rendered.html and "<Builders>" not in rendered.html


def test_every_template_renders():
    base = {"organization_name": "Org", "title": "Extra rebar", "process_label": "Change order", "amount": 4800, "currency": "USD",
            "step_name": "PM review", "request_url": "https://app/approvals", "notes": "Why?",
            "submitter_name": "Pat", "outcome": "approved"}
    for name in ["approval_waiting", "approval_finished", "approval_clarification"]:
        rendered = render(name, base)
        assert rendered.subject and "Extra rebar" in rendered.text, name
    assert "4,800.00 USD" in render("approval_waiting", base).text
    assert "rejected" in render("approval_finished", {**base, "outcome": "rejected"}).subject.lower()


def test_console_provider_saves_a_readable_file(tmp_path):
    ConsoleProvider(tmp_path).send(EmailMessage(to="a@example.com", subject="Hello there", text="Body",
                                                html="<p>Body</p>", from_name="Org via App", reference="t1"))
    files = list(tmp_path.glob("*.eml"))
    assert len(files) == 1 and "Hello there" in files[0].read_text(encoding="utf-8")
    # A plain copy too, so long links can be copied whole.
    link = "http://localhost:5173/?bid#" + "x" * 60
    ConsoleProvider(tmp_path).send(EmailMessage(to="b@example.com", subject="Link", text=f"Open {link}",
                                                html="<p>Open</p>", from_name="Org", reference="t2"))
    assert any(link in f.read_text(encoding="utf-8") for f in tmp_path.glob("*.txt"))


def test_an_invitation_queues_an_email(service, org):
    created = api.post("/invitations", headers=headers(org.client), json={"email": "new-person@example.com",
                                                                          "role": "project_manager"})
    assert created.status_code == 201, created.text
    queued = emails(service, org, email_type="invitation", reference_id=created.json()["id"])
    assert len(queued) == 1
    row = queued[0]
    assert (row["recipient_email"], row["recipient_type"], row["status"]) == ("new-person@example.com", "invitee", "queued")
    assert row["payload"]["accept_url"].endswith(f"?invite={created.json()['token']}")


def test_a_request_waiting_on_a_step_emails_its_approvers(service, org, pm, colleague, requester):
    assert save(org.client, "change_order", PM_STEP).status_code == 200
    run = start(service, org.org_id, requester.user_id, title="Extra rebar")
    waiting = emails(service, org, email_type="approval_waiting", reference_id=run["id"])
    assert {r["recipient_email"].lower() for r in waiting} == {email_of(service, pm.user_id), email_of(service, colleague.user_id)}
    assert all(r["payload"]["title"] == "Extra rebar" for r in waiting)


def test_the_submitter_hears_about_questions_and_the_outcome(service, org, pm, requester):
    assert save(org.client, "change_order", PM_STEP).status_code == 200
    run = start(service, org.org_id, requester.user_id, title="Window upgrade")
    assert decide(pm.client, run["id"], "clarification_requested", notes="Materials included?").status_code == 200
    asked = emails(service, org, email_type="approval_clarification", reference_id=run["id"])
    assert [(r["recipient_email"].lower(), r["payload"]["notes"]) for r in asked] == [
        (email_of(service, requester.user_id), "Materials included?")]
    assert api.post(f"/approvals/requests/{run['id']}/answer", headers=headers(requester.client),
                    json={"notes": "Yes"}).status_code == 200
    assert decide(pm.client, run["id"], "approved").status_code == 200
    finished = emails(service, org, email_type="approval_finished", reference_id=run["id"])
    assert [(r["recipient_email"].lower(), r["payload"]["outcome"]) for r in finished] == [
        (email_of(service, requester.user_id), "approved")]

    other = start(service, org.org_id, requester.user_id, title="Paint change")
    assert decide(pm.client, other["id"], "rejected", notes="Out of scope").status_code == 200
    assert [r["payload"]["outcome"] for r in emails(service, org, email_type="approval_finished",
                                                    reference_id=other["id"])] == ["rejected"]


def test_the_worker_sends_and_marks_emails_sent(service, org):
    created = api.post("/invitations", headers=headers(org.client), json={"email": "sent-person@example.com",
                                                                          "role": "project_manager"}).json()
    provider = FakeProvider()
    assert process_due(provider, organization_id=org.org_id) >= 1
    assert "sent-person@example.com" in {m.to for m in provider.sent}
    row = emails(service, org, email_type="invitation", reference_id=created["id"])[0]
    assert row["status"] == "sent" and row["provider_message_id"].startswith("fake-") and row["sent_at"]
    assert "accept_url" not in row["payload"]  # the link holds the raw invite token: not kept once sent
    assert emails(service, org, status="queued") == []


def test_a_failing_send_is_retried_then_given_up(service, org):
    queued_id = service.rpc("fn_queue_email", {
        "p_organization_id": org.org_id, "p_recipient_email": "retry@example.com", "p_recipient_type": "invitee",
        "p_email_type": "general", "p_template": "invitation",
        "p_payload": {"organization_name": "Org", "inviter_name": "A", "role_name": "PM", "accept_url": "https://x"},
        "p_reference_type": None, "p_reference_id": None}).execute().data
    process_due(FakeProvider(fail=True), organization_id=org.org_id)
    row = service.table("email_log").select("*").eq("id", queued_id).execute().data[0]
    assert (row["status"], row["retry_count"]) == ("queued", 1)
    assert "provider down" in row["error_message"]
    assert datetime.fromisoformat(row["next_attempt_at"]) > datetime.now(timezone.utc)

    service.table("email_log").update({"retry_count": 4, "next_attempt_at": (datetime.now(timezone.utc) - timedelta(minutes=5)).isoformat()}) \
        .eq("id", queued_id).execute()
    process_due(FakeProvider(fail=True), organization_id=org.org_id)
    row = service.table("email_log").select("status,retry_count,payload").eq("id", queued_id).execute().data[0]
    assert (row["status"], row["retry_count"]) == ("failed", 5)
    assert "accept_url" not in row["payload"]


def test_approval_emails_link_to_their_request():
    from app.email.worker import _link
    run = "3f1c2d9e-0000-0000-0000-000000000001"
    assert _link("https://app.test", {"reference_type": "approval_runs", "reference_id": run}) == f"https://app.test/approvals/{run}"
    assert _link("https://app.test", {"reference_type": "contracts", "reference_id": run}) == "https://app.test"
    assert _link("https://app.test", {}) == "https://app.test"
