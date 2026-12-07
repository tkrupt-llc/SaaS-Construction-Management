"""Task 10.3: closing contracts and projects (docs/superpowers/specs/2026-12-07-closeout-design.md)."""
from datetime import date, timedelta

from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_contract_milestones import signed
from test_contract_vendor_link import contract_mail, link_token, see
from test_contracts import curl, detail, void
from test_invoices import vendor_invoice
from test_payments import pay, release
from test_project_cost_codes_api import team_member
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)
WAIVER = ("final-lien-waiver.pdf", b"%PDF-1.4 waiver", "application/pdf")


def waiver(org, client, cid, file=WAIVER):
    return api.post(curl(org, f"/{cid}/lien-waiver"), headers=headers(client), files={"file": file})


def close(org, client, cid):
    return api.post(curl(org, f"/{cid}/close"), headers=headers(client))


def checks(c) -> dict:
    return {x["key"]: x["ok"] for x in c["closeout"]["checks"]}


def paid_in_full(service, org, pm, lines, sent):
    """A signed contract billed in full, approved and paid; retention released and approved, not yet paid."""
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    cid = c["id"]
    token = link_token(contract_mail(org, v))
    assert vendor_invoice(token, {big["id"]: 900, small["id"]: 600}).status_code == 201
    inv = detail(org, pm.client, cid)["invoices"][0]
    decide(org.client, inv["run_id"], "approved")
    assert pay(org.client, inv["id"], inv["payable"], reference="ACH-1").status_code == 201
    rel = next(i for i in release(org, pm.client, cid).json()["invoices"] if i["invoice_type"] == "retention_release")
    decide(org.client, rel["run_id"], "approved")
    return c, token, rel


def test_a_contract_closes_once_paid_settled_and_waived(service, org, pm, lines, sent):
    c, token, rel = paid_in_full(service, org, pm, lines, sent)
    cid = c["id"]
    got = detail(org, pm.client, cid)
    assert checks(got) == {"signed": True, "invoices_decided": True, "invoices_paid": False,
                           "retention_released": True, "change_orders_decided": True, "lien_waiver": False}
    assert close(org, pm.client, cid).status_code == 422

    # Retention isn't paid without the vendor's final lien waiver.
    assert pay(org.client, rel["id"], 150, reference="RET-1").status_code == 409
    engineer = team_member(service, org, "site_engineer")                     # sees the project, can't edit contracts
    assert waiver(org, engineer.client, cid).status_code == 403
    assert waiver(org, pm.client, cid, file=("w.txt", b"hello", "text/plain")).status_code == 422
    added = waiver(org, pm.client, cid)
    assert added.status_code == 200, added.text
    assert added.json()["closeout"]["lien_waiver"]["name"] == "final-lien-waiver.pdf"
    assert api.get(curl(org, f"/{cid}/lien-waiver/link"), headers=headers(engineer.client)).status_code == 200
    assert pay(org.client, rel["id"], 150, reference="RET-1").status_code == 201

    assert close(org, engineer.client, cid).status_code == 403
    done = close(org, pm.client, cid)
    assert done.status_code == 200, done.text
    closed = done.json()
    assert closed["status"] == "completed"
    assert all(checks(closed).values())
    assert closed["closeout"]["final_amount"] == 1500 and closed["closeout"]["closed_at"]
    assert close(org, pm.client, cid).status_code == 409
    assert waiver(org, pm.client, cid).status_code == 409                       # closed is final

    # Closed: no new invoices, but the vendor's link still shows it, and it still counts.
    big, small = lines
    assert vendor_invoice(token, {small["id"]: 10}, number="LATE").status_code in (404, 409)
    assert see(token).status_code == 200
    listed = next(x for x in api.get(curl(org), headers=headers(pm.client)).json() if x["id"] == cid)
    assert listed["invoice_totals"]["paid"] == 1500


def test_a_project_closes_once_every_contract_is_closed_or_void(service, org, pm, lines, sent):
    c, v = signed(service, org, pm, lines, sent)
    url = f"/projects/{org.project_id}"
    first = api.get(f"{url}/closeout", headers=headers(pm.client)).json()
    assert first["closed"] is False and first["can_close"] is True
    assert {x["key"]: x["count"] for x in first["checks"]}["contracts_closed"] == 1
    today = date.today().isoformat()
    assert api.post(f"{url}/close", headers=headers(pm.client), json={"completion_date": today}).status_code == 422

    assert void(org, pm.client, c["id"]).status_code == 200
    engineer = team_member(service, org, "site_engineer")
    assert api.post(f"{url}/close", headers=headers(engineer.client), json={"completion_date": today}).status_code == 403
    future = (date.today() + timedelta(days=3)).isoformat()
    assert api.post(f"{url}/close", headers=headers(pm.client), json={"completion_date": future}).status_code == 422
    done = api.post(f"{url}/close", headers=headers(pm.client), json={"completion_date": today, "notes": "Handed over"})
    assert done.status_code == 200, done.text
    final = done.json()
    assert final["closed"] is True and final["completion_date"] == today and final["notes"] == "Handed over"
    assert final["totals"]["final_budget"] > 0 and final["lines"]
    assert api.get(url, headers=headers(pm.client)).json()["status"] == "completed"

    # Read-only from here on.
    assert api.post(f"{url}/close", headers=headers(pm.client), json={"completion_date": today}).status_code == 409
    assert api.patch(url, headers=headers(pm.client), json={"name": "Renamed"}).status_code == 409
    assert api.post(f"{url}/bids", headers=headers(pm.client), json={"name": "Late package"}).status_code in (409, 422)


def test_closed_status_only_comes_from_closing(service, org, pm, lines):
    url = f"/projects/{org.project_id}"
    assert api.patch(url, headers=headers(pm.client), json={"status": "completed"}).status_code == 409


def test_closeout_is_private_to_the_company(service, org, pm, lines, sent):
    c, v = signed(service, org, pm, lines, sent)
    other = _make_tenant(service, "co")
    h = headers(other.client)
    assert api.get(f"/projects/{org.project_id}/closeout", headers=h).status_code == 404
    assert api.post(f"/projects/{org.project_id}/close", headers=h, json={"completion_date": date.today().isoformat()}).status_code == 404
    mine = f"/projects/{other.project_id}/contracts/{c['id']}"
    assert api.post(f"{mine}/close", headers=h).status_code == 404
    assert api.post(f"{mine}/lien-waiver", headers=h, files={"file": WAIVER}).status_code == 404
    assert api.get(f"{mine}/lien-waiver/link", headers=h).status_code == 404
