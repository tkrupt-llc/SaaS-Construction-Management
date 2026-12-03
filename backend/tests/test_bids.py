"""Task 8.4, simplified: bid packages, invitations and the vendor's link."""
import re
import uuid
from datetime import datetime, timedelta, timezone

import httpx
import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_budget_changes import approved
from test_budgets import add_lines, code_ids, start
from test_email import FakeProvider
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers
from test_vendors import add as add_vendor, contact, edit as edit_vendor, trade_ids

from app.email.worker import process_due
from app.main import app

api = TestClient(app)
PDF = b"%PDF-1.4 drawing"


def soon(days=10):
    return (datetime.now(timezone.utc) + timedelta(days=days)).isoformat()


@pytest.fixture()
def org(service):
    return _make_tenant(service, "bi")


@pytest.fixture()
def pm(service, org):
    return team_member(service, org, "project_manager")


@pytest.fixture()
def lines(org, pm):
    return approved(org, pm)


def url(org, rest=""):
    return f"/projects/{org.project_id}/bids{rest}"


def listing(org, client):
    response = api.get(url(org), headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()


def create(org, client, **body):
    return api.post(url(org), headers=headers(client), json={"name": "Electrical", **body})


def ready(org, client, lines, **body):
    made = create(org, client, scope="Wire the tower", deadline=soon(), line_ids=[x["id"] for x in lines], **body)
    assert made.status_code == 201, made.text
    return made.json()["id"]


def package(org, client, package_id):
    return next(p for p in listing(org, client)["packages"] if p["id"] == package_id)


def patch(org, client, package_id, **body):
    return api.patch(url(org, f"/{package_id}"), headers=headers(client), json=body)


def upload(org, client, package_id, data=PDF, name="plan.pdf"):
    return api.post(url(org, f"/{package_id}/files"), headers=headers(client),
                    files={"file": (name, data, "application/octet-stream")})


def vendor(org, **body):
    made = add_vendor(org.client, contacts=[contact()], **body)
    assert made.status_code == 201, made.text
    return made.json()


def invite(org, client, package_id, *vendors):
    return api.post(url(org, f"/{package_id}/invitations"), headers=headers(client),
                    json={"vendor_ids": [v["id"] for v in vendors]})


def mail(org, *vendors):
    """Send what is queued; the newest message and link per vendor."""
    provider = FakeProvider()
    process_due(provider, limit=100, organization_id=org.org_id)
    found = {}
    for v in vendors:
        messages = [m for m in provider.sent if m.to == v["contacts"][0]["email"]]
        found[v["id"]] = messages[-1] if messages else None
    return found


def token(message):
    return re.search(r"/\?bid#([\w-]+)", message.text).group(1)


def visit(value):
    return api.post("/vendor-bids/open", json={"token": value})


def test_a_draft_package(org, pm, lines):
    made = create(org, pm.client)
    assert made.status_code == 201, made.text
    p = package(org, pm.client, made.json()["id"])
    assert p["status"] == "draft" and p["lines"] == [] and p["deadline"] is None and p["budget"] == 0
    trade = trade_ids(org.client, "Electrical")[0]
    saved = patch(org, pm.client, p["id"], scope=" All wiring ", trade_id=trade, deadline=soon(), line_ids=[lines[0]["id"]])
    assert saved.status_code == 200, saved.text
    p = package(org, pm.client, p["id"])
    assert p["scope"] == "All wiring" and p["trade_name"] == "Electrical" and p["budget"] == 1000
    assert p["lines"][0]["id"] == lines[0]["id"] and p["name"] == "Electrical"
    assert patch(org, pm.client, p["id"], name=" ").status_code == 422
    assert patch(org, pm.client, p["id"], name="a\nb").status_code == 422
    assert patch(org, pm.client, p["id"], line_ids=[str(uuid.uuid4())]).status_code == 422
    assert patch(org, pm.client, p["id"], trade_id=str(uuid.uuid4())).status_code == 422
    assert patch(org, pm.client, p["id"], deadline="2027-01-01T10:00:00").status_code == 422   # no time zone
    assert patch(org, pm.client, str(uuid.uuid4()), name="X").status_code == 404
    assert api.delete(url(org, f"/{p['id']}"), headers=headers(pm.client)).status_code == 204
    assert listing(org, pm.client)["packages"] == []


def test_lines_must_be_of_this_projects_approved_budget(service, org, pm):
    start(org, pm.client)
    draft = add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 5}]).json()["lines"][0]
    assert create(org, pm.client, line_ids=[draft["id"]]).status_code == 422
    other = _make_tenant(service, "bj")
    theirs = approved(other, team_member(service, other, "project_manager"))[0]
    assert create(org, pm.client, line_ids=[theirs["id"]]).status_code == 422
    assert listing(org, pm.client)["packages"] == []                     # nothing half saved


