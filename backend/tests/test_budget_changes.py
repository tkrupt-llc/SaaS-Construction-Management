"""Task 7.10: change requests to an approved budget, through the approval engine."""
import uuid

from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_budgets import add_lines, code_ids, decide, org, pm, start, submit, url  # noqa: F401
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def approved(org, pm, amounts=(1000, 500)):
    """An approved budget; returns its lines, largest first."""
    start(org, pm.client)
    codes = code_ids(org)
    add_lines(org, pm.client, [{"cost_code_id": codes[i], "original_amount": a} for i, a in enumerate(amounts)])
    decide(org, submit(org, pm.client))
    lines = api.get(url(org), headers=headers(pm.client)).json()["lines"]
    return sorted(lines, key=lambda x: -x["original_amount"])


def ask(org, client, **body):
    payload = {"title": "Rock on site", "reason": "Found during grading", "source": "site_change", "amount": 100, **body}
    return api.post(url(org, "/changes"), headers=headers(client), json=payload)


def budget(org, client):
    return api.get(url(org), headers=headers(client)).json()


def changes(org, client):
    return api.get(url(org, "/changes"), headers=headers(client)).json()


def mark(org, client, line_id, value=True):
    return api.put(url(org, f"/lines/{line_id}/contingency"), headers=headers(client), json={"is_contingency": value})


def test_process_starts_with_admin_step(org):
    rules = api.get("/approvals/rules", headers=headers(org.client)).json()
    found = next(p for p in rules if p["key"] == "budget_change")
    assert found["has_amount"] is True and [s["approver_role"] for s in found["steps"]] == ["admin"]


def test_move_between_lines_keeps_the_total_flat(service, org, pm):
    big, small = approved(org, pm)
    made = ask(org, pm.client, funding="line", from_line_id=big["id"], to_line_id=small["id"], amount=200, schedule_days=5)
    assert made.status_code == 201, made.text
    row = made.json()[0]
    assert row["status"] == "in_review" and row["number"] == 1 and row["schedule_days"] == 5
    assert row["to_line"]["id"] == small["id"] and row["from_line"]["id"] == big["id"]
    assert row["requested_by_name"]
    # Nothing moves until it is approved.
    assert budget(org, pm.client)["totals"]["budget"] == 1500

    decide(org, row["run_id"])
    after = budget(org, pm.client)
    lines = {x["id"]: x for x in after["lines"]}
    assert after["totals"]["budget"] == 1500
    assert lines[big["id"]]["revised_amount"] == 800 and lines[big["id"]]["original_amount"] == 1000
    assert lines[small["id"]]["revised_amount"] == 700 and lines[small["id"]]["adjustments_total"] == 200
    assert lines[big["id"]]["forecast_at_completion"] == 800 and lines[small["id"]]["forecast_at_completion"] == 700
    assert changes(org, pm.client)[0]["status"] == "approved"
    rows = service.table("budget_adjustments").select("*").in_("budget_line_id", [big["id"], small["id"]]).execute().data
    assert sorted(r["amount"] for r in rows) == [-200, 200]
    assert {r["kind"] for r in rows} == {"transfer"} and len({r["transfer_id"] for r in rows}) == 1
    assert rows[0]["created_by"] == pm.user_id and "Rock on site" in rows[0]["reason"]


def test_additional_funding_raises_the_total(org, pm):
    big, _ = approved(org, pm)
    row = ask(org, pm.client, funding="additional", to_line_id=big["id"], amount=300, source="client_instruction").json()[0]
    assert row["from_line"] is None
    decide(org, row["run_id"])
    assert budget(org, pm.client)["totals"]["budget"] == 1800


def test_contingency_needs_a_marked_line(service, org, pm):
    big, small = approved(org, pm)
    assert budget(org, pm.client)["totals"]["contingency_left"] == 0
    refused = ask(org, pm.client, funding="contingency", from_line_id=small["id"], to_line_id=big["id"])
    assert refused.status_code == 422
    assert mark(org, pm.client, small["id"]).status_code == 200
    state = budget(org, pm.client)
    assert state["totals"]["contingency_left"] == 500
    assert next(x for x in state["lines"] if x["id"] == small["id"])["is_contingency"] is True
    row = ask(org, pm.client, funding="contingency", from_line_id=small["id"], to_line_id=big["id"], amount=150).json()[0]
    decide(org, row["run_id"])
    state = budget(org, pm.client)
    assert state["totals"]["budget"] == 1500 and state["totals"]["contingency_left"] == 350
    kinds = service.table("budget_adjustments").select("kind").eq("budget_line_id", big["id"]).execute().data
    assert kinds == [{"kind": "contingency"}]


