"""Phase 4: approval time limits, due dates and the paused clock.

Dates are compared with the organization's "today" (fn_org_today); tests that
need time to pass move due_on / paused_on directly with the service client."""
from datetime import date, timedelta

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide, rules, save, start
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "dl")


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def requester(service, org):
    return add_member(service, org.org_id, "project_manager")


def today(service, org) -> date:
    return date.fromisoformat(service.rpc("fn_org_today", {"p_organization_id": org.org_id}).execute().data)


def add_business_days(start_day: date, days: int, holidays: set[date]) -> date:
    day = start_day
    while days:
        day += timedelta(days=1)
        if day.weekday() < 5 and day not in holidays:
            days -= 1
    return day


def run_step(service, run_id, position) -> dict:
    return (service.table("approval_run_steps").select("*").eq("run_id", run_id)
            .eq("position", position).execute().data[0])


def get(client, run_id) -> dict:
    response = api.get(f"/approvals/requests/{run_id}", headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()


PM_STEP = {"name": "PM review", "approver_role": "project_manager", "allowed_actions": ["on_hold", "clarification_requested"]}
ADMIN_STEP = {"name": "Admin sign-off", "approver_role": "admin"}


def test_steps_save_a_time_limit(org):
    assert save(org.client, "award", [{**ADMIN_STEP, "due_days": 3, "due_day_type": "business"}]).status_code == 200
    step = rules(org.client)["award"]["steps"][0]
    assert (step["due_days"], step["due_day_type"]) == (3, "business")


def test_time_limit_is_validated(org):
    for bad in [{"due_days": 0, "due_day_type": "business"}, {"due_days": 366, "due_day_type": "calendar"},
                {"due_days": 3}, {"due_day_type": "calendar"}, {"due_days": 3, "due_day_type": "weekly"}]:
        assert save(org.client, "award", [{**ADMIN_STEP, **bad}]).status_code == 422, bad


def test_calendar_due_date_is_set_when_a_step_becomes_current(service, org, pm, requester):
    assert save(org.client, "change_order", [
        {**PM_STEP, "due_days": 2, "due_day_type": "calendar"},
        {**ADMIN_STEP, "due_days": 5, "due_day_type": "business"},
    ]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    now = today(service, org)
    assert run_step(service, run["id"], 1)["due_on"] == (now + timedelta(days=2)).isoformat()
    assert run_step(service, run["id"], 2)["due_on"] is None
    row = next(r for r in api.get("/approvals/inbox", headers=headers(pm.client)).json() if r["id"] == run["id"])
    assert (row["due_on"], row["overdue_days"]) == ((now + timedelta(days=2)).isoformat(), 0)

    assert decide(pm.client, run["id"], "approved").status_code == 200
    expected = service.rpc("fn_add_business_days", {"p_organization_id": org.org_id, "p_start": now.isoformat(),
                                                    "p_days": 5}).execute().data
    assert run_step(service, run["id"], 2)["due_on"] == expected


def test_business_days_skip_weekends_and_holidays(service, org, pm, requester):
    now = today(service, org)
    holiday = add_business_days(now, 1, set())
    service.table("holidays").insert({"organization_id": org.org_id, "holiday_date": holiday.isoformat(),
                                      "name": "Test holiday", "source": "manual"}).execute()
    try:
        assert save(org.client, "change_order", [{**PM_STEP, "due_days": 1, "due_day_type": "business"}]).status_code == 200
        run = start(service, org.org_id, requester.user_id)
        assert run_step(service, run["id"], 1)["due_on"] == add_business_days(now, 1, {holiday}).isoformat()
    finally:
        service.table("holidays").delete().eq("organization_id", org.org_id).eq("holiday_date", holiday.isoformat()).execute()


def test_no_limit_means_no_due_date(service, org, pm, requester):
    assert save(org.client, "change_order", [PM_STEP]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    request = get(pm.client, run["id"])
    assert (request["due_on"], request["overdue_days"]) == (None, 0)


def test_overdue_days_count_from_the_due_date(service, org, pm, requester):
    assert save(org.client, "change_order", [{**PM_STEP, "due_days": 3, "due_day_type": "calendar"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    late = today(service, org) - timedelta(days=2)
    service.table("approval_run_steps").update({"due_on": late.isoformat()}).eq("run_id", run["id"]).execute()
    request = get(pm.client, run["id"])
    assert (request["due_on"], request["overdue_days"]) == (late.isoformat(), 2)


def test_changing_a_limit_leaves_running_requests_alone(service, org, pm, requester):
    assert save(org.client, "change_order", [{**PM_STEP, "due_days": 2, "due_day_type": "calendar"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    before = run_step(service, run["id"], 1)
    assert save(org.client, "change_order", [{**PM_STEP, "due_days": 10, "due_day_type": "calendar"}]).status_code == 200
    after = run_step(service, run["id"], 1)
    assert (after["due_on"], after["due_days"]) == (before["due_on"], 2)


def answer(client, run_id, notes="Answer"):
    return api.post(f"/approvals/requests/{run_id}/answer", headers=headers(client), json={"notes": notes})


def test_hold_pauses_and_release_moves_the_due_date(service, org, pm, requester):
    assert save(org.client, "change_order", [{**PM_STEP, "due_days": 10, "due_day_type": "calendar"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    due = date.fromisoformat(run_step(service, run["id"], 1)["due_on"])
    assert decide(pm.client, run["id"], "on_hold").status_code == 200
    assert get(pm.client, run["id"])["paused"] is True
    now = today(service, org)
    service.table("approval_run_steps").update({"paused_on": (now - timedelta(days=3)).isoformat()}) \
        .eq("run_id", run["id"]).eq("position", 1).execute()
    assert decide(pm.client, run["id"], "hold_released").status_code == 200
    request = get(pm.client, run["id"])
    assert (request["due_on"], request["paused"]) == ((due + timedelta(days=3)).isoformat(), False)


def test_clarification_pauses_until_answered(service, org, pm, requester):
    assert save(org.client, "change_order", [{**PM_STEP, "due_days": 5, "due_day_type": "business"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    due = run_step(service, run["id"], 1)["due_on"]
    assert decide(pm.client, run["id"], "clarification_requested", notes="Materials included?").status_code == 200
    assert get(pm.client, run["id"])["paused"] is True
    now = today(service, org)
    paused_on = (now - timedelta(days=2)).isoformat()
    service.table("approval_run_steps").update({"paused_on": paused_on}).eq("run_id", run["id"]).eq("position", 1).execute()
    assert answer(requester.client, run["id"]).status_code == 200
    paused = service.rpc("fn_business_days_between", {"p_organization_id": org.org_id, "p_from": paused_on,
                                                      "p_to": now.isoformat()}).execute().data
    expected = service.rpc("fn_add_business_days", {"p_organization_id": org.org_id, "p_start": due,
                                                    "p_days": paused}).execute().data
    request = get(pm.client, run["id"])
    assert (request["due_on"], request["paused"]) == (expected, False)


def test_next_step_after_a_hold_starts_a_fresh_clock(service, org, pm, requester):
    assert save(org.client, "change_order", [
        {**PM_STEP, "due_days": 2, "due_day_type": "calendar"},
        {**ADMIN_STEP, "due_days": 3, "due_day_type": "calendar"},
    ]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    assert decide(pm.client, run["id"], "on_hold").status_code == 200
    assert decide(pm.client, run["id"], "hold_released").status_code == 200
    assert decide(pm.client, run["id"], "approved").status_code == 200
    step = run_step(service, run["id"], 2)
    assert (step["due_on"], step["paused_on"]) == ((today(service, org) + timedelta(days=3)).isoformat(), None)
