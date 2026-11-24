"""Task 7.12: Phase 7's acceptance list, where the feature tests leave gaps.

Covered elsewhere: figures and formulas (test_budgets, test_budget_changes), tax per
project (test_tax_codes), the schedule baseline (test_schedule), project-role steps
(test_approval_engine, test_projects_*) and steps with several approvers
(test_approval_step_counts). Not testable yet: committed and paid figures (Task 8.11 and
Phase 9), budget control modes (Phase 8), a budget from an estimate (Phase 6)."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import save
from test_budget_changes import approved, ask, budget, changes, mark
from test_budgets import code_ids, url
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def approve(client, run_id, expected=200):
    response = api.post(f"/approvals/requests/{run_id}/decision", headers=headers(client),
                        json={"action": "approved", "amount": None, "notes": None})
    assert response.status_code == expected, response.text


@pytest.fixture()
def org(service):
    return _make_tenant(service, "p7")


@pytest.fixture()
def pm(service, org):
    return team_member(service, org, "project_manager")


# ---- Change requests follow the company's thresholds and review chain ----------------

def test_change_requests_follow_amount_thresholds(service, org, pm):
    big, small = approved(org, pm)
    finance = add_member(service, org.org_id, "finance_manager")
    assert save(org.client, "budget_change", [
        {"name": "Finance", "approver_role": "finance_manager", "applies_above": 50},
        {"name": "Admin", "approver_role": "admin", "applies_above": 200}]).status_code == 200
    move = {"funding": "line", "from_line_id": big["id"], "to_line_id": small["id"]}

    # Below every threshold: approved as submitted, and applied.
    tiny = ask(org, pm.client, **move, amount=50).json()[0]
    assert tiny["status"] == "approved" and tiny["run_id"]
    lines = {x["id"]: x for x in budget(org, pm.client)["lines"]}
    assert lines[small["id"]]["revised_amount"] == 550 and lines[small["id"]]["forecast_at_completion"] == 550

    # One step, then two.
    middle = ask(org, pm.client, **move, amount=150).json()[0]
    approve(org.client, middle["run_id"], expected=403)             # the Admin is not on this one
    approve(finance.client, middle["run_id"])
    large = ask(org, pm.client, **move, amount=300).json()[0]
    approve(finance.client, large["run_id"])
    assert changes(org, pm.client)[0]["status"] == "in_review"
    approve(org.client, large["run_id"])
    lines = {x["id"]: x for x in budget(org, pm.client)["lines"]}
    assert lines[small["id"]]["revised_amount"] == 1000 and lines[big["id"]]["revised_amount"] == 500
    assert budget(org, pm.client)["totals"]["budget"] == 1500


def test_a_project_override_with_project_roles_side_by_side(service, org, pm):
    _, small = approved(org, pm)
    engineers = [team_member(service, org, "site_engineer") for _ in range(2)]
    role_id = (service.table("project_roles").select("id").eq("organization_id", org.org_id)
               .eq("key", "site_engineer").execute().data[0]["id"])
    saved = save(org.client, "budget_change", [{"name": "Site", "approver_project_role_id": role_id,
                                                "approvals_needed": 2}], project_id=org.project_id)
    assert saved.status_code == 200, saved.text
    change = ask(org, pm.client, funding="additional", to_line_id=small["id"], amount=100).json()[0]
    approve(org.client, change["run_id"], expected=403)             # the company's Admin step is overridden
    approve(engineers[0].client, change["run_id"])
    assert changes(org, pm.client)[0]["status"] == "in_review"
    approve(engineers[1].client, change["run_id"])
    assert budget(org, pm.client)["totals"]["budget"] == 1600

    # Removing the override returns the project to the company's chain.
    assert api.delete("/approvals/rules/budget_change", headers=headers(org.client),
                      params={"project_id": org.project_id}).status_code == 204
    after = ask(org, pm.client, funding="additional", to_line_id=small["id"], amount=10).json()[0]
    approve(engineers[0].client, after["run_id"], expected=403)
    approve(org.client, after["run_id"])
    assert budget(org, pm.client)["totals"]["budget"] == 1610


# ---- Nothing in Phase 7 crosses companies --------------------------------------------

TABLES = ["budgets", "budget_lines", "budget_adjustments", "budget_changes", "budget_snapshots", "tasks",
          "schedule_baselines", "tax_codes", "cost_codes", "cost_types", "project_wbs_items", "project_phases",
          "project_members", "project_member_roles", "project_roles", "organization_email_settings",
          "email_template_overrides", "notification_preferences"]


@pytest.fixture()
def filled(service, org, pm):
    """A company with a row in every Phase 7 table."""
    big, small = approved(org, pm)
    mark(org, pm.client, small["id"])
    h, admin = headers(pm.client), headers(org.client)
    change = ask(org, pm.client, funding="additional", to_line_id=big["id"], amount=100).json()[0]
    approve(org.client, change["run_id"])
    snapshot = api.post(url(org, "/snapshots"), headers=h, json={"name": "One"}).json()[0]
    wbs = api.post(f"/projects/{org.project_id}/wbs", headers=h, json={"name": "Tower"}).json()
    service.table("project_phases").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                            "name": "Build", "position": 1}).execute()
    service.table("tasks").update({"deleted_at": "2026-01-01T00:00:00Z"}).eq("project_id", org.project_id).execute()
    task = api.post(f"/projects/{org.project_id}/tasks", headers=h, json={
        "name": "Grading", "start_date": "2027-01-04", "end_date": "2027-01-08"}).json()["tasks"][0]
    api.post(f"/projects/{org.project_id}/schedule/submit", headers=h)
    api.put("/email-settings/sender", headers=admin, json={"sender_name": "Acme"})
    api.put("/email-settings/templates/invitation", headers=admin,
            json={"subject_template": "Hi", "text_template": "Hello"})
    api.put("/email-settings/notifications/approval_waiting", headers=admin, json={"email_enabled": False})
    return {"line": big["id"], "snapshot": snapshot["id"], "wbs": wbs["id"], "task": task["id"]}


def test_no_phase_7_row_is_readable_or_writable_across_companies(service, org, filled):
    other = _make_tenant(service, "p8")
    for table in TABLES:
        mine = service.table(table).select("organization_id").eq("organization_id", org.org_id).execute().data
        assert mine, f"{table} has no row to test with"
        seen = other.client.table(table).select("organization_id").eq("organization_id", org.org_id).execute().data
        assert seen == [], f"{table} leaks to another company"
        try:
            changed = other.client.table(table).delete().eq("organization_id", org.org_id).execute().data
        except Exception:
            changed = []
        assert not changed, f"{table} can be deleted from another company"
        left = service.table(table).select("organization_id").eq("organization_id", org.org_id).execute().data
        assert len(left) == len(mine), table


def test_no_phase_7_route_reaches_another_companys_project(service, org, filled):
    other = _make_tenant(service, "p9")
    h = headers(other.client)
    base = f"/projects/{org.project_id}"
    line, code = f"{base}/budget/lines/{filled['line']}", code_ids(other)[0]
    calls = [
        ("get", f"{base}/budget", None), ("post", f"{base}/budget", None),
        ("post", f"{base}/budget/lines", {"lines": [{"cost_code_id": code, "original_amount": 0}]}),
        ("patch", line, {"original_amount": 1}), ("delete", line, None),
        ("put", f"{line}/forecast", {"amount": 1}), ("put", f"{line}/contingency", {"is_contingency": True}),
        ("get", f"{line}/history", None), ("post", f"{base}/budget/submit", None),
        ("get", f"{base}/budget/changes", None),
        ("post", f"{base}/budget/changes", {"title": "T", "reason": "R", "source": "variation", "amount": 1,
                                            "funding": "additional", "to_line_id": filled["line"]}),
        ("get", f"{base}/budget/snapshots", None), ("post", f"{base}/budget/snapshots", {"name": "X"}),
        ("get", f"{base}/budget/snapshots/{filled['snapshot']}", None),
        ("get", f"{base}/tasks", None), ("post", f"{base}/tasks", {"name": "X"}),
        ("patch", f"{base}/tasks/{filled['task']}", {"name": "X"}), ("delete", f"{base}/tasks/{filled['task']}", None),
        ("post", f"{base}/schedule/submit", None), ("get", f"{base}/wbs", None),
        ("patch", f"{base}/wbs/{filled['wbs']}", {"name": "X"}), ("get", f"{base}/tax", None),
    ]
    for method, path, body in calls:
        kwargs = {"json": body} if body is not None else {}
        response = getattr(api, method)(path, headers=h, **kwargs)
        assert response.status_code == 404, (method, path, response.status_code, response.text)
    # The company's own records under another company's project id do not resolve either.
    assert api.get(f"/projects/{other.project_id}/budget/snapshots/{filled['snapshot']}", headers=h).status_code == 404
    assert api.get(f"/projects/{other.project_id}/budget/lines/{filled['line']}/history", headers=h).status_code == 404
    assert api.get(f"/projects/{uuid.uuid4()}/budget", headers=h).status_code == 404
    assert api.get("/budget-health", headers=h).json() == []
