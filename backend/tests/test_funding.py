"""The funding plan: sources, payments in, other money and the monthly cash forecast
(docs/superpowers/specs/2026-12-10-funding-plan-design.md)."""
from datetime import date

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_contract_milestones import add as add_milestone, signed
from test_payments import approved_invoice, pay
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(autouse=True)
def no_sample_source(service, org):  # noqa: F811
    """Test tenants come with a sample loan."""
    service.table("funding_sources").update({"deleted_at": "2026-01-01"}).eq("project_id", org.project_id).execute()


def month(this, n=0):
    """The month n months after `this` ("2026-12")."""
    y, m = map(int, this.split("-"))
    i = y * 12 + m - 1 + n
    return f"{i // 12}-{i % 12 + 1:02}"


def url(org, rest=""):
    return f"/projects/{org.project_id}/funding{rest}"


def get(org, client=None):
    got = api.get(url(org), headers=headers(client or org.client))
    assert got.status_code == 200, got.text
    return got.json()


def send(org, method, rest, body=None, client=None, status=None):
    got = api.request(method, url(org, rest), headers=headers(client or org.client), json=body)
    assert got.status_code == (status or (201 if method == "POST" else 200)), got.text
    return got.json()


def source(org, client=None, **body):
    d = send(org, "POST", "/sources", {"source_type": "bank_loan", "name": "Bank", "amount": 1000, **body}, client)
    return d["sources"][-1]


def draw(s, m, amount, **body):
    return {"source_id": s["id"], "month": f"{m}-01", "amount": amount, **body}


def entry(category, m, amount, **body):
    return {"category": category, "month": f"{m}-01", "amount": amount, **body}


def at(d, m):
    return next(x for x in d["months"] if x["month"] == m)


def ends(service, org, m):
    service.table("projects").update({"estimated_end_date": f"{m}-15"}).eq("id", org.project_id).execute()


def test_costs_spread_to_the_end_date_and_cash_carries_forward(service, org, pm, lines):
    d = get(org)                                                         # approved budget 1,500, no end date
    this = d["this_month"]
    assert (d["cost"], d["undated_cost"], d["funding_total"], d["budget_approved"]) == (1500, 1500, 0, True)
    assert len(d["months"]) == 6 and all(m["closing"] == 0 for m in d["months"])

    ends(service, org, month(this, 2))                                   # 500 a month for three months
    d = get(org)
    assert d["undated_cost"] == 0
    assert [m["cost"] for m in d["months"]] == [500, 500, 500, 0, 0, 0]
    assert [m["closing"] for m in d["months"]] == [-500, -1000, -1500, -1500, -1500, -1500]

    s = source(org)
    send(org, "POST", "/draws", draw(s, this, 600, received=True))
    send(org, "POST", "/draws", draw(s, month(this, 1), 400))
    send(org, "POST", "/entries", entry("sales_income", month(this, 2), 700))
    d = send(org, "POST", "/entries", entry("debt_repayment", month(this, 3), 50))
    assert d["funding_total"] == 1000
    assert [m["closing"] for m in d["months"]] == [100, 0, 200, 150, 150, 150]
    for a, b in zip(d["months"], d["months"][1:]):
        assert b["opening"] == a["closing"]
        assert b["closing"] == b["opening"] + b["funding"] + b["income"] - b["cost"] - b["repayment"]

    # A cost paid outside contracts uses up part of the budget; it is not added on top.
    d = send(org, "POST", "/entries", entry("expenditure", this, 300, done=True, description="Land deposit"))
    assert sum(m["cost"] for m in d["months"]) == 1500
    assert at(d, this)["cost"] == 700                                    # 300 + a third of the other 1,200


def test_costs_that_do_not_divide_evenly_still_add_up(service, org, pm, lines):
    this = get(org)["this_month"]
    ends(service, org, month(this, 6))                                   # 1,500 over 7 months
    costs = [m["cost"] for m in get(org)["months"]]
    assert len(costs) == 7 and round(sum(costs), 2) == 1500
    ends(service, org, month(this, -3))                                  # already past: all of it now
    assert at(get(org), this)["cost"] == 1500


