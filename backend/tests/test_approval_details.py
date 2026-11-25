"""What an approver sees on a request, and the budget ledger."""
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_budget_changes import approved, ask, budget, mark
from test_budgets import add_lines, code_ids, decide, org, pm, start, submit, url  # noqa: F401
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def subject(client, run_id):
    response = api.get(f"/approvals/requests/{run_id}", headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()["subject"]


def ledger(org, client):
    return api.get(url(org, "/ledger"), headers=headers(client))


def test_budget_change_shows_the_move_and_its_effect(service, org, pm):
    big, small = approved(org, pm)
    mark(org, pm.client, small["id"])
    run = ask(org, pm.client, funding="contingency", from_line_id=small["id"], to_line_id=big["id"], amount=150,
              schedule_days=5).json()[0]["run_id"]
    seen = subject(org.client, run)
    assert seen["project_name"]
    change = seen["budget_change"]
    assert change["reason"] == "Found during grading" and change["source"] == "site_change"
    assert change["funding"] == "contingency" and change["amount"] == 150 and change["schedule_days"] == 5
    assert (change["to"]["id"], change["to"]["before"], change["to"]["after"]) == (big["id"], 1000, 1150)
    assert (change["from"]["id"], change["from"]["before"], change["from"]["after"]) == (small["id"], 500, 350)
    assert change["total"] == {"before": 1500, "after": 1500}

    decide(org, run)
    after = subject(org.client, run)["budget_change"]
    assert "before" not in after["to"] and "before" not in after["from"] and after["total"] is None
    assert after["amount"] == 150 and after["to"]["label"] == change["to"]["label"]

    extra = ask(org, pm.client, funding="additional", to_line_id=big["id"], amount=300).json()[0]["run_id"]
    change = subject(org.client, extra)["budget_change"]
    assert change["from"] is None and change["total"] == {"before": 1500, "after": 1800}


def test_budget_request_shows_its_lines(org, pm):
    start(org, pm.client)
    codes = code_ids(org)
    add_lines(org, pm.client, [{"cost_code_id": codes[0], "original_amount": 1000}])
    first = submit(org, pm.client)
    assert [x["amount"] for x in subject(org.client, first)["budget"]["lines"]] == [1000]
    decide(org, first, "rejected")
    assert "budget" not in subject(org.client, first)             # the draft moves on after a rejection
    add_lines(org, pm.client, [{"cost_code_id": codes[1], "original_amount": 500}])
    second = submit(org, pm.client)
    assert subject(org.client, second)["budget"]["total"] == 1500
    decide(org, second)
    add_lines(org, pm.client, [{"cost_code_id": codes[2], "original_amount": 0}])
    assert len(subject(org.client, second)["budget"]["lines"]) == 2   # as approved
    assert "budget" not in subject(org.client, first)


def test_schedule_request_shows_its_tasks(service, org, pm):
    service.table("tasks").update({"deleted_at": "2026-01-01T00:00:00Z"}).eq("project_id", org.project_id).execute()
    for name, first, last in (("Grading", "2027-01-04", "2027-01-29"), ("Footings", "2027-02-01", "2027-02-20")):
        api.post(f"/projects/{org.project_id}/tasks", headers=headers(pm.client),
                 json={"name": name, "start_date": first, "end_date": last})
    run = api.post(f"/projects/{org.project_id}/schedule/submit", headers=headers(pm.client)).json()["schedule"]["run_id"]
    schedule = subject(org.client, run)["schedule"]
    assert (schedule["start"], schedule["end"]) == ("2027-01-04", "2027-02-20")
    assert [t["name"] for t in schedule["tasks"]] == ["Grading", "Footings"]
    decide(org, run)
    assert "schedule" not in subject(org.client, run)


def test_details_only_for_those_who_may_open_the_request(service, org, pm):
    big, _ = approved(org, pm)
    run = ask(org, pm.client, funding="additional", to_line_id=big["id"]).json()[0]["run_id"]
    other = _make_tenant(service, "bl")
    engineer = team_member(service, org, "site_engineer")
    for client in (engineer.client, other.client):
        assert api.get(f"/approvals/requests/{run}", headers=headers(client)).status_code == 404
    assert subject(pm.client, run)["budget_change"]["amount"] == 100        # the submitter
    assert service.rpc("fn_approval_subject", {"p_organization_id": other.org_id, "p_run_id": run}).execute().data == {}


def test_ledger_lists_every_movement(org, pm):
    big, small = approved(org, pm)
    move = ask(org, pm.client, funding="line", from_line_id=big["id"], to_line_id=small["id"], amount=200).json()[0]
    refused = ask(org, pm.client, funding="additional", to_line_id=big["id"], amount=999).json()[0]
    decide(org, refused["run_id"], "rejected")
    assert len(ledger(org, pm.client).json()) == 2                           # nothing until approved
    decide(org, move["run_id"])
    added = add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[2], "original_amount": 0}]).json()["lines"]
    line = next(x for x in added if x["id"] not in (big["id"], small["id"]))
    decide(org, ask(org, pm.client, funding="additional", to_line_id=line["id"], amount=300).json()[0]["run_id"])

    rows = ledger(org, pm.client).json()
    assert [(r["kind"], r["amount"], r["total"]) for r in rows] == [
        ("original", 500, 1500), ("original", 1000, 1500),
        ("transfer", -200, 1500), ("transfer", 200, 1500),
        ("added", 0, 1500), ("funding", 300, 1800)]
    assert rows[-1]["total"] == budget(org, pm.client)["totals"]["budget"]
    assert rows[0]["approved_by"] and rows[2]["by"] and rows[2]["approved_by"] and "Rock on site" in rows[2]["note"]
    assert [r["n"] for r in rows] == [1, 2, 3, 4, 5, 6] and rows[5]["line_id"] == line["id"]


def test_ledger_access(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    other = _make_tenant(service, "bm")
    start(org, pm.client)
    add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 10}])
    assert ledger(org, pm.client).json() == []                               # a draft has no ledger
    decide(org, submit(org, pm.client))
    assert len(ledger(org, engineer.client).json()) == 1
    for client in (outsider.client, other.client):
        assert ledger(org, client).status_code == 404
