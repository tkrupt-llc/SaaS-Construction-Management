"""Task 7.9: project tasks and the schedule baseline, through the approval engine."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_budgets import code_ids, decide, pm  # noqa: F401
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture()
def org(service):
    """A fresh company without the seeded task, whose empty dates would block submitting."""
    tenant = _make_tenant(service, "sg")
    service.table("tasks").update({"deleted_at": "2026-01-01T00:00:00Z"}).eq("project_id", tenant.project_id).execute()
    return tenant


def url(org, rest=""):
    return f"/projects/{org.project_id}{rest}"


def add(org, client, **body):
    return api.post(url(org, "/tasks"), headers=headers(client), json={"name": "Grading", **body})


def state(org, client):
    response = api.get(url(org, "/tasks"), headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()


def edit(org, client, task_id, **body):
    return api.patch(url(org, f"/tasks/{task_id}"), headers=headers(client), json=body)


def submit(org, client):
    response = api.post(url(org, "/schedule/submit"), headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()["schedule"]["run_id"]


DATES = {"start_date": "2027-01-04", "end_date": "2027-01-29"}


def test_process_has_no_amount_and_an_admin_step(org):
    rules = api.get("/approvals/rules", headers=headers(org.client)).json()
    found = next(p for p in rules if p["key"] == "schedule_baseline")
    assert found["has_amount"] is False and [s["approver_role"] for s in found["steps"]] == ["admin"]


def test_a_task_needs_only_a_name(org, pm):
    assert state(org, pm.client) == {"tasks": [], "schedule": {"status": "none", "run_id": None, "approved_at": None},
                                     "can_edit": True}
    made = add(org, pm.client)
    assert made.status_code == 201, made.text
    task = made.json()["tasks"][0]
    assert task["name"] == "Grading" and task["start_date"] is None and task["slip_days"] is None
    assert add(org, pm.client, name=" ").status_code == 422


def test_full_task_and_partial_edit(service, org, pm):
    phase = service.table("project_phases").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                                     "name": "Build", "position": 1}).execute().data[0]
    wbs = api.post(url(org, "/wbs"), headers=headers(pm.client), json={"name": "Tower A"}).json()
    code = code_ids(org)[0]
    body = add(org, pm.client, description="Site", phase_id=phase["id"], wbs_item_id=wbs["id"], cost_code_id=code,
               responsible_user_id=pm.user_id, **DATES)
    assert body.status_code == 201, body.text
    task = body.json()["tasks"][0]
    assert task["phase_name"] == "Build" and task["wbs_name"] == "Tower A" and task["cost_code_id"] == code
    assert task["cost_code"] and task["responsible_name"]
    edited = edit(org, pm.client, task["id"], name="Rough grading").json()["tasks"][0]
    assert edited["name"] == "Rough grading" and edited["start_date"] == "2027-01-04"   # the rest stays
    cleared = edit(org, pm.client, task["id"], phase_id=None).json()["tasks"][0]
    assert cleared["phase_id"] is None


def test_task_details_are_checked(service, org, pm):
    other = _make_tenant(service, "sc")
    foreign_wbs = api.post(f"/projects/{other.project_id}/wbs", headers=headers(other.client), json={"name": "X"}).json()
    outsider = add_member(service, org.org_id, "project_manager")
    assert add(org, pm.client, wbs_item_id=foreign_wbs["id"]).status_code == 422
    assert add(org, pm.client, cost_code_id=code_ids(other)[0]).status_code == 422
    assert add(org, pm.client, phase_id=str(uuid.uuid4())).status_code == 422
    assert add(org, pm.client, responsible_user_id=outsider.user_id).status_code == 422   # not on the team
    assert add(org, pm.client, start_date="2027-02-01", end_date="2027-01-01").status_code == 422
    assert edit(org, pm.client, uuid.uuid4(), name="Y").status_code == 404
    task = add(org, pm.client).json()["tasks"][0]
    other_pm = team_member(service, other, "project_manager")
    assert edit(other, other_pm.client, task["id"], name="Y").status_code == 404
    assert api.delete(url(other, f"/tasks/{task['id']}"), headers=headers(other_pm.client)).status_code == 404


def test_delete_hides_the_task(service, org, pm):
    task = add(org, pm.client).json()["tasks"][0]
    assert api.delete(url(org, f"/tasks/{task['id']}"), headers=headers(pm.client)).status_code == 204
    assert state(org, pm.client)["tasks"] == []
    assert edit(org, pm.client, task["id"], name="Y").status_code == 404
    row = service.table("tasks").select("deleted_at").eq("id", task["id"]).execute().data[0]
    assert row["deleted_at"] is not None


def test_submit_needs_tasks_with_dates(org, pm):
    assert api.post(url(org, "/schedule/submit"), headers=headers(pm.client)).status_code == 422
    add(org, pm.client)
    assert api.post(url(org, "/schedule/submit"), headers=headers(pm.client)).status_code == 422


def test_review_locks_then_approval_sets_the_baseline(org, pm):
    task = add(org, pm.client, **DATES).json()["tasks"][0]
    run = submit(org, pm.client)
    review = state(org, pm.client)
    assert review["schedule"]["status"] == "in_review" and review["schedule"]["run_id"] == run
    assert edit(org, pm.client, task["id"], end_date="2027-02-05").status_code == 409
    assert add(org, pm.client).status_code == 409
    assert api.delete(url(org, f"/tasks/{task['id']}"), headers=headers(pm.client)).status_code == 409
    assert api.post(url(org, "/schedule/submit"), headers=headers(pm.client)).status_code == 409

    decide(org, run)
    done = state(org, pm.client)
    assert done["schedule"]["status"] == "approved" and done["schedule"]["approved_at"]
    row = done["tasks"][0]
    assert row["baseline_start"] == "2027-01-04" and row["baseline_end"] == "2027-01-29" and row["slip_days"] == 0

    # Later dates are compared with the baseline, which stays.
    late = edit(org, pm.client, task["id"], end_date="2027-02-05").json()["tasks"][0]
    assert late["baseline_end"] == "2027-01-29" and late["slip_days"] == 7
    early = edit(org, pm.client, task["id"], end_date="2027-01-27").json()["tasks"][0]
    assert early["slip_days"] == -2

    # A task added afterwards has no baseline until the next approval.
    new = next(t for t in add(org, pm.client, name="Paving", **DATES).json()["tasks"] if t["name"] == "Paving")
    assert new["baseline_end"] is None and new["slip_days"] is None


def test_a_new_baseline_replaces_the_old_one(service, org, pm):
    task = add(org, pm.client, **DATES).json()["tasks"][0]
    decide(org, submit(org, pm.client))
    edit(org, pm.client, task["id"], end_date="2027-02-05")
    decide(org, submit(org, pm.client))
    row = state(org, pm.client)["tasks"][0]
    assert row["baseline_end"] == "2027-02-05" and row["slip_days"] == 0
    rows = service.table("schedule_baselines").select("status").eq("project_id", org.project_id).execute().data
    assert [r["status"] for r in rows] == ["approved", "approved"]


def test_rejected_or_withdrawn_leaves_the_baseline(org, pm):
    task = add(org, pm.client, **DATES).json()["tasks"][0]
    decide(org, submit(org, pm.client), "rejected")
    after = state(org, pm.client)
    assert after["schedule"]["status"] == "none" and after["tasks"][0]["baseline_end"] is None
    assert edit(org, pm.client, task["id"], name="Unlocked").status_code == 200
    run = submit(org, pm.client)
    withdrawn = api.post(f"/approvals/requests/{run}/cancel", headers=headers(pm.client), json={"notes": "Not yet"})
    assert withdrawn.status_code == 200, withdrawn.text
    assert state(org, pm.client)["schedule"]["status"] == "none"


def test_access(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    task = add(org, pm.client, **DATES).json()["tasks"][0]
    seen = state(org, engineer.client)
    assert len(seen["tasks"]) == 1 and seen["can_edit"] is False
    assert api.get(url(org, "/tasks"), headers=headers(outsider.client)).status_code == 404
    for client, code in ((engineer.client, 403), (outsider.client, 404)):
        assert add(org, client).status_code == code
        assert edit(org, client, task["id"], name="Y").status_code == code
        assert api.delete(url(org, f"/tasks/{task['id']}"), headers=headers(client)).status_code == code
        assert api.post(url(org, "/schedule/submit"), headers=headers(client)).status_code == code
    # Row access matches: a direct read cannot get round the API.
    assert len(engineer.client.table("tasks").select("id").is_("deleted_at", "null").execute().data) == 1
    assert outsider.client.table("tasks").select("id").execute().data == []


def test_used_items_are_protected(service, org, pm):
    phases = service.table("project_phases").insert([
        {"organization_id": org.org_id, "project_id": org.project_id, "name": name, "position": i + 1}
        for i, name in enumerate(("Design", "Build"))]).execute().data
    wbs = api.post(url(org, "/wbs"), headers=headers(pm.client), json={"name": "Used"}).json()
    add(org, pm.client, phase_id=phases[0]["id"], wbs_item_id=wbs["id"])
    assert api.delete(url(org, f"/wbs/{wbs['id']}"), headers=headers(pm.client)).status_code == 409
    with pytest.raises(Exception, match="used by a task"):
        service.rpc("fn_save_project_phases", {
            "p_organization_id": org.org_id, "p_project_id": org.project_id, "p_actor": org.user_id,
            "p_phases": [{"id": p["id"], "name": p["name"]} for p in phases[1:]]}).execute()