def test_files(service, org, pm, lines):
    pid = ready(org, pm.client, lines)
    made = upload(org, pm.client, pid)
    assert made.status_code == 201, made.text
    assert upload(org, pm.client, pid, b"PK\x03\x04 sheet", "boq.xlsx").status_code == 201
    assert upload(org, pm.client, pid, b"PK\x03\x04 sheet", "boq.zip").status_code == 422
    assert upload(org, pm.client, pid, b"<html>", "fake.pdf").status_code == 422
    files = package(org, pm.client, pid)["files"]
    assert [f["file_name"] for f in files] == ["plan.pdf", "boq.xlsx"] and "file_path" not in files[0]
    link = api.get(url(org, f"/{pid}/files/{files[0]['id']}/link"), headers=headers(pm.client))
    assert httpx.get(link.json()["url"]).content == PDF
    assert api.delete(url(org, f"/{pid}/files/{files[1]['id']}"), headers=headers(pm.client)).status_code == 204
    path = service.table("bid_package_files").select("file_path").eq("id", files[0]["id"]).execute().data[0]["file_path"]
    with pytest.raises(Exception):
        org.client.storage.from_("bid-files").download(path)
    api.delete(url(org, f"/{pid}"), headers=headers(pm.client))
    with pytest.raises(Exception):
        service.storage.from_("bid-files").download(path)                # gone with the draft


def test_inviting_needs_a_complete_package_and_reachable_vendors(org, pm, lines):
    v = vendor(org)
    for missing in ({"scope": ""}, {"line_ids": []}, {"deadline": None}, {"deadline": soon(-1)}):
        pid = ready(org, pm.client, lines)
        assert patch(org, pm.client, pid, **missing).status_code == 200
        assert invite(org, pm.client, pid, v).status_code == 422, missing
        assert package(org, pm.client, pid)["status"] == "draft"
    pid = ready(org, pm.client, lines)
    off = vendor(org)
    edit_vendor(org.client, off["id"], is_active=False)
    nobody = add_vendor(org.client).json()
    assert invite(org, pm.client, pid, v, off).status_code == 422
    assert invite(org, pm.client, pid, v, nobody).status_code == 422
    assert invite(org, pm.client, pid, {"id": str(uuid.uuid4())}).status_code == 404
    assert package(org, pm.client, pid)["invitations"] == []             # all or none
    assert invite(org, pm.client, pid, v, v).status_code == 201          # a repeat in one request counts once
    assert invite(org, pm.client, pid, v).status_code == 409


