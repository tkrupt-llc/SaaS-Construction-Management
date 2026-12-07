"""Task 8.6, simplified: vendors submit sealed prices, opened and compared after the deadline."""
import json
import re
import uuid

import httpx
import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_bids import (PDF, api as _api, create, invite, lines, mail, org, package, patch, pm, ready, soon, token, upload, url,  # noqa: F401
                       vendor, visit)
from test_budget_changes import approved
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
# A sealed amount (900) as a whole number, not digits inside an id.
AMOUNT = re.compile(r"\b900(?:\.0+)?\b")


def submit(link, prices, files=(), **body):
    payload = {"prices": [{"line_id": k, "amount": v} for k, v in prices.items()], "includes_tax": True, **body}
    return api.post("/vendor-bids/submit", data={"token": link, "bid": json.dumps(payload)},
                    files=[("files", (name, data, "application/octet-stream")) for name, data in files])


def close(service, pid):
    service.table("bid_packages").update({"deadline": soon(-1)}).eq("id", pid).execute()


def open_bids(org, client, pid):
    return api.post(url(org, f"/{pid}/open"), headers=headers(client))


def compare(org, client, pid):
    return api.get(url(org, f"/{pid}/comparison"), headers=headers(client))


@pytest.fixture()
def sent(org, pm, lines):
    """An open package with two invited vendors: (package id, vendors, links)."""
    pid = ready(org, pm.client, lines)
    vendors = [vendor(org), vendor(org)]
    assert invite(org, pm.client, pid, *vendors).status_code == 201
    messages = mail(org, *vendors)
    return pid, vendors, [token(messages[v["id"]]) for v in vendors]


def test_submitting_and_comparing(service, org, pm, lines, sent):
    pid, (v, w), (a, b) = sent
    big, small = lines
    seen = visit(a).json()
    assert [set(x) for x in seen["lines"]] == [{"id", "label"}] * 2 and seen["my_bid"] is None
    first = submit(a, {big["id"]: "900.50", small["id"]: 600}, files=[("offer.pdf", PDF)], exclusions=" Lifts ", start_date="2027-03-01")
    assert first.status_code == 200, first.text
    mine = first.json()["my_bid"]
    assert mine["total"] == 1500.5 and mine["version"] == 1 and mine["exclusions"] == "Lifts" and mine["files"][0]["file_name"] == "offer.pdf"
    assert visit(b).json()["my_bid"] is None                             # never another vendor's
    assert submit(b, {big["id"]: 1100}, includes_tax=False).status_code == 200
    receipt = mail(org, v)[v["id"]]
    assert "received" in receipt.subject.lower() and not AMOUNT.search(receipt.text) and "1,500" not in receipt.text

    # Sealed: only that bids arrived.
    p = package(org, pm.client, pid)
    assert p["bids_received"] == 2 and not AMOUNT.search(json.dumps(p)) and all(i["submitted_at"] for i in p["invitations"])
    assert compare(org, pm.client, pid).status_code == 409 and open_bids(org, pm.client, pid).status_code == 409
    for table in ("bid_submissions", "bid_line_items", "bid_attachments"):
        for client in (org.client, pm.client):
            assert client.table(table).select("id").execute().data == []
    for client in (org.client, pm.client):
        with pytest.raises(APIError):
            client.rpc("fn_vendor_bid", {"p_invitation_id": p["invitations"][0]["id"]}).execute()

    close(service, pid)
    assert compare(org, pm.client, pid).status_code == 409               # still sealed until opened
    assert open_bids(org, pm.client, pid).status_code == 200
    assert package(org, pm.client, pid)["status"] == "evaluating"
    seen = compare(org, pm.client, pid).json()
    assert [(x["id"], x["budget"]) for x in seen["lines"]] == [(x["id"], x["revised_amount"]) for x in sorted(lines, key=lambda x: x["cost_code"])]
    assert [(x["vendor_name"], x["total"]) for x in seen["bids"]] == [(w["company_name"], 1100), (v["company_name"], 1500.5)]
    assert seen["bids"][0]["prices"] == {big["id"]: 1100} and seen["bids"][1]["includes_tax"] is True
    assert seen["no_bid"] == [] and seen["opened_by"]
    file_id = seen["bids"][1]["files"][0]["id"]
    link = api.get(url(org, f"/{pid}/bid-files/{file_id}/link"), headers=headers(pm.client))
    assert httpx.get(link.json()["url"]).content == PDF
    # The deadline is now fixed, and the vendor keeps a view of their own bid.
    assert api.put(url(org, f"/{pid}/deadline"), headers=headers(pm.client), json={"deadline": soon()}).status_code == 409
    assert open_bids(org, pm.client, pid).status_code == 409
    after = visit(a).json()
    assert after["status"] == "closed" and after["my_bid"]["total"] == 1500.5 and "lines" not in after
    actions = service.table("audit_log").select("action,details").eq("entity_id", pid).order("created_at").execute().data
    assert [x["action"] for x in actions] == ["bid.submitted", "bid.submitted", "bid.opened"]
    assert not AMOUNT.search(json.dumps(actions))
    assert api.post(url(org, f"/{pid}/cancel"), headers=headers(pm.client)).status_code == 200


