"""Phase 3 (Tasks 3.5-3.7): the approval engine.

Modules start requests with fn_start_approval (called here through the service
client, as a module would); people decide through the API."""
import uuid

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
PROCESSES = ["go_no_go", "award", "change_order", "invoice", "retention_release", "budget", "budget_change", "schedule_baseline"]


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ap")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "aq")


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def requester(service, org):
    # Also a Project Manager: their own requests must stay out of their inbox.
    return add_member(service, org.org_id, "project_manager")


def rules(client, **params) -> dict[str, dict]:
    response = api.get("/approvals/rules", headers=headers(client), params=params)
    assert response.status_code == 200, response.text
    return {p["key"]: p for p in response.json()}


def save(client, process: str, steps: list[dict], project_id=None):
    return api.put(f"/approvals/rules/{process}", headers=headers(client),
                   json={"steps": steps, "project_id": project_id})


def start(service, org_id, actor, process="change_order", amount=5000, project_id=None, title="Request"):
    return service.rpc("fn_start_approval", {
        "p_organization_id": org_id, "p_process_key": process, "p_subject_id": str(uuid.uuid4()),
        "p_project_id": project_id, "p_title": title, "p_amount": amount, "p_actor": actor,
    }).execute().data[0]


def decide(client, run_id, action, amount=None, notes=None):
    return api.post(f"/approvals/requests/{run_id}/decision", headers=headers(client),
                    json={"action": action, "amount": amount, "notes": notes})


def inbox_ids(client) -> set[str]:
    response = api.get("/approvals/inbox", headers=headers(client))
    assert response.status_code == 200, response.text
    return {row["id"] for row in response.json()}


PM_THEN_ADMIN = [
    {"name": "Project manager review", "approver_role": "project_manager",
     "allowed_actions": ["partial_approved", "clarification_requested", "on_hold"]},
    {"name": "Admin sign-off", "approver_role": "admin", "applies_above": 1000,
     "allowed_actions": ["amount_adjusted"]},
]


def test_every_process_starts_with_an_admin_approval_step(org, pm):
    found = rules(org.client)
    assert list(found) == PROCESSES
    for process in found.values():
        assert [(s["name"], s["approver_role"]) for s in process["steps"]] == [("Admin approval", "admin")]
        assert set(process["steps"][0]["allowed_actions"]) == set(process["actions"])
        assert process["source"] == "organization" and process["can_edit"] is True
    assert rules(pm.client)["award"]["can_edit"] is False  # may read, not edit
    assert save(pm.client, "award", PM_THEN_ADMIN).status_code == 403


def test_approval_options_are_registered_settings(org):
    response = api.get("/settings", headers=headers(org.client))
    found = {s["key"]: s for s in response.json()}
    for key, default in [("approvals.separation_of_duties", True), ("approvals.later_steps_can_increase", False),
                         ("approvals.one_step_per_person", False)]:
        setting = found[key]
        assert (setting["value"], setting["source"], setting["edit_permission"]) == (default, "platform", "approvals.manage")


def test_rules_are_validated(org):
    assert save(org.client, "award", []).status_code == 422
    assert save(org.client, "award", [{"name": "Both", "approver_role": "admin",
                                        "approver_user_id": org.user_id}]).status_code == 422
    assert save(org.client, "award", [{"name": "x", "approver_role": "no_such_role"}]).status_code == 422
    assert save(org.client, "award", [{"name": "x", "approver_user_id": str(uuid.uuid4())}]).status_code == 422
    # Awards support no partial approvals; go/no-go has no amount to step on.
    assert save(org.client, "award", [{"name": "x", "approver_role": "admin",
                                        "allowed_actions": ["partial_approved"]}]).status_code == 422
    assert save(org.client, "go_no_go", [{"name": "x", "approver_role": "admin", "applies_above": 10}]).status_code == 422
    assert save(org.client, "no_such_process", [{"name": "x", "approver_role": "admin"}]).status_code == 404


