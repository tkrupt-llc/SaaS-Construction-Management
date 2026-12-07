"""Phase 9, task 3: invoices against a signed contract, from the vendor's link or entered by the team."""
import json

from fastapi.testclient import TestClient

from test_contract_milestones import add, done, signed
from test_contract_vendor_link import contract_mail, link_token, see
from test_contracts import curl, detail
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_approval_engine import decide
from test_email import FakeProvider
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.email.worker import process_due
from app.main import app

api = TestClient(app)
PDF = ("invoice.pdf", b"%PDF-1.4 invoice", "application/pdf")


def body(line_amounts, number="V-100", invoice_date="2026-12-01", tax=0, notes=""):
    return json.dumps({"invoice_number": number, "invoice_date": invoice_date, "tax_amount": tax, "notes": notes,
                       "lines": [{"line_id": k, "amount": v} for k, v in line_amounts.items()]})


def vendor_invoice(token, line_amounts, file=PDF, **kw):
    return api.post("/vendor-contracts/invoices", data={"token": token, "data": body(line_amounts, **kw)}, files={"file": file})


def team_invoice(org, client, cid, line_amounts, file=PDF, **kw):
    return api.post(curl(org, f"/{cid}/invoices"), headers=headers(client),
                    data={"data": body(line_amounts, **kw)}, files={"file": file})


def test_the_vendor_invoices_what_is_billable(service, org, pm, lines, sent):
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    cid = c["id"]
    token = link_token(contract_mail(org, v))
    seen = see(token).json()
    assert seen["can_invoice"] is True and seen["invoices"] == []
    assert {b["line_id"]: b["can_bill"] for b in seen["billing"]} == {big["id"]: 900, small["id"]: 600}

    # Milestones on the big line: nothing there is billable until one is done.
    rough = add(org, pm.client, cid, big["id"], amount=400).json()
    rough_id = next(m["id"] for m in rough["milestones"])
    assert vendor_invoice(token, {big["id"]: 100}).status_code == 422
    done(org, pm.client, cid, rough_id)

    assert vendor_invoice(token, {big["id"]: 401}).status_code == 422                    # past the done milestone
    assert vendor_invoice(token, {big["id"]: 100}, number=" ").status_code == 422
    assert vendor_invoice(token, {big["id"]: 100}, invoice_date="2099-01-01").status_code == 422
    assert vendor_invoice(token, {big["id"]: 100}, file=("x.docx", b"PK..", "application/octet-stream")).status_code == 422
    assert vendor_invoice("not-a-real-token-at-all-xx", {big["id"]: 100}).status_code == 404

    sent_ = vendor_invoice(token, {big["id"]: 400, small["id"]: 100}, tax=25, notes="First draw")
    assert sent_.status_code == 201, sent_.text
    seen = sent_.json()
    inv = seen["invoices"][0]
    assert (inv["invoice_number"], inv["status"], inv["gross"], inv["tax"]) == ("V-100", "submitted", 500, 25)
    assert inv["code"].startswith("INV-") and "entered_by" not in inv
    assert inv["payable"] == inv["gross"] - inv["retention"] + inv["tax"]
    assert seen["can_invoice"] is False                                                   # one in review at a time
    assert vendor_invoice(token, {small["id"]: 50}, number="V-101").status_code == 409
    assert api.post(f"/vendor-contracts/invoices/{inv['id']}/file", json={"token": token}).json()["url"]

    # The team sees it, with what is left to bill, and gets an email.
    d = detail(org, pm.client, cid)
    assert {b["line_id"]: b["can_bill"] for b in d["billing"]} == {big["id"]: 0, small["id"]: 500}
    assert d["invoices"][0]["submitted_by"] and d["invoice_totals"]["billed"] == 500
    assert api.get(curl(org, f"/{cid}/invoices/{inv['id']}/file"), headers=headers(pm.client)).json()["url"]
    provider = FakeProvider()
    process_due(provider, limit=100, organization_id=org.org_id)
    assert any("V-100" in m.subject for m in provider.sent)
    # A milestone already billed can't be undone.
    assert done(org, pm.client, cid, rough_id, False).status_code == 409