def test_replacing_a_bid_until_the_deadline(service, org, pm, lines, sent):
    pid, (v, _), (a, _) = sent
    big, small = lines
    submit(a, {big["id"]: 900, small["id"]: 600}, files=[("one.pdf", PDF), ("two.pdf", PDF)])
    kept = visit(a).json()["my_bid"]["files"][0]["id"]
    again = submit(a, {big["id"]: 800}, files=[("three.pdf", PDF)], keep_file_ids=[kept])
    mine = again.json()["my_bid"]
    assert mine["version"] == 2 and mine["prices"] == {big["id"]: 800}
    assert sorted(f["file_name"] for f in mine["files"]) == ["one.pdf", "three.pdf"]
    rows = service.table("bid_submissions").select("revision_number,is_superseded").eq("vendor_id", v["id"]).order("revision_number").execute().data
    assert rows == [{"revision_number": 1, "is_superseded": True}, {"revision_number": 2, "is_superseded": False}]
    inv = next(i for i in package(org, pm.client, pid)["invitations"] if i["vendor_id"] == v["id"])
    assert inv["versions"] == 2
    close(service, pid)
    assert submit(a, {big["id"]: 1}).status_code == 409
    # A new deadline, before opening, lets vendors bid again.
    api.put(url(org, f"/{pid}/deadline"), headers=headers(pm.client), json={"deadline": soon()})
    assert submit(a, {big["id"]: 700}).json()["my_bid"]["version"] == 3


def test_bids_are_checked(service, org, pm, lines, sent):
    pid, _, (a, b) = sent
    big, small = lines
    foreign = approved(_make_tenant_org := _make_tenant(service, "bn"), team_member(service, _make_tenant_org, "project_manager"))[0]
    assert submit(a, {}).status_code == 422
    assert submit(a, {big["id"]: -1}).status_code == 422
    assert submit(a, {big["id"]: "1.234"}).status_code == 422
    assert submit(a, {foreign["id"]: 5}).status_code == 422
    assert submit(a, {str(uuid.uuid4()): 5}).status_code == 422
    assert submit(a, {big["id"]: 5}, includes_tax=None).status_code == 422
    assert submit(a, {big["id"]: 5}, files=[("x.pdf", b"<html>")]).status_code == 422
    assert submit(a, {big["id"]: 5}, files=[("x.pdf", PDF)] * 6).status_code == 422
    twice = api.post("/vendor-bids/submit", data={"token": a, "bid": json.dumps(
        {"includes_tax": True, "prices": [{"line_id": big["id"], "amount": 1}] * 2})})
    assert twice.status_code == 422
    assert submit("x" * 43, {big["id"]: 5}).status_code == 404
    assert package(org, pm.client, pid)["bids_received"] == 0            # nothing half saved
    # Another vendor's file cannot be carried into a bid.
    submit(a, {big["id"]: 5}, files=[("secret.pdf", PDF)])
    secret = visit(a).json()["my_bid"]["files"][0]["id"]
    submit(b, {big["id"]: 6})
    assert submit(b, {big["id"]: 6}, keep_file_ids=[secret]).json()["my_bid"]["files"] == []
    api.post(url(org, f"/{pid}/cancel"), headers=headers(pm.client))
    assert submit(a, {big["id"]: 5}).status_code == 409