def test_a_request_moves_through_its_chain_and_carries_partial_amounts(service, org, pm, requester):
    saved = save(org.client, "change_order", PM_THEN_ADMIN)
    assert saved.status_code == 200, saved.text
    assert [s["approver_label"] for s in saved.json()["steps"]] == ["Project Manager", "Admin"]

    run = start(service, org.org_id, requester.user_id, amount=5000)
    assert (run["status"], run["current_position"], run["current_amount"]) == ("pending", 1, 5000)
    assert run["id"] in inbox_ids(pm.client)
    assert run["id"] not in inbox_ids(requester.client)   # their own request
    assert run["id"] not in inbox_ids(org.client)         # not at the admin step yet

    assert decide(requester.client, run["id"], "approved").status_code == 403    # separation of duties
    assert decide(org.client, run["id"], "approved").status_code == 403          # not this step's approver
    assert decide(pm.client, run["id"], "amount_adjusted", 4000).status_code == 422  # not allowed at this step

    step1 = decide(pm.client, run["id"], "partial_approved", 4000)
    assert step1.status_code == 200, step1.text
    assert (step1.json()["current_position"], step1.json()["current_amount"]) == (2, 4000)
    assert run["id"] in inbox_ids(org.client)

    detail = api.get(f"/approvals/requests/{run['id']}", headers=headers(org.client)).json()
    assert detail["max_amount"] == 4000
    # By default a later step cannot raise what an earlier one cut.
    assert decide(org.client, run["id"], "amount_adjusted", 4500).status_code == 422
    done = decide(org.client, run["id"], "amount_adjusted", 3500)
    assert done.status_code == 200, done.text
    body = done.json()
    assert (body["status"], body["current_amount"], body["current_position"]) == ("approved", 3500, None)
    assert [(s["status"], s["approved_amount"], s["decided_by"]) for s in body["steps"]] == [
        ("approved", 4000, pm.user_id), ("approved", 3500, org.user_id)]
    assert [(h["action"], h["amount"], h["actor"]) for h in body["history"]] == [
        ("submitted", 5000, requester.user_id), ("partial_approved", 4000, pm.user_id),
        ("amount_adjusted", 3500, org.user_id)]
    assert decide(org.client, run["id"], "approved").status_code == 409   # already finished


def test_later_steps_can_raise_the_amount_when_the_company_allows_it(service, org, pm, requester):
    assert save(org.client, "change_order", PM_THEN_ADMIN).status_code == 200
    assert api.put("/settings/approvals.later_steps_can_increase", headers=headers(org.client),
                   json={"value": True}).status_code == 200
    try:
        run = start(service, org.org_id, requester.user_id, amount=5000)
        assert decide(pm.client, run["id"], "partial_approved", 4000).status_code == 200
        detail = api.get(f"/approvals/requests/{run['id']}", headers=headers(org.client)).json()
        assert detail["max_amount"] == 5000
        assert decide(org.client, run["id"], "amount_adjusted", 6000).status_code == 422  # above the request
        done = decide(org.client, run["id"], "amount_adjusted", 4500)
        assert (done.status_code, done.json()["current_amount"]) == (200, 4500)
    finally:
        api.delete("/settings/approvals.later_steps_can_increase", headers=headers(org.client))


def test_steps_can_cover_amount_bands(service, org, requester):
    bands = [{"name": "PM", "approver_role": "project_manager", "applies_up_to": 10000},
             {"name": "Admin", "approver_role": "admin", "applies_above": 10000}]
    saved = save(org.client, "change_order", bands)
    assert saved.status_code == 200, saved.text
    assert [(s["applies_above"], s["applies_up_to"]) for s in saved.json()["steps"]] == [(None, 10000), (10000, None)]
    for amount, steps in [(0, ["PM"]), (10000, ["PM"]), (10000.01, ["Admin"])]:
        run = start(service, org.org_id, requester.user_id, amount=amount)
        detail = api.get(f"/approvals/requests/{run['id']}", headers=headers(requester.client)).json()
        assert [s["name"] for s in detail["steps"]] == steps, amount

    assert save(org.client, "change_order", [{"name": "x", "approver_role": "admin", "applies_above": 500,
                                               "applies_up_to": 500}]).status_code == 422
    assert save(org.client, "go_no_go", [{"name": "x", "approver_role": "admin", "applies_up_to": 10}]).status_code == 422
    # The database checks the band too, for callers other than the API.
    with pytest.raises(APIError):
        service.rpc("fn_save_approval_chain", {
            "p_organization_id": org.org_id, "p_process_key": "change_order", "p_project_id": None,
            "p_steps": [{"name": "x", "approver_role": "admin", "applies_above": 900, "applies_up_to": 100}],
            "p_actor": org.user_id}).execute()


