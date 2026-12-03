"""Phase 9, task 1: the vendor's link to a signed contract."""
import re

from fastapi.testclient import TestClient

from test_contracts import attach, awarded, create, curl, detail, sign, void
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_project_cost_codes_api import team_member
from test_email import FakeProvider
from test_roles_permissions import headers

from app.email.worker import process_due
from app.main import app

api = TestClient(app)


def link_token(message):
    return re.search(r"/\?contract#([\w-]+)", message.text).group(1)


def contract_mail(org, v):
    """The newest contract-link email to the vendor's contact."""
    provider = FakeProvider()
    process_due(provider, limit=100, organization_id=org.org_id)
    found = [m for m in provider.sent if m.to == v["contacts"][0]["email"] and "/?contract#" in m.text]
    return found[-1] if found else None


def see(value):
    return api.post("/vendor-contracts/open", json={"token": value})


def resend(org, client, contract_id):
    return api.post(curl(org, f"/{contract_id}/vendor-link"), headers=headers(client))


def test_signing_sends_the_vendor_a_link(service, org, pm, lines, sent):
    pid, v = awarded(service, org, pm, lines, sent)
    c = create(org, pm.client, pid).json()
    assert resend(org, pm.client, c["id"]).status_code == 409                  # a draft has no link
    assert detail(org, pm.client, c["id"])["vendor_link"] is None
    attach(org, pm.client, c["id"])
    assert sign(org, pm.client, c["id"]).status_code == 200
    message = contract_mail(org, v)
    assert message and c["contract_number"] in message.subject
    first = link_token(message)

    seen = see(first)
    assert seen.status_code == 200, seen.text
    body = seen.json()
    assert (body["contract_number"], body["vendor_name"], body["amount"], body["retention_rate"]) == \
        (c["contract_number"], v["company_name"], 1500, 10)
    assert {x["amount"] for x in body["lines"]} == {900, 600} and all(set(x) == {"line_id", "label", "amount"} for x in body["lines"])
    assert "budget" not in str(body) and len(body["files"]) == 1
    assert api.post(f"/vendor-contracts/files/{body['files'][0]['id']}", json={"token": first}).status_code == 200
    assert api.post("/vendor-contracts/files/00000000-0000-0000-0000-000000000000", json={"token": first}).status_code == 404
    status = detail(org, pm.client, c["id"])["vendor_link"]
    assert status["email"] == v["contacts"][0]["email"] and status["opened_at"]

    engineer = team_member(service, org, "site_engineer")
    assert resend(org, engineer.client, c["id"]).status_code == 403
    again = resend(org, pm.client, c["id"])
    assert again.status_code == 200, again.text
    second = link_token(contract_mail(org, v))
    assert see(first).status_code == 404 and see(second).status_code == 200    # only the newest works

    assert void(org, pm.client, c["id"]).status_code == 200
    assert see(second).status_code == 404                                      # void stops the link
    assert resend(org, pm.client, c["id"]).status_code == 409
    assert see("x" * 40).status_code == 404
