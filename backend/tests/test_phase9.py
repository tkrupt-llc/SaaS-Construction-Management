"""Phase 9, task 10: contract to payment in one run, the money rules, the CSV export, permissions
and tenant isolation. Each task's own tests cover the details; this one checks they fit together."""
import csv
import io
import json
import uuid

from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import decide
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_closeout import waiver
from test_contract_milestones import add, done, signed
from test_contract_vendor_link import contract_mail, link_token, see
from test_contracts import curl, detail
from test_invoices import PDF, team_invoice, vendor_invoice
from test_payments import pay, release
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, create_role, headers

from app.main import app

api = TestClient(app)


def rows(response) -> list[dict]:
    assert response.status_code == 200, response.text
    assert response.headers["content-type"].startswith("text/csv")
    return list(csv.DictReader(io.StringIO(response.content.decode("utf-8-sig"))))


def budget_line(client, org, line_id):
    got = api.get(f"/projects/{org.project_id}/budget", headers=headers(client)).json()
    line = next(l for l in got["lines"] if l["id"] == line_id)
    return line["approved_cost"], line["paid_cost"]


def test_contract_to_payment_in_one_run(service, org, pm, lines, sent):
    big, small = lines                                                         # 900 and 600 on the contract
    approved_before, paid_before = budget_line(pm.client, org, big["id"])
    c, v = signed(service, org, pm, lines, sent)
    cid = c["id"]
    token = link_token(contract_mail(org, v))

    # Milestones decide what the big line can bill.
    m = add(org, pm.client, cid, big["id"], name="Rough-in", amount=450).json()["milestones"][0]
    assert vendor_invoice(token, {big["id"]: 100}).status_code == 422
    done(org, pm.client, cid, m["id"])

    # Invoice 1: the vendor bills the milestone and part of the small line; rejected, then sent again.
    first = vendor_invoice(token, {big["id"]: 450, small["id"]: 150}, number="P-1")
    assert first.status_code == 201, first.text
    inv = detail(org, pm.client, cid)["invoices"][0]
    assert (inv["gross"], inv["retention"], inv["payable"]) == (600, 60, 540)
    decide(org.client, inv["run_id"], "rejected", notes="Missing timesheets")
    assert vendor_invoice(token, {big["id"]: 450, small["id"]: 150}, number="P-1").status_code == 201
    inv = detail(org, pm.client, cid)["invoices"][0]
    decide(org.client, inv["run_id"], "approved")

    # Paid in two parts.
    assert pay(org.client, inv["id"], 300, reference="ACH-1").status_code == 201
    assert pay(org.client, inv["id"], 240, reference="ACH-2").status_code == 201
    assert next(i for i in see(token).json()["invoices"] if i["id"] == inv["id"])["status"] == "paid"

    # Invoice 2, entered by the team, for the rest of the small line.
    assert team_invoice(org, pm.client, cid, {small["id"]: 450}, number="P-2").status_code == 201
    second = detail(org, pm.client, cid)["invoices"][0]
    decide(org.client, second["run_id"], "approved")
    assert pay(org.client, second["id"], second["payable"], reference="ACH-3").status_code == 201

    # Retention: 10% of 1,050 approved, released once and paid.
    assert detail(org, pm.client, cid)["invoice_totals"]["releasable"] == 105
    rel = next(i for i in release(org, pm.client, cid).json()["invoices"] if i["invoice_type"] == "retention_release")
    decide(org.client, rel["run_id"], "approved")
    assert waiver(org, pm.client, cid).status_code == 200                       # Task 10.3: before retention is paid
    assert pay(org.client, rel["id"], 105, reference="RET-1").status_code == 201

    totals = detail(org, pm.client, cid)["invoice_totals"]
    assert (totals["billed"], totals["retention_held"], totals["releasable"], totals["paid"]) == (1050, 0, 0, 1050)
    listed = next(x for x in api.get(curl(org), headers=headers(pm.client)).json() if x["id"] == cid)
    assert listed["invoice_totals"]["paid"] == 1050

    # The budget counts it all: the big line was billed and paid 450.
    approved_after, paid_after = budget_line(pm.client, org, big["id"])
    assert (approved_after - approved_before, paid_after - paid_before) == (450, 450)

    # The export lists the invoices a row per line, and every payment.
    invoices = rows(api.get("/payments/export/invoices.csv", headers=headers(org.client)))
    mine = [r for r in invoices if r["Contract"] == c["contract_number"]]
    assert sorted((r["Our number"] == rel["code"], r["Line amount"]) for r in mine) == \
        [(False, "150.0"), (False, "450.0"), (False, "450.0"), (True, "105.0")]
    payments = [r for r in rows(api.get("/payments/export/payments.csv", headers=headers(org.client)))
                if r["Contract"] == c["contract_number"]]
    assert sorted(r["Reference"] for r in payments) == ["ACH-1", "ACH-2", "ACH-3", "RET-1"]
    assert rows(api.get("/payments/export/payments.csv", headers=headers(org.client), params={"end": "2000-01-01"})) == []
    assert api.get("/payments/export/payments.csv", headers=headers(org.client),
                   params={"start": "2026-12-02", "end": "2026-12-01"}).status_code == 422