def test_a_resent_link_still_reaches_the_bid(org, pm, lines, sent):
    pid, (v, _), (a, _) = sent
    submit(a, {lines[0]["id"]: 5})
    inv = next(i for i in package(org, pm.client, pid)["invitations"] if i["vendor_id"] == v["id"])
    mail(org, v)
    api.post(url(org, f"/{pid}/invitations/{inv['id']}/resend"), headers=headers(pm.client))
    new = token(mail(org, v)[v["id"]])
    assert submit(a, {lines[0]["id"]: 6}).status_code == 404
    assert submit(new, {lines[0]["id"]: 6}).json()["my_bid"]["version"] == 2


def test_who_opens_and_compares(service, org, pm, lines, sent):
    pid, _, (a, _) = sent
    close(service, pid)
    assert open_bids(org, pm.client, pid).status_code == 409             # no bids yet
    service.table("bid_packages").update({"deadline": soon()}).eq("id", pid).execute()
    submit(a, {lines[0]["id"]: 5}, files=[("offer.pdf", PDF)])
    close(service, pid)
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    buyer = add_member(service, org.org_id, "procurement_manager")
    other = _make_tenant(service, "bo")
    for client, code in ((engineer.client, 403), (outsider.client, 404), (other.client, 404)):
        assert open_bids(org, client, pid).status_code == code
        assert compare(org, client, pid).status_code == code
    assert open_bids(org, buyer.client, pid).status_code == 200
    seen = compare(org, buyer.client, pid).json()
    assert len(seen["no_bid"]) == 1
    file_id = seen["bids"][0]["files"][0]["id"]
    for client, code in ((engineer.client, 403), (outsider.client, 404), (other.client, 404)):
        assert compare(org, client, pid).status_code == code
        assert api.get(url(org, f"/{pid}/bid-files/{file_id}/link"), headers=headers(client)).status_code == code
    second = ready(org, pm.client, lines)
    assert api.get(url(org, f"/{second}/bid-files/{file_id}/link"), headers=headers(pm.client)).status_code == 404


def test_a_sealed_file_has_no_link(service, org, pm, lines, sent):
    pid, _, (a, _) = sent
    submit(a, {lines[0]["id"]: 5}, files=[("offer.pdf", PDF)])
    file_id = visit(a).json()["my_bid"]["files"][0]["id"]
    assert api.get(url(org, f"/{pid}/bid-files/{file_id}/link"), headers=headers(pm.client)).status_code == 404
    path = service.table("bid_attachments").select("file_path").eq("id", file_id).execute().data[0]["file_path"]
    for client in (org.client, pm.client):
        with pytest.raises(Exception):
            client.storage.from_("bid-submissions").download(path)


def test_a_package_priced_as_one_total(service, org, pm, lines):
    big, _ = lines
    assert package(org, pm.client, ready(org, pm.client, lines))["pricing"] == "lines"      # the default
    assert create(org, pm.client, name="Odd", pricing="lump").status_code == 422
    pid = ready(org, pm.client, lines, pricing="total")
    assert package(org, pm.client, pid)["pricing"] == "total"
    v = vendor(org)
    assert invite(org, pm.client, pid, v).status_code == 201
    link = token(mail(org, v)[v["id"]])
    seen = visit(link).json()
    assert seen["pricing"] == "total" and len(seen["lines"]) == 2                          # lines show as the scope
    assert submit(link, {big["id"]: 100}, total="100").status_code == 422                  # no prices by line
    assert submit(link, {}).status_code == 422                                             # a total is needed
    assert submit(link, {}, total="-1").status_code == 422
    sent = submit(link, {}, total="2500.75")
    assert sent.status_code == 200, sent.text
    assert sent.json()["my_bid"]["total"] == 2500.75 and sent.json()["my_bid"]["prices"] == {}
    assert patch(org, pm.client, pid, pricing="lines").status_code == 409                  # fixed once vendors are invited

    close(service, pid)
    assert open_bids(org, pm.client, pid).status_code == 200
    seen = compare(org, pm.client, pid).json()
    assert seen["pricing"] == "total" and [(b["total"], b["prices"]) for b in seen["bids"]] == [(2500.75, {})]
