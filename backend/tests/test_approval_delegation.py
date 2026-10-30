"""Phase 4: delegation while away, and reassigning a request."""
from datetime import date, timedelta

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide, inbox_ids, save, start
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "dg")
    # Members who approve nothing in their own right.
    service.table("roles").insert({"organization_id": tenant.org_id, "key": "staff", "name": "Staff"}).execute()
    return tenant


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def requester(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def colleague(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def other(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(autouse=True)
def no_delegations(service, org):
    """Each test starts with nobody away."""
    service.table("approval_delegations").delete().eq("organization_id", org.org_id).execute()


def today(service, org) -> date:
    return date.fromisoformat(service.rpc("fn_org_today", {"p_organization_id": org.org_id}).execute().data)


def delegate(client, delegate_user_id, starts_on, ends_on, user_id=None):
    body = {"delegate_user_id": delegate_user_id, "starts_on": starts_on.isoformat(), "ends_on": ends_on.isoformat()}
    if user_id:
        body["user_id"] = user_id
    return api.post("/approvals/delegations", headers=headers(client), json=body)


def display_name(service, user_id) -> str:
    user = service.table("users").select("email,full_name").eq("id", user_id).execute().data[0]
    return user["full_name"] or user["email"]


def history(client, run_id) -> list[dict]:
    response = api.get(f"/approvals/requests/{run_id}", headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()["history"]


def named_step(user_id, **extra):
    return [{"name": "Named approver", "approver_user_id": user_id, **extra}]


def test_delegate_sees_and_decides_on_behalf(service, org, pm, requester, colleague):
    assert save(org.client, "change_order", named_step(pm.user_id)).status_code == 200
    now = today(service, org)
    created = delegate(pm.client, colleague.user_id, now, now + timedelta(days=5))
    assert created.status_code == 200, created.text
    assert created.json()["active"] is True
    run = start(service, org.org_id, requester.user_id)
    assert run["id"] in inbox_ids(colleague.client)
    assert run["id"] in inbox_ids(pm.client)  # the away person keeps their own access
    assert decide(colleague.client, run["id"], "approved").status_code == 200
    last = history(pm.client, run["id"])[-1]
    assert (last["action"], last["on_behalf_of_name"]) == ("approved", display_name(service, pm.user_id))


def test_delegation_only_counts_inside_its_dates_and_until_cancelled(service, org, pm, requester, colleague):
    assert save(org.client, "change_order", named_step(pm.user_id)).status_code == 200
    now = today(service, org)
    later = delegate(pm.client, colleague.user_id, now + timedelta(days=1), now + timedelta(days=3))
    assert later.status_code == 200, later.text
    run = start(service, org.org_id, requester.user_id)
    assert run["id"] not in inbox_ids(colleague.client)

    api.delete(f"/approvals/delegations/{later.json()['id']}", headers=headers(pm.client))
    current = delegate(pm.client, colleague.user_id, now, now + timedelta(days=3))
    assert run["id"] in inbox_ids(colleague.client)
    assert api.delete(f"/approvals/delegations/{current.json()['id']}", headers=headers(pm.client)).status_code == 204
    assert run["id"] not in inbox_ids(colleague.client)
    assert decide(colleague.client, run["id"], "approved").status_code == 403


def test_delegate_cannot_approve_their_own_request(service, org, pm, requester):
    assert save(org.client, "change_order", named_step(pm.user_id)).status_code == 200
    now = today(service, org)
    assert delegate(pm.client, requester.user_id, now, now).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    assert run["id"] not in inbox_ids(requester.client)
    assert decide(requester.client, run["id"], "approved").status_code == 403


def test_a_direct_approver_never_acts_on_behalf(service, org, pm, requester):
    second_pm = add_member(service, org.org_id, "project_manager")
    assert save(org.client, "change_order", [{"name": "PM", "approver_role": "project_manager"}]).status_code == 200
    now = today(service, org)
    assert delegate(pm.client, second_pm.user_id, now, now).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    assert decide(second_pm.client, run["id"], "approved").status_code == 200
    assert history(second_pm.client, run["id"])[-1]["on_behalf_of_name"] is None


def test_overlapping_and_invalid_delegations_are_refused(service, org, pm, colleague, other):
    now = today(service, org)
    assert delegate(pm.client, colleague.user_id, now, now + timedelta(days=5)).status_code == 200
    assert delegate(pm.client, other.user_id, now + timedelta(days=3), now + timedelta(days=8)).status_code == 409
    assert delegate(pm.client, pm.user_id, now + timedelta(days=10), now + timedelta(days=11)).status_code == 422
    assert delegate(pm.client, other.user_id, now + timedelta(days=12), now + timedelta(days=10)).status_code == 422
    stranger = _make_tenant(service, "dx")
    assert delegate(pm.client, stranger.user_id, now + timedelta(days=20), now + timedelta(days=21)).status_code == 422


def test_no_second_hop(service, org, pm, requester, colleague, other):
    assert save(org.client, "change_order", named_step(pm.user_id)).status_code == 200
    now = today(service, org)
    assert delegate(pm.client, colleague.user_id, now, now).status_code == 200
    assert delegate(colleague.client, other.user_id, now, now).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    assert run["id"] not in inbox_ids(other.client)


def test_only_managers_set_delegations_for_others(service, org, pm, requester, colleague):
    now = today(service, org)
    assert delegate(pm.client, colleague.user_id, now, now, user_id=requester.user_id).status_code == 403
    made = delegate(org.client, colleague.user_id, now, now, user_id=requester.user_id)
    assert made.status_code == 200, made.text
    assert made.json()["user_id"] == requester.user_id
    listed = api.get("/approvals/delegations", headers=headers(org.client)).json()
    assert made.json()["id"] in {d["id"] for d in listed}
    assert api.get("/approvals/delegations", headers=headers(pm.client)).json() == []
    assert api.delete(f"/approvals/delegations/{made.json()['id']}", headers=headers(pm.client)).status_code == 403


def reassign(client, run_id, user_id, reason="PM is on site all week"):
    return api.post(f"/approvals/requests/{run_id}/reassign", headers=headers(client),
                    json={"user_id": user_id, "reason": reason})


def test_admin_reassigns_a_stuck_request(service, org, pm, requester, colleague):
    assert save(org.client, "change_order", named_step(pm.user_id, due_days=3, due_day_type="calendar")).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    now = today(service, org)
    service.table("approval_run_steps").update({"due_on": (now - timedelta(days=4)).isoformat()}) \
        .eq("run_id", run["id"]).execute()
    moved = reassign(org.client, run["id"], colleague.user_id)
    assert moved.status_code == 200, moved.text
    assert run["id"] in inbox_ids(colleague.client) and run["id"] not in inbox_ids(pm.client)
    request = api.get(f"/approvals/requests/{run['id']}", headers=headers(org.client)).json()
    assert request["can_reassign"] is True
    assert request["due_on"] == (now + timedelta(days=3)).isoformat()
    last = request["history"][-1]
    assert (last["action"], last["assigned_to_name"], last["notes"]) == (
        "reassigned", display_name(service, colleague.user_id), "PM is on site all week")
    assert decide(colleague.client, run["id"], "approved").status_code == 200


def test_reassign_is_refused_when_it_should_be(service, org, pm, requester, colleague):
    assert save(org.client, "change_order", named_step(pm.user_id)).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    assert reassign(pm.client, run["id"], colleague.user_id).status_code == 403
    assert api.get(f"/approvals/requests/{run['id']}", headers=headers(pm.client)).json()["can_reassign"] is False
    assert reassign(org.client, run["id"], requester.user_id).status_code == 403
    stranger = _make_tenant(service, "dy")
    assert reassign(org.client, run["id"], stranger.user_id).status_code == 422
    assert reassign(org.client, run["id"], colleague.user_id, reason="  ").status_code == 422
    assert decide(pm.client, run["id"], "approved").status_code == 200
    assert reassign(org.client, run["id"], colleague.user_id).status_code == 409
