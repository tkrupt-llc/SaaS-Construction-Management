"""Phase 6: opportunities, feasibility scenarios, go / no-go and conversion
(docs/superpowers/specs/2026-12-08-opportunities-feasibility-design.md)."""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)

BASE_COSTS = {"land_cost": 1_000_000, "legal_due_diligence_cost": 50_000, "entitlement_cost": 100_000,
              "horizontal_cost": 500_000, "vertical_cost": 3_000_000, "professional_fees": 300_000,
              "financing_cost": 200_000, "marketing_sales_cost": 150_000, "contingency": 300_000}


@pytest.fixture()
def org(service):
    return _make_tenant(service, "op")


@pytest.fixture()
def dev(service, org):
    return add_member(service, org.org_id, "development_manager")


def create(client, **extra):
    body = {"name": "Riverside lots", "opportunity_type": "vertical_residential", "location": "12 River Rd",
            "estimated_units": 20, "expected_duration_months": 18, **extra}
    return api.post("/opportunities", headers=headers(client), json=body)


def opp_url(d, rest=""):
    return f"/opportunities/{d['opportunity']['id']}{rest}"


def base(d):
    return next(s for s in d["scenarios"] if s["kind"] == "base")


def priced(client):
    d = create(client).json()
    got = api.patch(opp_url(d, f"/scenarios/{base(d)['id']}"), headers=headers(client),
                    json={**BASE_COSTS, "price_per_unit": 350_000})
    assert got.status_code == 200, got.text
    return got.json()


def test_create_starts_with_a_base_case(org, dev):
    got = create(dev.client)
    assert got.status_code == 201, got.text
    d = got.json()
    assert d["opportunity"]["status"] == "new"
    assert d["opportunity"]["type_label"] == "Vertical residential development"
    assert [(s["kind"], s["units"], s["duration_months"]) for s in d["scenarios"]] == [("base", 20, 18)]
    assert d["checks"][0]["key"] == "no_costs"
    assert d["editable"] and not d["can_convert"]

    assert create(dev.client, opportunity_type="castle").status_code == 422


def test_who_can_see_and_change(service, org, dev):
    d = create(dev.client).json()
    engineer = add_member(service, org.org_id, "site_engineer")
    executive = add_member(service, org.org_id, "executive")

    assert create(engineer.client).status_code == 403
    assert api.get(opp_url(d), headers=headers(engineer.client)).status_code == 404
    assert d["opportunity"]["id"] not in {o["id"] for o in api.get("/opportunities", headers=headers(engineer.client)).json()}

    seen = api.get(opp_url(d), headers=headers(executive.client))
    assert seen.status_code == 200 and not seen.json()["can_edit"]
    assert api.patch(opp_url(d), headers=headers(executive.client), json={"name": "x"}).status_code == 403

    # The owner may work on it without the permission.
    assert api.patch(opp_url(d), headers=headers(dev.client), json={"owner_id": engineer.user_id}).status_code == 200
    assert api.get(opp_url(d), headers=headers(engineer.client)).json()["can_edit"]
    assert api.patch(opp_url(d), headers=headers(engineer.client), json={"status": "under_evaluation"}).status_code == 200


def test_metrics_scenarios_and_checks(org, dev):
    d = priced(dev.client)
    m = base(d)["metrics"]
    assert float(m["total_development_cost"]) == 5_600_000
    assert float(m["gross_development_value"]) == 7_000_000
    assert m["irr_pct"] is not None and len(d["cash_flow"]) > 18
    assert d["checks"] == []                                 # margin 20%, contingency 5.7%

    worst = api.post(opp_url(d, "/scenarios"), headers=headers(dev.client), json={"kind": "worst"}).json()
    w = next(s for s in worst["scenarios"] if s["kind"] == "worst")
    assert w["name"] == "Worst case" and float(w["vertical_cost"]) == 3_300_000 and float(w["price_per_unit"]) == 315_000
    assert w["duration_months"] == 24
    occ = api.post(opp_url(d, "/scenarios"), headers=headers(dev.client), json={"kind": "lower_selling_price", "name": "Soft market"}).json()
    soft = next(s for s in occ["scenarios"] if s["name"] == "Soft market")
    assert float(soft["price_per_unit"]) == 315_000

    # A losing scenario and thin contingency show up as checks.
    api.patch(opp_url(d, f"/scenarios/{soft['id']}"), headers=headers(dev.client), json={"price_per_unit": 200_000})
    after = api.patch(opp_url(d, f"/scenarios/{base(d)['id']}"), headers=headers(dev.client),
                      json={"contingency": 50_000}).json()
    keys = {c["key"] for c in after["checks"]}
    assert {"scenario_loss", "low_contingency"} <= keys

    gone = api.delete(opp_url(d, f"/scenarios/{soft['id']}"), headers=headers(dev.client))
    assert gone.status_code == 200 and "Soft market" not in {s["name"] for s in gone.json()["scenarios"]}
    assert api.delete(opp_url(d, f"/scenarios/{base(d)['id']}"), headers=headers(dev.client)).status_code == 409


