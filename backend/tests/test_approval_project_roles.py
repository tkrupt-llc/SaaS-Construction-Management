"""Task 7.1 (6/9): approval steps that go to a project role ("this project's PM")."""
from datetime import timedelta

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_approval_engine import decide, inbox_ids, rules, save, start
from test_email import email_of, emails
from test_projects_api import role_id, type_id
from test_approval_reminders import today
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "ar")
    service.table("roles").insert({"organization_id": tenant.org_id, "key": "staff", "name": "Staff"}).execute()
    return tenant


@pytest.fixture(scope="module")
def pm_a(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def pm_b(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def colleague(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def requester(service, org):
    return add_member(service, org.org_id, "staff")


def project_with_pm(service, org, pm, name):
    """A project the admin creates, with `pm` as its Project manager."""
    project = api.post("/projects", headers=headers(org.client),
                       json={"name": name, "project_type_id": type_id(service, org)}).json()
    response = api.put(f"/projects/{project['id']}/team/{pm.user_id}", headers=headers(org.client),
                       json={"project_role_ids": [role_id(service, org)]})
    assert response.status_code == 200, response.text
    return project


def project_pm_step(service, org):
    return [{"name": "Project PM", "approver_project_role_id": role_id(service, org)}]


@pytest.fixture(scope="module")
def projects(service, org, pm_a, pm_b):
    saved = save(org.client, "change_order", project_pm_step(service, org))
    assert saved.status_code == 200, saved.text
    return project_with_pm(service, org, pm_a, "Project A"), project_with_pm(service, org, pm_b, "Project B")


def test_rules_show_the_project_role(service, org, projects):
    step = rules(org.client)["change_order"]["steps"][0]
    assert step["approver_project_role_id"] == role_id(service, org)
    assert step["approver_label"] == "Project manager (this project)"


def test_project_role_step_goes_to_that_projects_role_holders(service, org, pm_a, pm_b, requester, projects):
    project_a, _ = projects
    run = start(service, org.org_id, requester.user_id, project_id=project_a["id"])
    assert run["id"] in inbox_ids(pm_a.client)
    assert run["id"] not in inbox_ids(pm_b.client)
    assert decide(pm_b.client, run["id"], "approved").status_code == 403
    detail = api.get(f"/approvals/requests/{run['id']}", headers=headers(pm_a.client)).json()
    assert detail["can_decide"] is True
    assert detail["steps"][0]["approver_label"] == "Project manager (this project)"
    approved = decide(pm_a.client, run["id"], "approved")
    assert approved.status_code == 200, approved.text
    assert approved.json()["status"] == "approved"


def test_project_role_step_needs_a_project(service, org, requester, projects):
    with pytest.raises(APIError) as refused:
        start(service, org.org_id, requester.user_id, project_id=None)
    assert refused.value.code == "PT422" and "needs a project" in refused.value.message


def test_delegation_covers_project_role_steps(service, org, pm_a, colleague, requester, projects):
    project_a, _ = projects
    now = today(service, org)
    try:
        away = api.post("/approvals/delegations", headers=headers(pm_a.client),
                        json={"delegate_user_id": colleague.user_id, "starts_on": now.isoformat(),
                              "ends_on": (now + timedelta(days=3)).isoformat()})
        assert away.status_code == 200, away.text
        run = start(service, org.org_id, requester.user_id, project_id=project_a["id"])
        assert run["id"] in inbox_ids(colleague.client)
        assert decide(colleague.client, run["id"], "approved").status_code == 200
        decision = (service.table("approval_decisions").select("actor,on_behalf_of").eq("run_id", run["id"])
                    .eq("action", "approved").execute().data[0])
        assert (decision["actor"], decision["on_behalf_of"]) == (colleague.user_id, pm_a.user_id)
    finally:
        service.table("approval_delegations").delete().eq("organization_id", org.org_id).execute()


def test_reminders_and_emails_reach_the_project_role_holders(service, org, pm_a, pm_b, requester, projects):
    project_a, _ = projects
    run = start(service, org.org_id, requester.user_id, project_id=project_a["id"])
    waiting = emails(service, org, email_type="approval_waiting", reference_id=run["id"])
    assert {r["recipient_email"].lower() for r in waiting} == {email_of(service, pm_a.user_id)}
    service.table("approval_run_steps").update({"due_on": (today(service, org) - timedelta(days=1)).isoformat()}) \
        .eq("run_id", run["id"]).execute()
    service.rpc("fn_enqueue_reminders", {}).execute()
    sent = service.table("reminders").select("recipient_user_id").eq("entity_id", run["id"]).execute().data
    assert {r["recipient_user_id"] for r in sent} == {pm_a.user_id}


def test_save_rejects_unknown_or_inactive_project_roles(service, org, projects):
    unknown = [{"name": "x", "approver_project_role_id": "00000000-0000-0000-0000-000000000001"}]
    assert save(org.client, "award", unknown).status_code == 422
    retired = api.post("/projects/setup/roles", headers=headers(org.client),
                       json={"name": "Retired role", "is_active": False}).json()
    assert save(org.client, "award", [{"name": "x", "approver_project_role_id": retired["id"]}]).status_code == 422
    both = [{"name": "x", "approver_role": "admin", "approver_project_role_id": role_id(service, org)}]
    assert save(org.client, "award", both).status_code == 422


def test_a_role_used_by_a_step_cannot_be_deleted(service, org, projects):
    spare = api.post("/projects/setup/roles", headers=headers(org.client), json={"name": "Quantity surveyor"}).json()
    assert save(org.client, "award", [{"name": "QS", "approver_project_role_id": spare["id"]}]).status_code == 200
    try:
        assert api.delete(f"/projects/setup/roles/{spare['id']}", headers=headers(org.client)).status_code == 409
    finally:
        assert save(org.client, "award", [{"name": "Admin approval", "approver_role": "admin"}]).status_code == 200
    assert api.delete(f"/projects/setup/roles/{spare['id']}", headers=headers(org.client)).status_code == 204


def test_reassigning_moves_the_step_to_one_person(service, org, pm_a, colleague, requester, projects):
    project_a, _ = projects
    run = start(service, org.org_id, requester.user_id, project_id=project_a["id"])
    moved = api.post(f"/approvals/requests/{run['id']}/reassign", headers=headers(org.client),
                     json={"user_id": colleague.user_id, "reason": "PM is busy"})
    assert moved.status_code == 200, moved.text
    assert run["id"] in inbox_ids(colleague.client) and run["id"] not in inbox_ids(pm_a.client)
