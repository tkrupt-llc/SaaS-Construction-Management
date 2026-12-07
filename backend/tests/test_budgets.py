"""Task 7.5: project budgets, from draft through the approval engine."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture()
def org(service):
    """A fresh company each test: a project has one budget, and these tests build it from scratch."""
    return _make_tenant(service, "bg")


@pytest.fixture()
def pm(service, org):
    return team_member(service, org, "project_manager")


def url(org, rest=""):
    return f"/projects/{org.project_id}/budget{rest}"


def code_ids(org):
    rows = api.get("/cost-codes", headers=headers(org.client)).json()
    return [c["id"] for c in rows if c["level"] == 1]


def start(org, client):
    response = api.post(url(org), headers=headers(client))
    assert response.status_code == 201, response.text
    return response.json()


def add_lines(org, client, lines):
    return api.post(url(org, "/lines"), headers=headers(client), json={"lines": lines})


def draft(org, pm, amount=1000):
    """A started budget with one line."""
    start(org, pm.client)
    added = add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": amount}])
    assert added.status_code == 201, added.text
    return added.json()


def submit(org, client):
    response = api.post(url(org, "/submit"), headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()["run_id"]


def decide(org, run_id, action="approved"):
    response = api.post(f"/approvals/requests/{run_id}/decision", headers=headers(org.client),
                        json={"action": action, "amount": None, "notes": "No" if action == "rejected" else None})
    assert response.status_code == 200, response.text


def test_no_budget_until_started(org, pm):
    empty = api.get(url(org), headers=headers(pm.client))
    assert empty.status_code == 200, empty.text
    assert empty.json() == {"budget": None, "lines": [], "totals": None, "can_edit": True}
    started = start(org, pm.client)
    assert started["budget"]["status"] == "draft" and started["budget"]["in_review"] is False
    assert api.post(url(org), headers=headers(pm.client)).status_code == 409


def test_process_starts_with_admin_step(org):
    rules = api.get("/approvals/rules", headers=headers(org.client)).json()
    found = next(p for p in rules if p["key"] == "budget")
    assert found["has_amount"] is True
    assert [s["approver_role"] for s in found["steps"]] == ["admin"]


def test_same_code_with_different_detail(service, org, pm):
    start(org, pm.client)
    code = code_ids(org)[0]
    phase = service.table("project_phases").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                                     "name": "Design", "position": 1}).execute().data
    wbs = api.post(f"/projects/{org.project_id}/wbs", headers=headers(pm.client), json={"name": "Tower A"}).json()
    types = api.get("/cost-types", headers=headers(pm.client)).json()
    added = add_lines(org, pm.client, [
        {"cost_code_id": code, "original_amount": 100},
        {"cost_code_id": code, "wbs_item_id": wbs["id"], "cost_type_id": types[0]["id"], "original_amount": 200,
         "description": "Tower A labor"},
    ])
    assert added.status_code == 201, added.text
    assert len(added.json()["lines"]) == 2 and added.json()["totals"]["budget"] == 300
    line = next(x for x in added.json()["lines"] if x["wbs_item_id"])
    assert line["wbs_name"] == "Tower A" and line["cost_type_name"] == types[0]["name"]
    assert line["top_code"] == line["cost_code"]

    # The same combination again, in one request or a later one, adds nothing.
    repeat = add_lines(org, pm.client, [{"cost_code_id": code, "original_amount": 5}])
    assert repeat.status_code == 409
    both = add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[1], "original_amount": 5},
                                      {"cost_code_id": code_ids(org)[1], "original_amount": 6}])
    assert both.status_code == 409
    after = api.get(url(org), headers=headers(pm.client)).json()
    assert len(after["lines"]) == 2   # all or nothing

    with_phase = add_lines(org, pm.client, [{"cost_code_id": code, "phase_id": phase[0]["id"], "original_amount": 7}])
    assert with_phase.status_code == 201, with_phase.text
    assert any(x["phase_name"] == "Design" for x in with_phase.json()["lines"])


def test_detail_must_belong_to_this_project(service, org, pm):
    start(org, pm.client)
    code = code_ids(org)[0]
    other = _make_tenant(service, "bh")
    foreign_wbs = api.post(f"/projects/{other.project_id}/wbs", headers=headers(other.client),
                           json={"name": "Elsewhere"}).json()
    foreign_type = api.get("/cost-types", headers=headers(other.client)).json()[0]
    foreign_code = code_ids(other)[0]
    for bad in ({"wbs_item_id": foreign_wbs["id"]}, {"cost_type_id": foreign_type["id"]}):
        assert add_lines(org, pm.client, [{"cost_code_id": code, "original_amount": 1, **bad}]).status_code == 422, bad
    assert add_lines(org, pm.client, [{"cost_code_id": foreign_code, "original_amount": 1}]).status_code == 422
    assert add_lines(org, pm.client, [{"cost_code_id": code, "original_amount": -1}]).status_code == 422

    # Another project in this company is refused too.
    second = service.table("projects").insert({
        "organization_id": org.org_id, "name": f"Second {uuid.uuid4().hex[:6]}", "created_by": org.user_id,
    }).execute().data[0]
    other_wbs = api.post(f"/projects/{second['id']}/wbs", headers=headers(org.client), json={"name": "B"}).json()
    assert add_lines(org, pm.client, [{"cost_code_id": code, "wbs_item_id": other_wbs["id"],
                                       "original_amount": 1}]).status_code == 422

    wbs = api.post(f"/projects/{org.project_id}/wbs", headers=headers(pm.client), json={"name": "Off"}).json()
    api.patch(f"/projects/{org.project_id}/wbs/{wbs['id']}", headers=headers(pm.client), json={"is_active": False})
    assert add_lines(org, pm.client, [{"cost_code_id": code, "wbs_item_id": wbs["id"],
                                       "original_amount": 1}]).status_code == 422


def test_edit_and_remove_lines(org, pm):
    body = draft(org, pm)
    line = body["lines"][0]
    edited = api.patch(url(org, f"/lines/{line['id']}"), headers=headers(pm.client),
                       json={"original_amount": 2500, "description": "Land"})
    assert edited.status_code == 200, edited.text
    assert edited.json()["lines"][0]["original_amount"] == 2500
    assert edited.json()["lines"][0]["description"] == "Land"
    assert edited.json()["lines"][0]["cost_code_id"] == line["cost_code_id"]   # a partial update keeps the rest
    assert api.patch(url(org, f"/lines/{uuid.uuid4()}"), headers=headers(pm.client),
                     json={"original_amount": 1}).status_code == 404
    assert api.delete(url(org, f"/lines/{line['id']}"), headers=headers(pm.client)).status_code == 204
    assert api.get(url(org), headers=headers(pm.client)).json()["lines"] == []


def test_submit_needs_a_total_above_zero(org, pm):
    start(org, pm.client)
    assert api.post(url(org, "/submit"), headers=headers(pm.client)).status_code == 422
    add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 0}])
    assert api.post(url(org, "/submit"), headers=headers(pm.client)).status_code == 422


def test_review_locks_then_approval_freezes(service, org, pm):
    line = draft(org, pm, amount=1000)["lines"][0]
    run = submit(org, pm.client)
    state = api.get(url(org), headers=headers(pm.client)).json()
    assert state["budget"]["in_review"] is True and state["budget"]["status"] == "draft"
    assert state["budget"]["run_id"] == run
    # Locked under review.
    assert api.patch(url(org, f"/lines/{line['id']}"), headers=headers(pm.client),
                     json={"original_amount": 9}).status_code == 409
    assert add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[1], "original_amount": 1}]).status_code == 409
    assert api.delete(url(org, f"/lines/{line['id']}"), headers=headers(pm.client)).status_code == 409
    assert api.post(url(org, "/submit"), headers=headers(pm.client)).status_code == 409

    decide(org, run)
    state = api.get(url(org), headers=headers(pm.client)).json()
    assert state["budget"]["status"] == "approved" and state["budget"]["in_review"] is False
    assert state["budget"]["approved_by"] == org.user_id
    assert api.patch(url(org, f"/lines/{line['id']}"), headers=headers(pm.client),
                     json={"original_amount": 9}).status_code == 409
    assert api.delete(url(org, f"/lines/{line['id']}"), headers=headers(pm.client)).status_code == 409
    # An approved budget takes new lines only at zero (Task 7.8).
    assert add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[1], "original_amount": 1}]).status_code == 422
    assert api.post(url(org, "/submit"), headers=headers(pm.client)).status_code == 409


def test_rejected_or_withdrawn_returns_to_draft(org, pm):
    line = draft(org, pm)["lines"][0]
    decide(org, submit(org, pm.client), "rejected")
    state = api.get(url(org), headers=headers(pm.client)).json()
    assert state["budget"]["status"] == "draft" and state["budget"]["in_review"] is False
    assert api.patch(url(org, f"/lines/{line['id']}"), headers=headers(pm.client),
                     json={"original_amount": 2000}).status_code == 200
    run = submit(org, pm.client)
    withdrawn = api.post(f"/approvals/requests/{run}/cancel", headers=headers(pm.client), json={"notes": "Not yet"})
    assert withdrawn.status_code == 200, withdrawn.text
    assert api.get(url(org), headers=headers(pm.client)).json()["budget"]["in_review"] is False
    decide(org, submit(org, pm.client))
    assert api.get(url(org), headers=headers(pm.client)).json()["budget"]["status"] == "approved"


def test_draft_hidden_from_team_until_approved(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    draft(org, pm)
    hidden = api.get(url(org), headers=headers(engineer.client))
    assert hidden.status_code == 200 and hidden.json() == {"budget": None, "lines": [], "totals": None, "can_edit": False}
    assert api.get(url(org), headers=headers(outsider.client)).status_code == 404
    # Row access matches: a direct read cannot get round the API.
    assert engineer.client.table("budgets").select("id").execute().data == []
    assert engineer.client.table("budget_lines").select("id").execute().data == []
    assert pm.client.table("budgets").select("id").execute().data != []

    decide(org, submit(org, pm.client))
    shown = api.get(url(org), headers=headers(engineer.client)).json()
    assert shown["budget"]["status"] == "approved" and len(shown["lines"]) == 1 and shown["can_edit"] is False
    assert engineer.client.table("budgets").select("id").execute().data != []
    assert outsider.client.table("budgets").select("id").execute().data == []


def test_writes_need_project_edit(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    code = code_ids(org)[0]
    some = str(uuid.uuid4())
    calls = (("post", url(org), None), ("post", url(org, "/lines"), {"lines": [{"cost_code_id": code, "original_amount": 1}]}),
             ("patch", url(org, f"/lines/{some}"), {"original_amount": 1}), ("delete", url(org, f"/lines/{some}"), None),
             ("post", url(org, "/submit"), None))
    for method, path, body in calls:
        kwargs = {"json": body} if body is not None else {}
        assert getattr(api, method)(path, headers=headers(engineer.client), **kwargs).status_code == 403, path
        assert getattr(api, method)(path, headers=headers(outsider.client), **kwargs).status_code == 404, path


def test_figures_and_totals(service, org, pm):
    codes = code_ids(org)
    start(org, pm.client)
    body = add_lines(org, pm.client, [{"cost_code_id": codes[0], "original_amount": 1000.5},
                                      {"cost_code_id": codes[1], "original_amount": 500}]).json()
    assert body["totals"] == {"budget": 1500.5, "committed": 0, "approved": 0, "paid": 0, "forecast": 1500.5, "remaining": 1500.5,
                              "variance": 0, "contingency_left": 0}
    first = next(x for x in body["lines"] if x["cost_code_id"] == codes[0])
    for key, value in (("original_amount", 1000.5), ("revised_amount", 1000.5), ("committed_cost", 0), ("paid_cost", 0),
                       ("approved_cost", 0), ("uncommitted_budget", 1000.5), ("forecast_at_completion", 1000.5),
                       ("forecast_variance", 0)):
        assert first[key] == value, key


def test_used_items_are_protected(service, org, pm):
    start(org, pm.client)
    h = headers(pm.client)
    wbs = api.post(f"/projects/{org.project_id}/wbs", headers=h, json={"name": "Used"}).json()
    kind = api.post("/cost-types", headers=headers(org.client),
                    json={"code": uuid.uuid4().hex[:4], "name": f"Rental {uuid.uuid4().hex[:4]}"}).json()
    phases = service.table("project_phases").insert([
        {"organization_id": org.org_id, "project_id": org.project_id, "name": name, "position": i + 1}
        for i, name in enumerate(("Design", "Build"))]).execute().data
    add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "wbs_item_id": wbs["id"], "cost_type_id": kind["id"],
                                "phase_id": phases[0]["id"], "original_amount": 1}])
    assert api.delete(f"/projects/{org.project_id}/wbs/{wbs['id']}", headers=h).status_code == 409
    assert api.delete(f"/cost-types/{kind['id']}", headers=headers(org.client)).status_code == 409
    with pytest.raises(Exception, match="used by the budget"):
        service.rpc("fn_save_project_phases", {
            "p_organization_id": org.org_id, "p_project_id": org.project_id, "p_actor": org.user_id,
            "p_phases": [{"id": p["id"], "name": p["name"]} for p in phases[1:]]}).execute()


def test_budget_health(service, org, pm):
    outsider = add_member(service, org.org_id, "project_manager")
    assert api.get("/budget-health", headers=headers(pm.client)).json() == []
    draft(org, pm, amount=1000)
    assert api.get("/budget-health", headers=headers(pm.client)).json() == []   # drafts are not shown
    decide(org, submit(org, pm.client))
    health = api.get("/budget-health", headers=headers(pm.client)).json()
    assert len(health) == 1
    assert health[0]["project_id"] == org.project_id and health[0]["budget"] == 1000
    assert health[0]["committed"] == 0 and health[0]["percent_committed"] == 0 and health[0]["over_budget"] is False
    assert api.get("/budget-health", headers=headers(outsider.client)).json() == []


def approved_line(org, pm, amount=1000):
    line = draft(org, pm, amount=amount)["lines"][0]
    decide(org, submit(org, pm.client))
    return line


def set_forecast(org, client, line_id, amount, note=None):
    return api.put(url(org, f"/lines/{line_id}/forecast"), headers=headers(client), json={"amount": amount, "note": note})


def test_forecast_entry_moves_forecast_and_variance(service, org, pm):
    line = approved_line(org, pm, amount=1000)
    automatic = api.get(url(org), headers=headers(pm.client)).json()["lines"][0]
    assert automatic["forecast_uncommitted"] is None and automatic["forecast_at_completion"] == 1000

    entered = set_forecast(org, pm.client, line["id"], 1150, "  Rock found on site ")
    assert entered.status_code == 200, entered.text
    body = entered.json()
    row = body["lines"][0]
    assert row["forecast_uncommitted"] == 1150 and row["forecast_at_completion"] == 1150
    assert row["forecast_variance"] == -150 and row["forecast_note"] == "Rock found on site"
    assert row["forecast_updated_by_name"] and row["forecast_updated_at"]
    assert row["original_amount"] == 1000 and row["revised_amount"] == 1000   # the approved budget stays
    assert body["totals"]["forecast"] == 1150 and body["totals"]["variance"] == -150
    assert api.get("/budget-health", headers=headers(pm.client)).json()[0]["over_budget"] is True

    # Zero is a real entry, not the automatic figure.
    zero = set_forecast(org, pm.client, line["id"], 0).json()["lines"][0]
    assert zero["forecast_uncommitted"] == 0 and zero["forecast_at_completion"] == 0 and zero["forecast_variance"] == 1000
    assert zero["forecast_note"] is None

    cleared = set_forecast(org, pm.client, line["id"], None, "ignored").json()["lines"][0]
    assert cleared["forecast_uncommitted"] is None and cleared["forecast_at_completion"] == 1000
    assert cleared["forecast_note"] is None and cleared["forecast_updated_by_name"] is None
    assert cleared["forecast_updated_at"] is None and cleared["forecast_variance"] == 0
    assert api.get("/budget-health", headers=headers(pm.client)).json()[0]["over_budget"] is False


def test_automatic_forecast_follows_the_revised_budget(service, org, pm):
    line = approved_line(org, pm, amount=1000)
    service.rpc("fn_adjust_budget", {"p_organization_id": org.org_id, "p_line_id": line["id"], "p_kind": "funding",
                                     "p_amount": 200, "p_reason": "More scope", "p_created_by": org.user_id}).execute()
    row = api.get(url(org), headers=headers(pm.client)).json()["lines"][0]
    assert row["revised_amount"] == 1200 and row["forecast_at_completion"] == 1200 and row["forecast_variance"] == 0
    # A manual entry is measured against the revised budget.
    row = set_forecast(org, pm.client, line["id"], 1000).json()["lines"][0]
    assert row["forecast_at_completion"] == 1000 and row["forecast_variance"] == 200


def test_forecast_needs_an_approved_budget(org, pm):
    line = draft(org, pm)["lines"][0]
    assert set_forecast(org, pm.client, line["id"], 5).status_code == 409
    run = submit(org, pm.client)
    assert set_forecast(org, pm.client, line["id"], 5).status_code == 409
    decide(org, run)
    assert set_forecast(org, pm.client, line["id"], 5).status_code == 200


def test_forecast_input_and_line_are_checked(service, org, pm):
    line = approved_line(org, pm)
    assert set_forecast(org, pm.client, line["id"], -1).status_code == 422
    assert set_forecast(org, pm.client, line["id"], 1, "x" * 501).status_code == 422
    assert set_forecast(org, pm.client, str(uuid.uuid4()), 1).status_code == 404
    other = _make_tenant(service, "bi")
    other_pm = team_member(service, other, "project_manager")
    foreign = approved_line(other, other_pm)
    assert set_forecast(org, pm.client, foreign["id"], 1).status_code == 404


def test_forecast_access_and_team_view(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    line = approved_line(org, pm)
    assert set_forecast(org, engineer.client, line["id"], 5).status_code == 403
    assert set_forecast(org, outsider.client, line["id"], 5).status_code == 404
    set_forecast(org, pm.client, line["id"], 1200, "Steel price")
    seen = api.get(url(org), headers=headers(engineer.client)).json()["lines"][0]
    assert seen["forecast_at_completion"] == 1200 and seen["forecast_note"] == "Steel price"


def test_forecast_changes_are_kept_in_audit_log(service, org, pm):
    line = approved_line(org, pm)
    set_forecast(org, pm.client, line["id"], 1200, "First")
    set_forecast(org, pm.client, line["id"], None)
    rows = service.table("audit_log").select("*").eq("organization_id", org.org_id).eq("entity_id", line["id"]) \
        .eq("action", "budget_line.forecast_changed").order("created_at").execute().data
    assert [r["details"]["to"] for r in rows] == [1200, None]
    assert rows[0]["details"]["from"] is None and rows[0]["details"]["note"] == "First"
    assert rows[1]["details"]["from"] == 1200
    assert rows[0]["actor_user_id"] == pm.user_id