def test_go_no_go_approval_then_convert(org, dev):
    blank = create(dev.client).json()
    assert api.post(opp_url(blank, "/go-no-go"), headers=headers(dev.client)).status_code == 422

    d = priced(dev.client)
    sent = api.post(opp_url(d, "/go-no-go"), headers=headers(dev.client))
    assert sent.status_code == 200, sent.text
    s = sent.json()
    assert s["opportunity"]["status"] == "feasibility_in_progress" and s["opportunity"]["in_review"]
    assert not s["editable"]
    assert api.patch(opp_url(d), headers=headers(dev.client), json={"name": "x"}).status_code == 409

    run_id = s["run"]["id"]
    subject = api.get(f"/approvals/requests/{run_id}", headers=headers(org.client)).json()
    assert subject["subject"]["opportunity"]["name"] == "Riverside lots"

    assert decide(org.client, run_id, "approved").status_code == 200
    ok = api.get(opp_url(d), headers=headers(dev.client)).json()
    assert ok["opportunity"]["status"] == "approved" and ok["opportunity"]["decided_at"]
    assert not ok["editable"]
    assert ok["can_convert"]

    done = api.post(opp_url(d, "/convert"), headers=headers(dev.client))
    assert done.status_code == 200, done.text
    c = done.json()
    assert c["opportunity"]["status"] == "converted" and c["opportunity"]["project_id"] == c["project_id"]
    assert api.post(opp_url(d, "/convert"), headers=headers(dev.client)).status_code == 409
    budget = api.get(f"/projects/{c['project_id']}/budget", headers=headers(dev.client))
    assert budget.status_code == 200, budget.text
    lines = {l["top_code"]: l
             for l in budget.json()["lines"]}
    assert float(lines["02"]["original_amount"]) == 150_000
    assert lines["09"]["is_contingency"]


def test_withdraw_and_no_go(org, dev):
    d = priced(dev.client)
    run = api.post(opp_url(d, "/go-no-go"), headers=headers(dev.client)).json()["run"]["id"]
    # Withdrawing the request reopens the evaluation.
    assert api.post(f"/approvals/requests/{run}/cancel", headers=headers(dev.client), json={}).status_code == 200
    back = api.get(opp_url(d), headers=headers(dev.client)).json()
    assert back["opportunity"]["status"] == "under_evaluation" and back["editable"]

    run = api.post(opp_url(d, "/go-no-go"), headers=headers(dev.client)).json()["run"]["id"]
    assert decide(org.client, run, "rejected", notes="Too thin").status_code == 200
    no = api.get(opp_url(d), headers=headers(dev.client)).json()
    assert no["opportunity"]["status"] == "rejected" and not no["editable"] and not no["can_convert"]


def approve(org, client, d):
    run = api.post(opp_url(d, "/go-no-go"), headers=headers(client)).json()["run"]["id"]
    assert decide(org.client, run, "approved").status_code == 200


def test_financing_and_cost_per_unit_checks(org, dev):
    d = priced(dev.client)
    heavy = api.patch(opp_url(d, f"/scenarios/{base(d)['id']}"), headers=headers(dev.client),
                      json={"financing_cost": 900_000}).json()
    assert "high_financing" in {c["key"] for c in heavy["checks"]}

    # Cost per unit is compared with approved opportunities of the same type.
    approve(org, dev.client, priced(dev.client))                         # 280,000 per unit
    pricey = priced(dev.client)
    got = api.patch(opp_url(pricey, f"/scenarios/{base(pricey)['id']}"), headers=headers(dev.client),
                    json={"vertical_cost": 6_000_000, "price_per_unit": 600_000}).json()
    unusual = next(c for c in got["checks"] if c["key"] == "unusual_cost_per_unit")
    assert "above the average of 1 past vertical residential development opportunity" in unusual["message"]


def test_convert_needs_edit_rights_and_uses_the_matching_type(service, org, dev):
    d = priced(dev.client)
    approve(org, dev.client, d)
    executive = add_member(service, org.org_id, "executive")
    seen = api.get(opp_url(d), headers=headers(executive.client)).json()
    assert not seen["can_convert"]
    assert api.post(opp_url(d, "/convert"), headers=headers(executive.client)).status_code == 403

    project_id = api.post(opp_url(d, "/convert"), headers=headers(dev.client)).json()["project_id"]
    project = service.table("projects").select("name, project_type_id, status").eq("id", project_id).execute().data[0]
    assert project["name"] == "Riverside lots" and project["status"] == "planning"
    type_name = service.table("project_types").select("name").eq("id", project["project_type_id"]).execute().data[0]["name"]
    expected = service.table("project_types").select("name").eq("organization_id", org.org_id) \
        .eq("name", "Vertical residential development").execute().data
    if expected:
        assert type_name == "Vertical residential development"
    team = service.table("project_members").select("user_id").eq("project_id", project_id).execute().data
    assert dev.user_id in {m["user_id"] for m in team}
