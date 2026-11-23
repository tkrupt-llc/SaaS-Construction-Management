"""Task 7.8: each budget line's history, and new lines on an approved budget."""
import uuid

from fastapi.testclient import TestClient

from test_budget_changes import approved, ask, budget, mark
from test_budgets import add_lines, code_ids, decide, org, pm, start, submit, url  # noqa: F401
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def history(org, client, line_id):
    return api.get(url(org, f"/lines/{line_id}/history"), headers=headers(client))


def test_history_shows_original_changes_and_forecasts(service, org, pm):
    big, small = approved(org, pm)
    first = history(org, pm.client, big["id"]).json()
    assert [h["kind"] for h in first] == ["original"]
    assert first[0]["amount"] == 1000 and first[0]["by"] and first[0]["note"] == "Budget approved"

    mark(org, pm.client, small["id"])
    change = ask(org, pm.client, funding="contingency", from_line_id=small["id"], to_line_id=big["id"], amount=150,
                 title="Rock on site").json()[0]
    decide(org, change["run_id"])
    api.put(url(org, f"/lines/{big['id']}/forecast"), headers=headers(pm.client), json={"amount": 1300, "note": "Steel"})

    rows = history(org, pm.client, big["id"]).json()
    assert [h["kind"] for h in rows] == ["original", "contingency", "forecast"]
    moved = rows[1]
    assert moved["amount"] == 150 and "Rock on site" in moved["note"] and moved["by"] and moved["approved_by"]
    assert rows[2]["amount"] == 1300 and rows[2]["previous"] is None and rows[2]["note"] == "Steel"
    assert [h["amount"] for h in history(org, pm.client, small["id"]).json()] == [500, -150]


def test_history_is_hidden_like_the_budget(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    start(org, pm.client)
    line = add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 10}]).json()["lines"][0]
    assert history(org, pm.client, line["id"]).json()[0]["note"] == "Draft amount"
    assert history(org, engineer.client, line["id"]).status_code == 404       # a draft is for editors only
    assert history(org, outsider.client, line["id"]).status_code == 404
    decide(org, submit(org, pm.client))
    assert history(org, engineer.client, line["id"]).status_code == 200
    assert history(org, pm.client, str(uuid.uuid4())).status_code == 404


def test_an_approved_budget_takes_new_lines_at_zero(service, org, pm):
    approved(org, pm)
    third = code_ids(org)[2]
    refused = add_lines(org, pm.client, [{"cost_code_id": third, "original_amount": 5}])
    assert refused.status_code == 422
    added = add_lines(org, pm.client, [{"cost_code_id": third, "original_amount": 0}])
    assert added.status_code == 201, added.text
    line = next(x for x in added.json()["lines"] if x["cost_code_id"] == third)
    assert line["original_amount"] == 0 and added.json()["budget"]["status"] == "approved"
    assert history(org, pm.client, line["id"]).json()[0]["kind"] == "added"

    # Funded through a change request, then the total rises.
    change = ask(org, pm.client, funding="additional", to_line_id=line["id"], amount=250).json()[0]
    decide(org, change["run_id"])
    assert budget(org, pm.client)["totals"]["budget"] == 1750

    # Not while a change is under review? Lines may still be added; only a budget in review is locked.
    engineer = team_member(service, org, "site_engineer")
    assert add_lines(org, engineer.client, [{"cost_code_id": code_ids(org)[3], "original_amount": 0}]).status_code == 403
    assert add_lines(org, pm.client, [{"cost_code_id": third, "original_amount": 0}]).status_code == 409   # repeat


def test_no_new_lines_while_the_budget_is_in_review(org, pm):
    start(org, pm.client)
    add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 10}])
    submit(org, pm.client)
    assert add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[1], "original_amount": 0}]).status_code == 409
