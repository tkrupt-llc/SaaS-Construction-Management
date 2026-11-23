"""Phase 4: reminders for due and overdue approval steps, shown in-app.

fn_enqueue_reminders runs for every organization; these tests only look at
their own. Time passing is simulated by moving due_on."""
from datetime import date, timedelta

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide, save, start
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "rm")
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


PM_STEP = {"name": "PM review", "approver_role": "project_manager", "allowed_actions": ["on_hold"],
           "due_days": 3, "due_day_type": "calendar"}


def today(service, org) -> date:
    return date.fromisoformat(service.rpc("fn_org_today", {"p_organization_id": org.org_id}).execute().data)


def started_with_due(service, org, requester, due_on: date) -> dict:
    assert save(org.client, "change_order", [PM_STEP]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    service.table("approval_run_steps").update({"due_on": due_on.isoformat()}).eq("run_id", run["id"]).execute()
    return run


def enqueue(service) -> None:
    service.rpc("fn_enqueue_reminders", {}).execute()


def reminders(service, run_id) -> list[dict]:
    return (service.table("reminders").select("kind,recipient_user_id,status,channel,payload")
            .eq("entity_id", run_id).execute().data)


def notifications(service, run_id) -> list[dict]:
    """The reminder entries only: approval requests now also add a "Waiting for your approval" entry."""
    return (service.table("notifications").select("user_id,title,is_read").eq("reference_id", run_id)
            .eq("notification_type", "approval_reminder").execute().data)


def test_reminder_the_day_before(service, org, pm, colleague, requester):
    run = started_with_due(service, org, requester, today(service, org) + timedelta(days=1))
    enqueue(service)
    found = reminders(service, run["id"])
    assert {(r["kind"], r["recipient_user_id"], r["channel"]) for r in found} == {
        ("approval_due", pm.user_id, "both"), ("approval_due", colleague.user_id, "both")}
    assert {(n["user_id"], n["title"]) for n in notifications(service, run["id"])} == {
        (pm.user_id, "Approval due tomorrow: Request"), (colleague.user_id, "Approval due tomorrow: Request")}


def test_overdue_reminder_every_day_once(service, org, pm, colleague, requester):
    run = started_with_due(service, org, requester, today(service, org) - timedelta(days=2))
    enqueue(service)
    enqueue(service)
    found = [r for r in reminders(service, run["id"]) if r["recipient_user_id"] == pm.user_id]
    assert [(r["kind"], r["payload"]["overdue_days"]) for r in found] == [("approval_overdue", 2)]
    titles = [n["title"] for n in notifications(service, run["id"]) if n["user_id"] == pm.user_id]
    assert titles == ["Approval overdue 2 days: Request"]


def test_no_reminders_while_paused_or_for_the_submitter(service, org, pm, requester):
    run = started_with_due(service, org, requester, today(service, org) - timedelta(days=1))
    assert decide(pm.client, run["id"], "on_hold").status_code == 200
    enqueue(service)
    assert reminders(service, run["id"]) == []

    own = add_member(service, org.org_id, "project_manager")
    assert save(org.client, "change_order", [PM_STEP]).status_code == 200
    mine = start(service, org.org_id, own.user_id)
    service.table("approval_run_steps").update({"due_on": (today(service, org) - timedelta(days=1)).isoformat()}) \
        .eq("run_id", mine["id"]).execute()
    enqueue(service)
    assert own.user_id not in {r["recipient_user_id"] for r in reminders(service, mine["id"])}


def test_each_person_is_reminded_once_a_day(service, org, pm, colleague, requester):
    now = today(service, org)
    service.table("approval_delegations").insert({
        "organization_id": org.org_id, "user_id": pm.user_id, "delegate_user_id": colleague.user_id,
        "starts_on": now.isoformat(), "ends_on": now.isoformat(), "created_by": pm.user_id}).execute()
    try:
        run = started_with_due(service, org, requester, now - timedelta(days=1))
        enqueue(service)
        assert [r["recipient_user_id"] for r in reminders(service, run["id"])].count(colleague.user_id) == 1
    finally:
        service.table("approval_delegations").delete().eq("organization_id", org.org_id).execute()


def test_finished_requests_get_no_more_reminders(service, org, pm, requester):
    run = started_with_due(service, org, requester, today(service, org) - timedelta(days=1))
    enqueue(service)
    service.table("reminders").update({"status": "pending"}).eq("entity_id", run["id"]).execute()
    assert decide(pm.client, run["id"], "approved").status_code == 200
    assert {r["status"] for r in reminders(service, run["id"])} == {"cancelled"}
    service.table("reminders").delete().eq("entity_id", run["id"]).execute()
    enqueue(service)
    assert reminders(service, run["id"]) == []


def test_notifications_api(service, org, pm, requester):
    other = _make_tenant(service, "rn")
    run = started_with_due(service, org, requester, today(service, org) - timedelta(days=1))
    enqueue(service)
    listed = api.get("/notifications", headers=headers(pm.client)).json()
    mine = [n for n in listed if n["reference_id"] == run["id"] and n["notification_type"] == "approval_reminder"]
    assert len(mine) == 1 and mine[0]["is_read"] is False and mine[0]["reference_type"] == "approval_run"
    count = api.get("/notifications/unread-count", headers=headers(pm.client)).json()["count"]
    assert count >= 1
    assert api.post(f"/notifications/{mine[0]['id']}/read", headers=headers(pm.client)).status_code == 204
    assert api.get("/notifications/unread-count", headers=headers(pm.client)).json()["count"] == count - 1
    assert api.post(f"/notifications/{mine[0]['id']}/read", headers=headers(other.client)).status_code == 404
    assert api.post("/notifications/read-all", headers=headers(pm.client)).status_code == 204
    assert api.get("/notifications/unread-count", headers=headers(pm.client)).json()["count"] == 0
    assert run["id"] not in {n["reference_id"] for n in api.get("/notifications", headers=headers(other.client)).json()}