def test_steps_apply_only_above_their_amount(service, org, requester):
    assert save(org.client, "change_order", PM_THEN_ADMIN).status_code == 200
    small = start(service, org.org_id, requester.user_id, amount=1000)   # not above 1000
    detail = api.get(f"/approvals/requests/{small['id']}", headers=headers(requester.client)).json()
    assert [s["name"] for s in detail["steps"]] == ["Project manager review"]

    assert save(org.client, "change_order", [{"name": "Large only", "approver_role": "admin",
                                               "applies_above": 10000}]).status_code == 200
    auto = start(service, org.org_id, requester.user_id, amount=50)
    assert auto["status"] == "approved"
    history = api.get(f"/approvals/requests/{auto['id']}", headers=headers(requester.client)).json()["history"]
    assert [h["action"] for h in history] == ["submitted", "auto_approved"]


def test_reject_revise_clarify_and_hold(service, org, pm, requester):
    assert save(org.client, "change_order", PM_THEN_ADMIN).status_code == 200

    run = start(service, org.org_id, requester.user_id)
    assert decide(pm.client, run["id"], "rejected").status_code == 422          # needs a reason
    assert decide(pm.client, run["id"], "clarification_requested", notes="Which drawing?").status_code == 200
    answered = api.post(f"/approvals/requests/{run['id']}/answer", headers=headers(requester.client),
                        json={"notes": "Rev C"})
    assert answered.status_code == 200 and answered.json()["awaiting_clarification"] is False
    assert decide(pm.client, run["id"], "on_hold").status_code == 200
    assert decide(pm.client, run["id"], "approved").status_code == 409          # release the hold first
    assert decide(pm.client, run["id"], "hold_released").status_code == 200
    rejected = decide(pm.client, run["id"], "rejected", notes="Out of scope")
    assert rejected.json()["status"] == "rejected"
    assert [h["action"] for h in rejected.json()["history"]] == [
        "submitted", "clarification_requested", "clarification_answered", "on_hold", "hold_released", "rejected"]

    # Rejected, the record can be submitted again.
    subject = str(uuid.uuid4())
    args = {"p_organization_id": org.org_id, "p_process_key": "change_order", "p_subject_id": subject,
            "p_project_id": None, "p_title": "Again", "p_amount": 10, "p_actor": requester.user_id}
    first = service.rpc("fn_start_approval", args).execute().data[0]
    with pytest.raises(APIError) as twice:
        service.rpc("fn_start_approval", args).execute()
    assert twice.value.code == "PT409"                                          # one request under way per record
    assert decide(pm.client, first["id"], "rejected", notes="Split the cost").json()["status"] == "rejected"
    assert service.rpc("fn_start_approval", args).execute().data[0]["status"] == "pending"