def test_the_vendors_link(service, org, pm, lines):
    pid = ready(org, pm.client, lines)
    upload(org, pm.client, pid)
    v, w = vendor(org), vendor(org)
    sent = invite(org, pm.client, pid, v, w)
    assert sent.status_code == 201, sent.text
    assert package(org, pm.client, pid)["status"] == "open"
    messages = mail(org, v, w)
    message = messages[v["id"]]
    assert "Electrical" in message.subject and "1000" not in message.text + message.html
    link = token(message)
    assert link != token(messages[w["id"]])
    assert package(org, pm.client, pid)["invitations"][0]["status"] == "sent"

    seen = visit(link)
    assert seen.status_code == 200, seen.text
    body = seen.json()
    assert set(body) == {"organization_name", "project_name", "vendor_name", "package_name", "deadline", "timezone",
                         "status", "scope", "trade_name", "files", "lines", "currency", "my_bid", "pricing",
                         "addenda", "questions"}
    assert body["status"] == "open" and body["vendor_name"] == v["company_name"] and body["scope"] == "Wire the tower"
    assert w["company_name"] not in seen.text and "1500" not in seen.text and "budget" not in seen.text
    assert visit(link).status_code == 200                                # reusable until the deadline
    states = {i["vendor_id"]: i["status"] for i in package(org, pm.client, pid)["invitations"]}
    assert states == {v["id"]: "opened", w["id"]: "sent"}
    opened = api.post(f"/vendor-bids/files/{body['files'][0]['id']}", json={"token": link})
    assert httpx.get(opened.json()["url"]).content == PDF

    # The link reaches only its own package.
    second = ready(org, pm.client, lines, trade_id=None)
    upload(org, pm.client, second)
    foreign = package(org, pm.client, second)["files"][0]["id"]
    assert api.post(f"/vendor-bids/files/{foreign}", json={"token": link}).status_code == 404
    assert visit("x" * 43).status_code == 404
    # Nothing secret is left behind.
    rows = service.table("magic_link_tokens").select("token_hash").eq("vendor_id", v["id"]).execute().data
    assert all(link not in r["token_hash"] for r in rows)
    log = service.table("email_log").select("payload").eq("organization_id", org.org_id).eq("template", "bid_invitation").execute().data
    assert log and all("accept_url" not in r["payload"] for r in log)


def test_an_unsent_link_is_not_readable_by_colleagues(service, org, pm, lines):
    invite(org, pm.client, ready(org, pm.client, lines), vendor(org))
    with pytest.raises(APIError):
        org.client.table("email_log").select("payload").execute()
    assert org.client.table("email_log").select("id,subject").limit(1).execute().data
    assert not _rows(org.client, "magic_link_tokens")


def _rows(client, table):
    try:
        return client.table(table).select("id").execute().data
    except APIError:
        return []


def test_after_inviting_only_the_deadline_changes(org, pm, lines):
    pid = ready(org, pm.client, lines)
    upload(org, pm.client, pid)
    v = vendor(org)
    invite(org, pm.client, pid, v)
    first = token(mail(org, v)[v["id"]])
    assert patch(org, pm.client, pid, name="X").status_code == 409
    assert upload(org, pm.client, pid).status_code == 409
    file_id = package(org, pm.client, pid)["files"][0]["id"]
    assert api.delete(url(org, f"/{pid}/files/{file_id}"), headers=headers(pm.client)).status_code == 409
    assert api.delete(url(org, f"/{pid}"), headers=headers(pm.client)).status_code == 409

    later = soon(20)
    moved = api.put(url(org, f"/{pid}/deadline"), headers=headers(pm.client), json={"deadline": later})
    assert moved.status_code == 200, moved.text
    assert api.put(url(org, f"/{pid}/deadline"), headers=headers(pm.client), json={"deadline": soon(-1)}).status_code == 422
    message = mail(org, v)[v["id"]]
    assert "deadline" in message.subject.lower()
    for link in (first, token(message)):                                 # both links work to the new date
        assert datetime.fromisoformat(visit(link).json()["deadline"]) == datetime.fromisoformat(later)
    added = vendor(org)
    assert invite(org, pm.client, pid, added).status_code == 201         # more vendors may join


def test_a_resent_link_replaces_the_old_one(org, pm, lines):
    pid = ready(org, pm.client, lines)
    v = vendor(org)
    invite(org, pm.client, pid, v)
    old = token(mail(org, v)[v["id"]])
    moved = edit_vendor(org.client, v["id"], contacts=[{**v["contacts"][0], "is_primary": False}, contact(is_primary=True)]).json()
    inv = package(org, pm.client, pid)["invitations"][0]["id"]
    again = api.post(url(org, f"/{pid}/invitations/{inv}/resend"), headers=headers(pm.client))
    assert again.status_code == 200, again.text
    new = token(mail(org, moved)[v["id"]])                               # to the new primary contact
    assert visit(old).status_code == 404 and visit(new).status_code == 200
    assert api.post(url(org, f"/{pid}/invitations/{uuid.uuid4()}/resend"), headers=headers(pm.client)).status_code == 404