def test_contract_costs_come_from_invoices_milestones_and_payments(service, org, pm, lines, sent):
    big, _ = lines
    c, _, _, inv = approved_invoice(service, org, pm, lines, sent)       # 450 payable
    d = get(org)
    this = d["this_month"]
    assert sum(m["cost"] for m in d["months"]) == 450

    due = f"{month(this, 4)}-10"
    assert add_milestone(org, pm.client, c["id"], big["id"], amount=200, due_date=due).status_code == 201
    d = get(org)
    assert at(d, month(this, 4))["cost"] >= 200
    assert sum(m["cost"] for m in d["months"]) == 650

    assert pay(org.client, inv["id"], 100).status_code in (200, 201)
    d = get(org)
    assert sum(m["cost"] for m in d["months"]) == 650                    # 100 paid + 350 owed + 200 to come
    assert at(d, this)["cost"] >= 100


def test_late_money_waits_in_this_month(service, org):
    this = get(org)["this_month"]
    past = month(this, -2)
    s = source(org)
    send(org, "POST", "/draws", draw(s, past, 400))
    d = send(org, "POST", "/entries", entry("sales_income", past, 250))
    assert d["sources"][0]["draws"][0]["late"] and d["entries"][0]["late"]
    assert d["months"][0]["month"] == this                               # nothing has really happened before now
    assert (at(d, this)["funding"], at(d, this)["income"]) == (400, 250)

    e = d["entries"][0]
    d = send(org, "PUT", f"/entries/{e['id']}", entry("sales_income", past, 240, done=True))
    assert not d["entries"][0]["late"] and d["entries"][0]["done"]
    assert at(d, past)["income"] == 240 and at(d, past)["past"] and at(d, this)["income"] == 0


def test_rules(service, org):
    this = get(org)["this_month"]
    s = source(org)
    send(org, "POST", "/draws", draw(s, this, 700))
    send(org, "POST", "/draws", draw(s, this, 400), status=422)          # more than the source
    got = send(org, "PUT", f"/sources/{s['id']}", {"source_type": "bank_loan", "name": "Bank", "amount": 600}, status=422)
    assert "700" in str(got)
    send(org, "POST", "/draws", draw(s, month(this, 2), 10, received=True), status=422)
    send(org, "POST", "/entries", entry("sales_income", month(this, 2), 10, done=True), status=422)
    send(org, "POST", "/entries", entry("sales_income", this, 0), status=422)
    send(org, "POST", "/entries", entry("lottery", this, 5), status=422)
    send(org, "POST", "/sources", {"source_type": "bank_loan", "name": "  ", "amount": 5}, status=422)

    # A month is a month: the day is dropped.
    d = send(org, "POST", "/entries", {**entry("other_income", this, 5), "month": f"{this}-28"})
    assert d["entries"][0]["month"] == this

    # A source that has paid in stays; otherwise removing it takes its planned payments along.
    dr = d["sources"][0]["draws"][0]
    send(org, "PUT", f"/draws/{dr['id']}", draw(s, this, 700, received=True))
    send(org, "DELETE", f"/sources/{s['id']}", status=409)
    send(org, "PUT", f"/draws/{dr['id']}", draw(s, this, 700))
    d = send(org, "DELETE", f"/sources/{s['id']}")
    assert d["sources"] == [] and d["funding_total"] == 0 and at(d, this)["funding"] == 0
    send(org, "DELETE", f"/draws/{dr['id']}", status=404)

    d = send(org, "DELETE", f"/entries/{d['entries'][0]['id']}")
    assert d["entries"] == []


def test_a_draw_can_name_a_phase_of_its_own_project(service, org):
    this = get(org)["this_month"]
    s = source(org)
    phase = service.table("project_phases").insert(
        {"organization_id": org.org_id, "project_id": org.project_id, "name": "Entitlements", "position": 90}).execute().data[0]
    d = send(org, "POST", "/draws", draw(s, this, 5, phase_id=phase["id"]))
    assert d["sources"][0]["draws"][0]["phase_id"] == phase["id"]
    other = _make_tenant(service, "fo")
    foreign = service.table("project_phases").insert(
        {"organization_id": other.org_id, "project_id": other.project_id, "name": "X", "position": 90}).execute().data[0]
    send(org, "POST", "/draws", draw(s, this, 5, phase_id=foreign["id"]), status=404)


