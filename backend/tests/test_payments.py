"""Phase 9, task 5: paying approved invoices, with part payments, undo and the expired-insurance block."""
import json
import uuid
from datetime import date, timedelta

from fastapi.testclient import TestClient

from test_contract_vendor_link import contract_mail, link_token, see
from test_contracts import curl, detail
from test_contract_milestones import signed
from test_invoices import vendor_invoice
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_approval_engine import decide
from test_email import FakeProvider
from test_roles_permissions import add_member, create_role, headers

from app.email.worker import process_due
from app.main import app

api = TestClient(app)
PNG = ("receipt.png", b"\x89PNG\r\n\x1a\n receipt", "image/png")


def pay(client, invoice_id, amount, reference="TX-1", file=None, **kw):
    data = {"invoice_id": invoice_id, "payment_date": kw.get("payment_date", date.today().isoformat()),
            "amount": amount, "method": kw.get("method", "ach"), "reference": reference, "notes": kw.get("notes", "")}
    return api.post("/payments", headers=headers(client), data={"data": json.dumps(data)},
                    files={"file": file} if file else None)


def approved_invoice(service, org, pm, lines, sent, amount=500):
    """A signed contract with one vendor invoice approved for payment."""
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    assert vendor_invoice(token, {small["id"]: amount}).status_code == 201
    inv = detail(org, pm.client, c["id"])["invoices"][0]
    assert decide(org.client, inv["run_id"], "approved").status_code == 200
    return c, v, token, inv


def test_approved_invoices_are_paid_in_parts(service, org, pm, lines, sent):
    c, v, token, inv = approved_invoice(service, org, pm, lines, sent)
    payable = inv["payable"]                                          # 500 less 10% retention = 450

    # Only those with Manage payments see the list or pay.
    assert api.get("/payments", headers=headers(pm.client)).status_code == 403
    assert pay(pm.client, inv["id"], 100).status_code == 403
    payer = add_member(service, org.org_id, "project_manager")
    key = f"payer_{uuid.uuid4().hex[:6]}"
    create_role(service, org.org_id, key, ["payments.manage"])
    service.table("memberships").update({"role": key}).eq("user_id", payer.user_id).eq("organization_id", org.org_id).execute()

    listed = api.get("/payments", headers=headers(payer.client)).json()
    row = next(x for x in listed["to_pay"] if x["invoice_id"] == inv["id"])
    assert (row["payable"], row["paid"], row["remaining"], row["vendor_name"]) == (payable, 0, payable, v["company_name"])
    assert row["overdue"] is False and row["insurance_expired"] is False
    assert api.get(f"/payments/invoices/{inv['id']}/file", headers=headers(payer.client)).json()["url"]

    # Checks: amount, future date, method.
    assert pay(payer.client, inv["id"], payable + 1).status_code == 422
    assert pay(payer.client, inv["id"], 10, payment_date=(date.today() + timedelta(days=1)).isoformat()).status_code == 422
    assert pay(payer.client, inv["id"], 10, method="crypto").status_code == 422
    assert pay(payer.client, inv["id"], 10, reference=" ").status_code == 422

    # A part payment with a receipt, then the rest.
    first = pay(payer.client, inv["id"], 200, reference="TX-1", file=PNG)
    assert first.status_code == 201, first.text
    row = next(x for x in first.json()["to_pay"] if x["invoice_id"] == inv["id"])
    assert (row["status"], row["paid"], row["remaining"]) == ("partially_paid", 200, payable - 200)
    made = next(p for p in first.json()["payments"] if p["invoice_id"] == inv["id"])
    assert made["file_name"] == "receipt.png" and made["recorded_by"]
    assert api.get(f"/payments/{made['id']}/file", headers=headers(payer.client)).json()["url"]
    assert pay(payer.client, inv["id"], 50, reference="tx-1").status_code == 409             # same reference twice

    rest = pay(payer.client, inv["id"], payable - 200, reference="TX-2").json()
    assert all(x["invoice_id"] != inv["id"] for x in rest["to_pay"])
    seen = see(token).json()["invoices"][0]
    assert (seen["status"], seen["paid"]) == ("paid", payable)
    assert pay(payer.client, inv["id"], 1, reference="TX-3").status_code == 409             # nothing left to pay

    # Undo a payment recorded by mistake: the invoice is owed again.
    assert api.post(f"/payments/{made['id']}/reverse", headers=headers(payer.client), json={"reason": ""}).status_code == 422
    undone = api.post(f"/payments/{made['id']}/reverse", headers=headers(payer.client), json={"reason": "Wrong invoice"})
    assert undone.status_code == 200, undone.text
    row = next(x for x in undone.json()["to_pay"] if x["invoice_id"] == inv["id"])
    assert (row["status"], row["remaining"]) == ("partially_paid", 200)
    assert next(p for p in undone.json()["payments"] if p["id"] == made["id"])["status"] == "reversed"
    assert api.post(f"/payments/{made['id']}/reverse", headers=headers(payer.client), json={"reason": "x"}).status_code == 404

    # The vendor is told about each payment.
    provider = FakeProvider()
    process_due(provider, limit=200, organization_id=org.org_id)
    subjects = [m.subject for m in provider.sent if m.to == v["contacts"][0]["email"]]
    assert subjects.count("Payment sent for invoice V-100") == 2