def test_rejected_and_withdrawn_change_nothing(org, pm):
    big, small = approved(org, pm)
    first = ask(org, pm.client, funding="line", from_line_id=big["id"], to_line_id=small["id"]).json()[0]
    decide(org, first["run_id"], "rejected")
    second = ask(org, pm.client, funding="line", from_line_id=big["id"], to_line_id=small["id"]).json()[0]
    assert second["number"] == 2
    withdrawn = api.post(f"/approvals/requests/{second['run_id']}/cancel", headers=headers(pm.client), json={"notes": "No"})
    assert withdrawn.status_code == 200, withdrawn.text
    assert [c["status"] for c in sorted(changes(org, pm.client), key=lambda c: c["number"])] == ["rejected", "withdrawn"]
    assert all(x["adjustments_total"] == 0 for x in budget(org, pm.client)["lines"])


def test_requests_are_checked(service, org, pm):
    big, small = approved(org, pm)
    move = {"funding": "line", "from_line_id": big["id"], "to_line_id": small["id"]}
    assert ask(org, pm.client, **{**move, "from_line_id": small["id"]}).status_code == 422          # same line
    assert ask(org, pm.client, **move, amount=1000.01).status_code == 422                           # more than it holds
    assert ask(org, pm.client, **move, amount=0).status_code == 422
    assert ask(org, pm.client, funding="line", to_line_id=small["id"]).status_code == 422           # no source
    assert ask(org, pm.client, **{**move, "funding": "additional"}).status_code == 422              # source not wanted
    assert ask(org, pm.client, funding="additional", to_line_id=str(uuid.uuid4())).status_code == 404
    assert ask(org, pm.client, **move, title=" ").status_code == 422
    other = _make_tenant(service, "bj")
    other_pm = team_member(service, other, "project_manager")
    foreign = approved(other, other_pm)[0]
    assert ask(org, pm.client, funding="additional", to_line_id=foreign["id"]).status_code == 404


def test_a_line_emptied_meanwhile_stops_the_approval(org, pm):
    big, small = approved(org, pm)
    first = ask(org, pm.client, funding="line", from_line_id=small["id"], to_line_id=big["id"], amount=400).json()[0]
    second = ask(org, pm.client, funding="line", from_line_id=small["id"], to_line_id=big["id"], amount=400).json()[0]
    decide(org, first["run_id"])
    late = api.post(f"/approvals/requests/{second['run_id']}/decision", headers=headers(org.client),
                    json={"action": "approved", "amount": None, "notes": None})
    assert late.status_code == 422
    assert next(c for c in changes(org, pm.client) if c["number"] == 2)["status"] == "in_review"


def test_needs_an_approved_budget(org, pm):
    start(org, pm.client)
    line = add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 10}]).json()["lines"][0]
    assert ask(org, pm.client, funding="additional", to_line_id=line["id"]).status_code == 409
    assert mark(org, pm.client, line["id"]).status_code == 200   # a draft line can be marked


def test_access(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    big, _ = approved(org, pm)
    body = {"funding": "additional", "to_line_id": big["id"]}
    assert ask(org, engineer.client, **body).status_code == 403
    assert ask(org, outsider.client, **body).status_code == 404
    assert mark(org, engineer.client, big["id"]).status_code == 403
    assert mark(org, outsider.client, big["id"]).status_code == 404
    assert api.get(url(org, "/changes"), headers=headers(outsider.client)).status_code == 404
    ask(org, pm.client, **body)
    assert len(changes(org, engineer.client)) == 1
    assert len(engineer.client.table("budget_changes").select("id").execute().data) == 1
    assert outsider.client.table("budget_changes").select("id").execute().data == []


def test_the_requester_cannot_approve_their_own(org, pm):
    big, _ = approved(org, pm)
    row = ask(org, org.client, funding="additional", to_line_id=big["id"]).json()[0]
    own = api.post(f"/approvals/requests/{row['run_id']}/decision", headers=headers(org.client),
                   json={"action": "approved", "amount": None, "notes": None})
    assert own.status_code in (403, 409), own.text
    assert budget(org, pm.client)["totals"]["budget"] == 1500