def test_export_cells_are_not_run_as_formulas(service, org, pm, lines, sent):
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    vendor_invoice(token, {small["id"]: 100}, number="=HYPERLINK(\"x\")")
    inv = detail(org, pm.client, c["id"])["invoices"][0]
    decide(org.client, inv["run_id"], "approved")
    exported = rows(api.get("/payments/export/invoices.csv", headers=headers(org.client)))
    cell = next(r["Vendor invoice #"] for r in exported if r["Contract"] == c["contract_number"])
    assert cell.startswith("'=")


def test_phase9_permissions(service, org, pm, lines, sent):
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    vendor_invoice(token, {small["id"]: 100})
    inv = detail(org, pm.client, c["id"])["invoices"][0]
    decide(org.client, inv["run_id"], "approved")

    engineer = team_member(service, org, "site_engineer")                    # on the project, can't bill
    assert team_invoice(org, engineer.client, c["id"], {small["id"]: 10}).status_code == 403
    assert release(org, engineer.client, c["id"]).status_code == 403
    for client in (pm.client, engineer.client):                              # no Manage payments
        assert api.get("/payments", headers=headers(client)).status_code == 403
        assert pay(client, inv["id"], 10).status_code == 403
        assert api.get("/payments/export/invoices.csv", headers=headers(client)).status_code == 403

    payer = add_member(service, org.org_id, "project_manager")               # Manage payments only
    key = f"payer_{uuid.uuid4().hex[:6]}"
    create_role(service, org.org_id, key, ["payments.manage"])
    service.table("memberships").update({"role": key}).eq("user_id", payer.user_id).eq("organization_id", org.org_id).execute()
    assert pay(payer.client, inv["id"], 10, reference="P-ONLY").status_code == 201
    assert api.get(curl(org, f"/{c['id']}"), headers=headers(payer.client)).status_code == 404  # not on the project


def test_phase9_tenant_isolation(service, org, pm, lines, sent):
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    vendor_invoice(token, {small["id"]: 100})
    inv = detail(org, pm.client, c["id"])["invoices"][0]
    decide(org.client, inv["run_id"], "approved")
    pay(org.client, inv["id"], 10, reference="ISO-1")
    payment = next(p for p in api.get("/payments", headers=headers(org.client)).json()["payments"] if p["invoice_id"] == inv["id"])

    other = _make_tenant(service, "p9")
    h = headers(other.client)
    listed = api.get("/payments", headers=h).json()
    assert listed["to_pay"] == [] and listed["payments"] == []
    assert pay(other.client, inv["id"], 10, reference="X").status_code == 404
    assert api.post(f"/payments/{payment['id']}/reverse", headers=h, json={"reason": "x"}).status_code == 404
    assert api.get(f"/payments/{payment['id']}/file", headers=h).status_code == 404
    assert api.get(f"/payments/invoices/{inv['id']}/file", headers=h).status_code == 404
    assert api.get(f"/approvals/requests/{inv['run_id']}/invoice-file", headers=h).status_code == 404
    assert rows(api.get("/payments/export/invoices.csv", headers=h)) == []
    assert rows(api.get("/payments/export/payments.csv", headers=h)) == []
    other_contracts = f"/projects/{other.project_id}/contracts/{c['id']}"
    assert api.post(f"{other_contracts}/retention-release", headers=h, json={}).status_code == 404
    assert api.post(f"{other_contracts}/invoices", headers=h,
                    data={"data": json.dumps({"invoice_number": "X", "invoice_date": "2026-12-01", "lines": [
                        {"line_id": small["id"], "amount": 1}]})}, files={"file": PDF}).status_code == 404
