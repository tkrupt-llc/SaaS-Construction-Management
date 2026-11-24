"""Task 7.11: an approval step that needs more than one approval."""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide, inbox_ids, rules, save, start
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture()
def org(service):
    return _make_tenant(service, "pc")


@pytest.fixture()
def pms(service, org):
    return [add_member(service, org.org_id, "project_manager") for _ in range(3)]


def one_step(client, needed, **extra):
    response = save(client, "change_order", [{"name": "PM review", "approver_role": "project_manager",
                                               "approvals_needed": needed, **extra}])
    assert response.status_code == 200, response.text
    return response.json()


def run(service, run_id):
    return service.table("approval_runs").select("status,current_position").eq("id", run_id).execute().data[0]


def detail(client, run_id):
    response = api.get(f"/approvals/requests/{run_id}", headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()


def test_rules_keep_the_count(org):
    saved = one_step(org.client, 2)
    assert saved["steps"][0]["approvals_needed"] == 2
    assert rules(org.client)["change_order"]["steps"][0]["approvals_needed"] == 2
    person = save(org.client, "change_order", [{"name": "One", "approver_user_id": org.user_id, "approvals_needed": 2}])
    assert person.status_code == 422
    assert save(org.client, "change_order", [{"name": "PM", "approver_role": "project_manager",
                                              "approvals_needed": 11}]).status_code == 422
    # Existing chains keep needing one approval.
    assert rules(org.client)["budget"]["steps"][0]["approvals_needed"] == 1


def test_two_approvals_finish_the_step(service, org, pms):
    one_step(org.client, 2)
    request = start(service, org.org_id, org.user_id)
    first, second, third = pms
    assert request["id"] in inbox_ids(first.client)

    assert decide(first.client, request["id"], "approved").status_code == 200
    assert run(service, request["id"]) == {"status": "pending", "current_position": 1}
    assert request["id"] not in inbox_ids(first.client)              # done their part
    assert request["id"] in inbox_ids(second.client)
    assert decide(first.client, request["id"], "approved").status_code == 409   # counts once
    shown = detail(first.client, request["id"])
    step = shown["steps"][0]
    assert step["approvals_given"] == 1 and step["approvals_needed"] == 2
    assert shown["approve_blocked"]

    assert decide(second.client, request["id"], "approved").status_code == 200
    assert run(service, request["id"])["status"] == "approved"
    names = detail(org.client, request["id"])["steps"][0]["approved_by_names"]
    assert len(names) == 2 and all(names)
    assert request["id"] not in inbox_ids(third.client)


def test_everyone_means_every_holder(service, org, pms):
    one_step(org.client, 0)
    request = start(service, org.org_id, org.user_id)
    for pm in pms[:2]:
        decide(pm.client, request["id"], "approved")
        assert run(service, request["id"])["status"] == "pending"
    decide(pms[2].client, request["id"], "approved")
    assert run(service, request["id"])["status"] == "approved"


def test_the_count_is_capped_at_the_people_able_to_approve(service, org, pms):
    # Ten wanted, three Project Managers; the submitter is one of them and may not approve.
    one_step(org.client, 10)
    request = start(service, org.org_id, pms[0].user_id)
    decide(pms[1].client, request["id"], "approved")
    assert run(service, request["id"])["status"] == "pending"
    decide(pms[2].client, request["id"], "approved")
    assert run(service, request["id"])["status"] == "approved"


def test_one_rejection_ends_the_request(service, org, pms):
    one_step(org.client, 2)
    request = start(service, org.org_id, org.user_id)
    decide(pms[0].client, request["id"], "approved")
    assert decide(pms[1].client, request["id"], "rejected", notes="No").status_code == 200
    assert run(service, request["id"])["status"] == "rejected"


def test_the_next_step_is_announced_once(service, org, pms):
    one_step(org.client, 2)
    request = start(service, org.org_id, org.user_id)
    waiting = lambda: (service.table("email_log").select("id").eq("reference_id", request["id"])
                       .eq("template", "approval_waiting").execute().data)
    sent = len(waiting())
    assert sent == 3                                                  # each Project Manager once
    decide(pms[0].client, request["id"], "approved")
    assert len(waiting()) == sent                                     # no repeat for a partial step


def test_reassigning_hands_the_step_to_one_person(service, org, pms):
    one_step(org.client, 2)
    request = start(service, org.org_id, org.user_id)
    decide(pms[0].client, request["id"], "approved")
    moved = api.post(f"/approvals/requests/{request['id']}/reassign", headers=headers(org.client),
                     json={"user_id": pms[0].user_id, "reason": "Covering"})
    assert moved.status_code == 200, moved.text
    assert decide(pms[0].client, request["id"], "approved").status_code == 200
    assert run(service, request["id"])["status"] == "approved"