def test_a_vendor_with_expired_insurance_cannot_be_paid(service, org, pm, lines, sent):
    c, v, token, inv = approved_invoice(service, org, pm, lines, sent, amount=100)
    service.table("vendors").update({"insurance_expiration_date": (date.today() - timedelta(days=1)).isoformat()}) \
        .eq("id", v["id"]).execute()
    row = next(x for x in api.get("/payments", headers=headers(org.client)).json()["to_pay"] if x["invoice_id"] == inv["id"])
    assert row["insurance_expired"] is True
    blocked = pay(org.client, inv["id"], 10)
    assert blocked.status_code == 409 and "insurance expired" in blocked.json()["detail"]

    service.table("vendors").update({"insurance_expiration_date": (date.today() + timedelta(days=365)).isoformat()}) \
        .eq("id", v["id"]).execute()
    assert pay(org.client, inv["id"], 10).status_code == 201


def test_unapproved_invoices_and_other_companies_cannot_be_paid(service, org, pm, lines, sent):
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    vendor_invoice(token, {small["id"]: 100})
    waiting = detail(org, pm.client, c["id"])["invoices"][0]
    assert pay(org.client, waiting["id"], 10).status_code == 409                               # still in review
    assert all(x["invoice_id"] != waiting["id"] for x in api.get("/payments", headers=headers(org.client)).json()["to_pay"])

    from test_bids import _make_tenant
    other = _make_tenant(service, "pay")
    assert pay(other.client, waiting["id"], 10).status_code == 404
    assert api.get(f"/payments/invoices/{waiting['id']}/file", headers=headers(other.client)).status_code == 404


def test_payments_are_audited_with_who_did_them(service, org, pm, lines, sent):
    c, v, token, inv = approved_invoice(service, org, pm, lines, sent, amount=100)
    paid = pay(org.client, inv["id"], 50, reference="AUD-1")
    assert paid.status_code == 201, paid.text
    made = next(p for p in paid.json()["payments"] if p["invoice_id"] == inv["id"])
    assert api.post(f"/payments/{made['id']}/reverse", headers=headers(org.client), json={"reason": "Test"}).status_code == 200
    audit = service.table("audit_log").select("action,actor_user_id").eq("entity_id", inv["id"]).execute().data
    actions = {a["action"]: a["actor_user_id"] for a in audit}
    assert actions.get("invoice.payment_recorded") == org.user_id and actions.get("invoice.payment_undone") == org.user_id


def release(org, client, cid, notes=""):
    return api.post(curl(org, f"/{cid}/retention-release"), headers=headers(client), json={"notes": notes})


