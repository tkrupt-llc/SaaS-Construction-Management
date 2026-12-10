"""Task 10.1: the project dashboard, the portfolio, cash flow and budget alerts."""
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_contract_milestones import add, done, signed
from test_contract_vendor_link import contract_mail, link_token
from test_contracts import detail
from test_invoices import vendor_invoice
from test_payments import pay
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)


def dashboard(org, client):
    got = api.get(f"/projects/{org.project_id}/dashboard", headers=headers(client))
    assert got.status_code == 200, got.text
    return got.json()


def portfolio_row(org, client):
    got = api.get("/portfolio", headers=headers(client))
    assert got.status_code == 200, got.text
    return next(r for r in got.json()["projects"] if r["project_id"] == org.project_id)


def alerts(service, org):
    return (service.table("email_log").select("recipient_email,payload").eq("organization_id", org.org_id)
            .eq("template", "budget_alert").execute().data)


def set_alert(org, client, percent):
    return api.put("/organizations/budget-alert", headers=headers(client), json={"percent": percent})


def test_the_dashboard_adds_up(service, org, pm, lines, sent):
    big, small = lines                                                   # budget 1,000 + 500
    d = dashboard(org, pm.client)
    assert (d["has_budget"], d["budget"], d["committed"], d["forecast"], d["variance"]) == (True, 1500, 0, 1500, 0)
    assert d["over_alert"] is False and len(d["cash_flow"]) == 12

    # A signed contract: 900 on the big line, 600 on the small one (100 over that line).
    c, v = signed(service, org, pm, lines, sent)
    cid = c["id"]
    d = dashboard(org, pm.client)
    assert (d["committed"], d["percent_committed"], d["uncommitted"]) == (1500, 100, 0)
    assert (d["forecast"], d["variance"], d["variance_percent"]) == (1600, -100, 6.7)
    assert d["over_alert"] is True                                       # default alert level 5%

    # A milestone with a due date is expected spend until it is done.
    m = add(org, pm.client, cid, big["id"], name="Rough-in", amount=450, due_date="2099-01-15").json()["milestones"][0]
    expected = lambda d: sum(x["expected"] or 0 for x in d["cash_flow"])  # noqa: E731
    assert expected(dashboard(org, pm.client)) == 0                      # due beyond the six months shown
    edit = api.put(f"/projects/{org.project_id}/contracts/{cid}/milestones/{m['id']}", headers=headers(pm.client),
                   json={"line_id": big["id"], "name": "Rough-in", "amount": 450, "due_date": None})
    assert edit.status_code == 200, edit.text
    assert expected(dashboard(org, pm.client)) == 0                      # no date: not placed
    done(org, pm.client, cid, m["id"])

    # An invoice in review, then approved and partly paid.
    token = link_token(contract_mail(org, v))
    assert vendor_invoice(token, {big["id"]: 450, small["id"]: 150}).status_code == 201
    d = dashboard(org, pm.client)
    assert (d["in_review"], d["in_review_count"], d["approved_cost"]) == (600, 1, 0)
    inv = detail(org, pm.client, cid)["invoices"][0]
    decide(org.client, inv["run_id"], "approved")
    assert pay(org.client, inv["id"], 300).status_code == 201
    d = dashboard(org, pm.client)
    assert (d["in_review"], d["approved_cost"], d["payables"], d["retention_held"]) == (0, 600, 240, 60)
    assert d["cost_to_complete"] == 1000                                 # forecast 1,600 less 600 approved
    assert expected(d) == 240                                            # the rest of the invoice, by its due date
    assert sum((x["paid"] or 0) + (x["paid_so_far"] or 0) for x in d["cash_flow"]) == 300

    # The portfolio row matches, and the project is flagged.
    row = portfolio_row(org, pm.client)
    assert (row["budget"], row["forecast"], row["paid"], row["over_alert"]) == (1500, 1600, d["paid"], True)


def test_budget_alerts_go_out_once_per_crossing(service, org, pm, lines, sent):
    signed(service, org, pm, lines, sent)                                # 6.7% over
    service.rpc("fn_queue_budget_alerts", {}).execute()
    sent_to = {a["recipient_email"] for a in alerts(service, org)}
    emails = {u["id"]: u["email"] for u in service.table("users").select("id,email")
              .in_("id", [org.user_id, pm.user_id]).execute().data}
    assert sent_to == {emails[org.user_id], emails[pm.user_id]}          # the admin and the project team
    assert "6.7% over budget" in alerts(service, org)[0]["payload"]["title"]

    service.rpc("fn_queue_budget_alerts", {}).execute()
    assert len(alerts(service, org)) == 2                                # not again while still over

    assert set_alert(org, pm.client, 50).status_code == 403              # organization.manage only
    assert set_alert(org, org.client, 101).status_code == 422
    assert set_alert(org, org.client, 10).json() == {"percent": 10}
    assert dashboard(org, pm.client)["over_alert"] is False
    service.rpc("fn_queue_budget_alerts", {}).execute()                  # back under: cleared
    assert set_alert(org, org.client, 5).status_code == 200
    service.rpc("fn_queue_budget_alerts", {}).execute()
    assert len(alerts(service, org)) == 4                                # crossed again: alerted again


def test_other_organizations_see_nothing(service, org, pm, lines):
    other = _make_tenant(service, "dx")
    assert api.get(f"/projects/{org.project_id}/dashboard", headers=headers(other.client)).status_code == 404
    got = api.get("/portfolio", headers=headers(other.client)).json()
    assert all(r["project_id"] != org.project_id for r in got["projects"])


def open_items(org, client):
    got = api.get("/my-open-items", headers=headers(client))
    assert got.status_code == 200, got.text
    return got.json()


def test_my_open_items(service, org, pm, lines, sent):
    from datetime import date, datetime, timedelta, timezone
    pid, vendors, _ = sent
    kinds = lambda d: sorted(i["kind"] for i in d["items"])  # noqa: E731
    assert open_items(org, pm.client)["projects"][org.project_id]   # names for every visible project
    assert kinds(open_items(org, pm.client)) == []                  # the deadline is 10 days out

    # A bid closing in two days, a vendor document expiring, and the PM's own late task.
    soon = (datetime.now(timezone.utc) + timedelta(days=2)).isoformat()
    service.table("bid_packages").update({"deadline": soon}).eq("id", pid).execute()
    service.table("vendor_documents").insert({
        "organization_id": org.org_id, "vendor_id": vendors[0]["id"], "document_type": "insurance_certificate",
        "file_name": "coi.pdf", "file_path": f"{org.org_id}/x/coi.pdf", "file_size": 10,
        "expiration_date": (date.today() + timedelta(days=5)).isoformat(), "status": "valid",
        "uploaded_by": org.user_id}).execute()
    service.table("tasks").insert({
        "organization_id": org.org_id, "project_id": org.project_id, "name": "Pour slab", "status": "in_progress",
        "responsible_user_id": pm.user_id, "created_by": pm.user_id, "start_date": "2026-01-01",
        "end_date": "2026-01-10"}).execute()

    mine = open_items(org, pm.client)
    assert kinds(mine) == ["bid", "task"]                           # vendor documents: vendors.manage only
    bid = next(i for i in mine["items"] if i["kind"] == "bid")
    assert bid["project_id"] == org.project_id and bid["sub"] == "0 of 2 bids in"
    assert kinds(open_items(org, org.client)) == ["bid", "document"]  # the admin is on the team; the task is not theirs