def test_who_sees_and_changes_funding(service, org, pm):
    engineer = team_member(service, org, "site_engineer")                # on the team, but doesn't run the project
    auditor = add_member(service, org.org_id, "auditor")                 # sees every project
    finance = add_member(service, org.org_id, "finance_manager")         # manages payments
    stranger = add_member(service, org.org_id, "site_engineer")
    this = get(org)["this_month"]
    s = source(org, pm.client)

    for client in (engineer.client, stranger.client):
        assert api.get(url(org), headers=headers(client)).status_code == 404
        assert client.table("funding_sources").select("id").eq("id", s["id"]).execute().data == []
    send(org, "POST", "/entries", entry("sales_income", this, 5), engineer.client, status=404)

    assert not get(org, auditor.client)["can_edit"]
    send(org, "POST", "/entries", entry("sales_income", this, 5), auditor.client, status=403)
    send(org, "DELETE", f"/sources/{s['id']}", client=auditor.client, status=403)
    assert get(org, finance.client)["can_edit"]
    send(org, "POST", "/draws", draw(s, this, 5), finance.client)
    assert auditor.client.table("funding_draws").select("id").eq("funding_source_id", s["id"]).execute().data


def test_funding_stays_in_its_organization_and_project(service, org):
    this = get(org)["this_month"]
    s = source(org)
    d = send(org, "POST", "/draws", draw(s, this, 5))
    d = send(org, "POST", "/entries", entry("sales_income", this, 5))
    dr, e = d["sources"][0]["draws"][0], d["entries"][0]
    other = _make_tenant(service, "fx")
    mine = source(other)

    assert api.get(url(org), headers=headers(other.client)).status_code == 404
    src = {"source_type": "bank_loan", "name": "Stolen", "amount": 1}
    for where in (org, other):                                           # their own project doesn't reach it either
        send(where, "PUT", f"/sources/{s['id']}", src, other.client, status=404)
        send(where, "DELETE", f"/sources/{s['id']}", client=other.client, status=404)
        send(where, "POST", "/draws", draw(s, this, 1), other.client, status=404)
        send(where, "PUT", f"/draws/{dr['id']}", draw(mine, this, 1), other.client, status=404)
        send(where, "DELETE", f"/draws/{dr['id']}", client=other.client, status=404)
        send(where, "PUT", f"/entries/{e['id']}", entry("sales_income", this, 1), other.client, status=404)
        send(where, "DELETE", f"/entries/{e['id']}", client=other.client, status=404)
    d = get(org)
    assert (d["sources"][0]["name"], d["sources"][0]["draws"][0]["amount"], d["entries"][0]["amount"]) == ("Bank", 5, 5)


def test_a_closed_project_is_read_only(service, org):
    s = source(org)
    closed = api.post(f"/projects/{org.project_id}/close", headers=headers(org.client),
                      json={"completion_date": date.today().isoformat()})
    assert closed.status_code == 200, closed.text
    assert not get(org)["can_edit"]
    send(org, "DELETE", f"/sources/{s['id']}", status=409)


def test_a_converted_project_offers_its_feasibility_funding(service, org):
    from test_opportunities import opp_url, priced
    dev = add_member(service, org.org_id, "development_manager")
    d = priced(dev.client)
    assert get(org)["feasibility"] is None
    run = api.post(opp_url(d, "/go-no-go"), headers=headers(dev.client)).json()["opportunity"]["run_id"]
    from test_approval_engine import decide
    assert decide(org.client, run, "approved").status_code == 200
    project_id = api.post(opp_url(d, "/convert"), headers=headers(dev.client)).json()["opportunity"]["project_id"]
    got = api.get(f"/projects/{project_id}/funding", headers=headers(org.client)).json()
    assert got["cost"] == 5_600_000 and got["budget_approved"] is False  # the draft budget counts
    assert got["feasibility"]["equity"] > 0 and got["feasibility"]["debt"] > 0