def test_request_revision_is_no_longer_offered(service, org, pm, requester):
    # Sending back is a rejection with a reason; questions use request clarification.
    for process in rules(org.client).values():
        assert "revision_requested" not in process["actions"]
        assert all("revision_requested" not in step["allowed_actions"] for step in process["steps"])
    assert save(org.client, "change_order", [{"name": "PM", "approver_role": "project_manager",
                                              "allowed_actions": ["revision_requested"]}]).status_code == 422
    assert save(org.client, "change_order", [{"name": "PM", "approver_role": "project_manager"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    assert decide(pm.client, run["id"], "revision_requested", notes="Fix it").status_code == 422
    with pytest.raises(APIError) as refused:
        service.rpc("fn_decide_approval", {"p_organization_id": org.org_id, "p_run_id": run["id"],
                                           "p_action": "revision_requested", "p_amount": None, "p_notes": "Fix it",
                                           "p_actor": pm.user_id}).execute()
    assert refused.value.code == "PT422"


def test_submitter_can_withdraw(service, org, pm, requester):
    run = start(service, org.org_id, requester.user_id)
    assert api.post(f"/approvals/requests/{run['id']}/cancel", headers=headers(pm.client), json={}).status_code == 403
    cancelled = api.post(f"/approvals/requests/{run['id']}/cancel", headers=headers(requester.client), json={})
    assert cancelled.status_code == 200 and cancelled.json()["status"] == "cancelled"
    assert run["id"] not in inbox_ids(pm.client)


def test_a_clarification_request_blocks_approval_until_answered(service, org, pm, requester):
    assert save(org.client, "change_order", PM_THEN_ADMIN).status_code == 200
    run = start(service, org.org_id, requester.user_id)
    asked = decide(pm.client, run["id"], "clarification_requested", notes="Which drawing?")
    assert asked.json()["approve_blocked"] == "Clarification requested: waiting for the submitter to respond."
    assert decide(pm.client, run["id"], "approved").status_code == 409
    assert decide(pm.client, run["id"], "partial_approved", 100).status_code == 409
    assert decide(pm.client, run["id"], "clarification_requested", notes="And?").status_code == 409
    assert decide(pm.client, run["id"], "on_hold").status_code == 200        # holding still works
    assert decide(pm.client, run["id"], "hold_released").status_code == 200
    answered = api.post(f"/approvals/requests/{run['id']}/answer", headers=headers(requester.client),
                        json={"notes": "Rev C"})
    assert answered.json()["awaiting_clarification"] is False
    approved = decide(pm.client, run["id"], "approved")
    assert (approved.status_code, approved.json()["approve_blocked"]) == (200, None)


def test_one_approval_per_person_when_the_company_asks_for_it(service, org, pm, requester):
    chain = [{"name": "PM review", "approver_role": "project_manager"},
             {"name": "Named sign-off", "approver_user_id": pm.user_id}]
    assert save(org.client, "change_order", chain).status_code == 200
    assert api.put("/settings/approvals.one_step_per_person", headers=headers(org.client),
                   json={"value": True}).status_code == 200
    try:
        run = start(service, org.org_id, requester.user_id)
        step1 = decide(pm.client, run["id"], "approved")
        assert step1.status_code == 200 and step1.json()["current_position"] == 2
        assert run["id"] not in inbox_ids(pm.client)
        assert decide(pm.client, run["id"], "approved").status_code == 403
        detail = api.get(f"/approvals/requests/{run['id']}", headers=headers(pm.client)).json()
        assert detail["approve_blocked"] == "You approved an earlier step, so someone else must approve this one."
        assert decide(pm.client, run["id"], "rejected", notes="Over budget").json()["status"] == "rejected"
    finally:
        api.delete("/settings/approvals.one_step_per_person", headers=headers(org.client))

    # Off (the default), the same person may approve both steps.
    run = start(service, org.org_id, requester.user_id)
    assert decide(pm.client, run["id"], "approved").status_code == 200
    assert decide(pm.client, run["id"], "approved").json()["status"] == "approved"


def test_separation_of_duties_can_be_turned_off(service, org, requester):
    assert save(org.client, "award", [{"name": "PM", "approver_role": "project_manager"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id, process="award", amount=100)
    assert decide(requester.client, run["id"], "approved").status_code == 403
    assert api.put("/settings/approvals.separation_of_duties", headers=headers(org.client),
                   json={"value": False}).status_code == 200
    try:
        assert run["id"] in inbox_ids(requester.client)
        assert decide(requester.client, run["id"], "approved").json()["status"] == "approved"
    finally:
        api.delete("/settings/approvals.separation_of_duties", headers=headers(org.client))


def test_named_approver_and_project_override(service, org, pm, requester):
    assert save(org.client, "invoice", [{"name": "Admin", "approver_role": "admin"}]).status_code == 200
    override = save(org.client, "invoice", [{"name": "Named PM", "approver_user_id": pm.user_id}],
                    project_id=org.project_id)
    assert override.status_code == 200, override.text
    assert override.json()["source"] == "project"
    assert rules(org.client)["invoice"]["steps"][0]["name"] == "Admin"          # organization unchanged

    on_project = start(service, org.org_id, requester.user_id, process="invoice", project_id=org.project_id)
    elsewhere = start(service, org.org_id, requester.user_id, process="invoice")
    assert on_project["id"] in inbox_ids(pm.client) and elsewhere["id"] not in inbox_ids(pm.client)
    assert decide(pm.client, on_project["id"], "approved").json()["status"] == "approved"

    removed = api.delete("/approvals/rules/invoice", headers=headers(org.client), params={"project_id": org.project_id})
    assert removed.status_code == 204
    assert rules(org.client, project_id=org.project_id)["invoice"]["source"] == "organization"
    assert api.delete("/approvals/rules/invoice", headers=headers(org.client)).status_code == 422  # organization's stays


def test_a_role_that_approves_cannot_be_deleted(service, org):
    role = api.post("/roles", headers=headers(org.client), json={"name": "Estimator"}).json()
    assert save(org.client, "go_no_go", [{"name": "Estimating", "approver_role": role["key"]}]).status_code == 200
    refused = api.delete(f"/roles/{role['id']}", headers=headers(org.client))
    assert refused.status_code == 409 and "approval" in refused.json()["detail"]
    assert save(org.client, "go_no_go", [{"name": "Admin", "approver_role": "admin"}]).status_code == 200
    assert api.delete(f"/roles/{role['id']}", headers=headers(org.client)).status_code == 204


def test_requests_are_visible_only_to_those_involved(service, org, other, pm, requester):
    assert save(org.client, "retention_release", [{"name": "Admin", "approver_role": "admin"}]).status_code == 200
    run = start(service, org.org_id, requester.user_id, process="retention_release")
    path = f"/approvals/requests/{run['id']}"
    assert api.get(path, headers=headers(requester.client)).json()["can_cancel"] is True
    assert api.get(path, headers=headers(org.client)).json()["can_decide"] is True
    assert api.get(path, headers=headers(pm.client)).status_code == 404         # not involved
    assert api.get("/approvals/requests", headers=headers(pm.client)).status_code == 403
    assert run["id"] in {r["id"] for r in api.get("/approvals/requests", headers=headers(org.client)).json()}

    # Another organization: not found through the API, invisible through row-level security.
    assert api.get(path, headers=headers(other.client)).status_code == 404
    assert decide(other.client, run["id"], "approved").status_code == 404
    assert other.client.table("approval_runs").select("id").eq("id", run["id"]).execute().data == []
    assert other.client.table("approval_steps").select("id").eq("organization_id", org.org_id).execute().data == []
    assert org.client.table("approval_runs").select("id").eq("id", run["id"]).execute().data
    with pytest.raises(APIError) as foreign:
        start(service, other.org_id, requester.user_id, process="retention_release")
    assert foreign.value.code == "PT403"
    with pytest.raises(APIError) as foreign_project:
        start(service, org.org_id, requester.user_id, project_id=other.project_id)
    assert foreign_project.value.code == "PT404"


def test_the_old_fixed_invoice_chain_is_gone(service, org):
    # Invoices are approved through the engine's 'invoice' process only.
    with pytest.raises(APIError):
        service.table("invoice_approvals").select("id").limit(1).execute()
    with pytest.raises(APIError):
        service.rpc("fn_decide_invoice", {
            "p_organization_id": org.org_id, "p_invoice_id": str(uuid.uuid4()), "p_stage": "pm",
            "p_decision": "approved", "p_approved_amount": None, "p_notes": None, "p_decided_by": org.user_id,
        }).execute()
    with pytest.raises(APIError):
        service.table("memberships").select("invoice_approval_stages").limit(1).execute()
    assert service.rpc("fn_my_organizations", {"p_user_id": org.user_id}).execute().data[0]["organization_id"] == org.org_id