def test_retention_is_released_through_approval_then_paid(service, org, pm, lines, sent):
    """Task 6: the team asks to release all the retention held; approved, it is paid like an invoice."""
    from test_project_cost_codes_api import team_member
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    cid = c["id"]
    token = link_token(contract_mail(org, v))
    assert release(org, pm.client, cid).status_code == 409                       # nothing held yet
    vendor_invoice(token, {small["id"]: 500})
    assert release(org, pm.client, cid).status_code == 409                       # an invoice is in review
    inv = detail(org, pm.client, cid)["invoices"][0]
    assert decide(org.client, inv["run_id"], "approved").status_code == 200
    assert detail(org, pm.client, cid)["invoice_totals"]["releasable"] == 50     # 10% of 500

    engineer = team_member(service, org, "site_engineer")
    assert release(org, engineer.client, cid).status_code == 403
    asked = release(org, pm.client, cid, notes="Work complete")
    assert asked.status_code == 201, asked.text
    rel = next(i for i in asked.json()["invoices"] if i["invoice_type"] == "retention_release")
    assert (rel["status"], rel["gross"], rel["retention"], rel["payable"]) == ("submitted", 50, 0, 50)
    assert rel["invoice_number"] == f"Retention {c['contract_number']}"
    assert release(org, pm.client, cid).status_code == 409                       # already asked
    assert vendor_invoice(token, {small["id"]: 50}, number="V-200").status_code == 409

    got = api.get(f"/approvals/requests/{rel['run_id']}", headers=headers(org.client)).json()
    assert got["process_key"] == "retention_release"
    shown = got["subject"]["invoice"]
    assert (shown["invoice_type"], shown["gross"], shown["from"]) == ("retention_release", 50, "Requested by the team")
    assert decide(org.client, rel["run_id"], "partial_approved", 10).status_code == 422
    assert decide(org.client, rel["run_id"], "approved").status_code == 200
    assert detail(org, pm.client, cid)["invoice_totals"]["releasable"] == 0
    assert release(org, pm.client, cid).status_code == 409                       # all released

    row = next(x for x in api.get("/payments", headers=headers(org.client)).json()["to_pay"] if x["invoice_id"] == rel["id"])
    assert row["remaining"] == 50
    assert pay(org.client, rel["id"], 50, reference="RET-1").status_code == 409   # no lien waiver yet (Task 10.3)
    assert row["lien_waiver_missing"] is True
    from test_closeout import waiver
    assert waiver(org, pm.client, cid).status_code == 200
    assert pay(org.client, rel["id"], 50, reference="RET-1").status_code == 201
    seen = next(i for i in see(token).json()["invoices"] if i["id"] == rel["id"])
    assert (seen["status"], seen["paid"]) == ("paid", 50)


def test_approved_and_paid_cost_reach_the_budget(service, org, pm, lines, sent):
    """Task 7: each budget line counts its amounts on approved invoices, and the payments' share of them."""
    big, small = lines

    def budget():
        got = api.get(f"/projects/{org.project_id}/budget", headers=headers(pm.client)).json()
        return {l["id"]: (l["approved_cost"], l["paid_cost"]) for l in got["lines"]}, got["totals"]

    before, totals_before = budget()
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    vendor_invoice(token, {big["id"]: 300, small["id"]: 200}, tax=50)                  # 500, 10% retention, 50 tax
    inv = detail(org, pm.client, c["id"])["invoices"][0]
    assert budget()[0][small["id"]] == before[small["id"]]                              # in review: not yet
    decide(org.client, inv["run_id"], "approved")
    after, totals = budget()
    assert after[big["id"]][0] - before[big["id"]][0] == 300 and after[small["id"]][0] - before[small["id"]][0] == 200
    assert totals["approved"] - totals_before["approved"] == 500

    pay(org.client, inv["id"], inv["payable"], reference="BUD-1")                        # 450 + 50 tax
    paid, _ = budget()
    assert paid[big["id"]][1] - before[big["id"]][1] == 270                              # 300 less 10%, no tax
    assert paid[small["id"]][1] - before[small["id"]][1] == 180

    rel = api.post(curl(org, f"/{c['id']}/retention-release"), headers=headers(pm.client), json={}).json()
    rel = next(i for i in rel["invoices"] if i["invoice_type"] == "retention_release")
    decide(org.client, rel["run_id"], "approved")
    from test_closeout import waiver
    assert waiver(org, pm.client, c["id"]).status_code == 200                           # Task 10.3: waiver before retention
    assert pay(org.client, rel["id"], 50, reference="BUD-REL").status_code == 201
    released, _ = budget()
    assert released[big["id"]][1] - before[big["id"]][1] == 300 and released[small["id"]][1] - before[small["id"]][1] == 200

    package = api.get(f"/projects/{org.project_id}/budget/by-package", headers=headers(pm.client)).json()["packages"]
    assert all("approved" in p and "paid" in p for p in package)