def test_the_team_enters_a_paper_invoice(service, org, pm, lines, sent):
    big, small = lines
    c, _ = signed(service, org, pm, lines, sent)
    cid = c["id"]
    engineer = team_member(service, org, "site_engineer")
    assert team_invoice(org, engineer.client, cid, {small["id"]: 100}).status_code == 403
    made = team_invoice(org, pm.client, cid, {small["id"]: 600}, number="PAPER-1")
    assert made.status_code == 201, made.text
    inv = made.json()["invoices"][0]
    assert inv["entered_by"] and inv["gross"] == 600
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", inv["id"]).execute().data]
    assert actions


def test_invoices_are_reviewed_through_approvals(service, org, pm, lines, sent):
    """Task 4: each invoice is an approval request; the outcome sets the invoice and tells the vendor."""
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    cid = c["id"]
    token = link_token(contract_mail(org, v))
    first = vendor_invoice(token, {small["id"]: 100}).json()["invoices"][0]
    inv = detail(org, pm.client, cid)["invoices"][0]
    assert inv["run_id"] and inv["review"]["status"] == "pending"
    got = api.get(f"/approvals/requests/{inv['run_id']}", headers=headers(org.client))
    assert got.status_code == 200, got.text
    subject = got.json()["subject"]["invoice"]
    assert (subject["invoice_number"], subject["gross"], subject["from"]) == ("V-100", 100, "Sent by the vendor")
    assert subject["lines"][0]["amount"] == 100 and subject["contract_id"] == cid
    assert decide(org.client, inv["run_id"], "partial_approved", 50).status_code == 422   # no lower amounts for now

    # Rejected: the vendor sees why, can send again and reuse the number.
    assert decide(org.client, inv["run_id"], "rejected", notes="Wrong rate").status_code == 200
    seen = see(token).json()
    assert (seen["invoices"][0]["status"], seen["invoices"][0]["rejection_reason"]) == ("rejected", "Wrong rate")
    assert seen["can_invoice"] is True and seen["invoice_totals"]["billed"] == 0
    second = vendor_invoice(token, {small["id"]: 200})
    assert second.status_code == 201, second.text

    second_inv = detail(org, pm.client, cid)["invoices"][0]
    assert second_inv["invoice_number"] == "V-100"                                      # same number after a rejection
    assert decide(org.client, second_inv["run_id"], "approved").status_code == 200
    statuses = {i["id"]: i["status"] for i in see(token).json()["invoices"]}
    assert statuses == {first["id"]: "rejected", second_inv["id"]: "approved_for_payment"}

    # Approved: the amounts are fixed for payment.
    row = service.table("invoices").select("status,approved_gross_amount,approved_payable_amount,payable_amount")         .eq("id", second_inv["id"]).execute().data[0]
    assert row["status"] == "approved_for_payment" and row["approved_payable_amount"] == row["payable_amount"]
    provider = FakeProvider()
    process_due(provider, limit=100, organization_id=org.org_id)
    to_vendor = [m.subject for m in provider.sent if m.to == v["contacts"][0]["email"]]
    assert {"Invoice V-100 rejected", "Invoice V-100 approved"} <= set(to_vendor)


def test_review_fixes_for_invoices(service, org, pm, lines, sent):
    """A line listed twice can't bill it twice; approvers open the PDF from the request."""
    big, small = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    twice = api.post("/vendor-contracts/invoices", files={"file": PDF}, data={"token": token, "data": json.dumps({
        "invoice_number": "DUP-1", "invoice_date": "2026-12-01", "tax_amount": 0, "notes": "",
        "lines": [{"line_id": small["id"], "amount": 600}, {"line_id": small["id"], "amount": 600}]})})
    assert twice.status_code == 422

    vendor_invoice(token, {small["id"]: 100})
    run_id = detail(org, pm.client, c["id"])["invoices"][0]["run_id"]
    assert api.get(f"/approvals/requests/{run_id}/invoice-file", headers=headers(org.client)).json()["url"]
    outsider = add_member(service, org.org_id, "project_manager")                       # not on the request
    assert api.get(f"/approvals/requests/{run_id}/invoice-file", headers=headers(outsider.client)).status_code == 404