def test_closed_and_cancelled(service, org, pm, lines):
    pid = ready(org, pm.client, lines)
    upload(org, pm.client, pid)
    v = vendor(org)
    invite(org, pm.client, pid, v)
    link = token(mail(org, v)[v["id"]])
    file_id = visit(link).json()["files"][0]["id"]
    service.table("bid_packages").update({"deadline": soon(-1)}).eq("id", pid).execute()
    assert package(org, pm.client, pid)["status"] == "closed"
    closed = visit(link).json()
    assert closed["status"] == "closed" and "scope" not in closed and "files" not in closed
    assert api.post(f"/vendor-bids/files/{file_id}", json={"token": link}).status_code == 404
    assert invite(org, pm.client, pid, vendor(org)).status_code == 422
    inv = package(org, pm.client, pid)["invitations"][0]["id"]
    assert api.post(url(org, f"/{pid}/invitations/{inv}/resend"), headers=headers(pm.client)).status_code == 409
    # A new deadline opens it again.
    assert api.put(url(org, f"/{pid}/deadline"), headers=headers(pm.client), json={"deadline": soon()}).status_code == 200
    assert visit(link).json()["status"] == "open"

    mail(org, v)
    assert api.post(url(org, f"/{pid}/cancel"), headers=headers(pm.client)).status_code == 200
    assert "cancelled" in mail(org, v)[v["id"]].subject.lower()
    assert visit(link).json()["status"] == "cancelled" and "scope" not in visit(link).json()
    assert api.post(url(org, f"/{pid}/cancel"), headers=headers(pm.client)).status_code == 409
    assert api.put(url(org, f"/{pid}/deadline"), headers=headers(pm.client), json={"deadline": soon()}).status_code == 409


def test_who_runs_bidding(service, org, pm, lines):
    engineer = team_member(service, org, "site_engineer")
    buyer = add_member(service, org.org_id, "procurement_manager")       # sees all projects, manages vendors
    outsider = add_member(service, org.org_id, "project_manager")
    other = _make_tenant(service, "bk")
    pid = ready(org, buyer.client, lines)
    upload(org, buyer.client, pid)
    file_id = package(org, buyer.client, pid)["files"][0]["id"]
    v = vendor(org)
    assert listing(org, engineer.client)["can_edit"] is False and listing(org, buyer.client)["can_edit"] is True
    assert api.get(url(org, f"/{pid}/files/{file_id}/link"), headers=headers(engineer.client)).status_code == 200
    inv = str(uuid.uuid4())
    for client, code in ((engineer.client, 403), (outsider.client, 404), (other.client, 404)):
        h = headers(client)
        assert create(org, client).status_code == code
        assert patch(org, client, pid, name="X").status_code == code
        assert upload(org, client, pid).status_code == code
        assert invite(org, client, pid, v).status_code == code
        assert api.post(url(org, f"/{pid}/invitations/{inv}/resend"), headers=h).status_code == code
        assert api.put(url(org, f"/{pid}/deadline"), headers=h, json={"deadline": soon()}).status_code == code
        assert api.post(url(org, f"/{pid}/cancel"), headers=h).status_code == code
        assert api.delete(url(org, f"/{pid}/files/{file_id}"), headers=h).status_code == code
        assert api.delete(url(org, f"/{pid}"), headers=h).status_code == code
        if code == 404:
            assert api.get(url(org), headers=h).status_code == 404
            assert api.get(url(org, f"/{pid}/files/{file_id}/link"), headers=h).status_code == 404
            for table in ("bid_packages", "bid_package_lines", "bid_package_files", "bid_invitations"):
                assert client.table(table).select("organization_id").eq("organization_id", org.org_id).execute().data == []
    assert len(engineer.client.table("bid_packages").select("id").execute().data) == 1
    theirs = vendor(other)
    assert invite(org, buyer.client, pid, theirs).status_code == 404
    assert invite(org, buyer.client, pid, v).status_code == 201


def test_no_automatic_bid_reminders(service, org, pm, lines):
    pid = ready(org, pm.client, lines)
    v = vendor(org)
    invite(org, pm.client, pid, v)
    service.table("bid_packages").update({"deadline": soon(1)}).eq("id", pid).execute()
    service.rpc("fn_enqueue_reminders", {}).execute()
    assert service.table("reminders").select("id").eq("organization_id", org.org_id).eq("kind", "bid_deadline").execute().data == []
