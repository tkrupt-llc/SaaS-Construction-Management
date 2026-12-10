"""Milestone sign-off: the vendor sends photos, the team approves or rejects, and approved work can be billed."""
from fastapi.testclient import TestClient

from test_contract_milestones import add, done, signed
from test_contract_vendor_link import contract_mail, link_token, see
from test_contracts import curl, detail
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from conftest import _make_tenant
from test_dashboards import open_items
from test_email import FakeProvider
from test_project_cost_codes_api import team_member
from test_roles_permissions import headers

from app.email.worker import process_due
from app.main import app

api = TestClient(app)
PNG = ("slab.png", b"\x89PNG\r\n\x1a\n photo", "image/png")
JPG = ("wall.jpg", b"\xff\xd8\xff photo", "image/jpeg")


def ask(token, mid, files=(PNG,), note=""):
    return api.post(f"/vendor-contracts/milestones/{mid}/request", data={"token": token, "note": note},
                    files=[("files", f) for f in files])


def reject(org, client, cid, mid, reason="Grout the corner"):
    return api.put(curl(org, f"/{cid}/milestones/{mid}/reject"), headers=headers(client), json={"reason": reason})


def photos(org, client, cid, mid):
    return api.get(curl(org, f"/{cid}/milestones/{mid}/photos"), headers=headers(client))


def mails(org):
    provider = FakeProvider()
    process_due(provider, limit=100, organization_id=org.org_id)
    return provider.sent


def ready(service, org, pm, lines, sent):
    big, _ = lines
    c, v = signed(service, org, pm, lines, sent)
    token = link_token(contract_mail(org, v))
    mid = add(org, pm.client, c["id"], big["id"]).json()["milestones"][0]["id"]
    return c["id"], mid, token, v


def test_rejected_then_fixed_then_approved(service, org, pm, lines, sent):
    cid, mid, token, v = ready(service, org, pm, lines, sent)
    got = ask(token, mid, (PNG, JPG), "Slab poured")
    assert got.status_code == 201, got.text
    m = got.json()["milestones"][0]
    assert m["requested_at"] and m["photos"] == 2 and m["request_note"] == "Slab poured"
    assert ask(token, mid).status_code == 409                                  # already waiting
    assert any("Sign-off requested" in x.subject for x in mails(org))
    item = next(i for i in open_items(org, pm.client)["items"] if i["kind"] == "milestone")
    assert item["id"] == mid and item["contract_id"] == cid
    body = {"line_id": lines[0]["id"], "name": "Changed", "amount": 10}
    assert api.put(curl(org, f"/{cid}/milestones/{mid}"), headers=headers(pm.client), json=body).status_code == 409
    assert api.delete(curl(org, f"/{cid}/milestones/{mid}"), headers=headers(pm.client)).status_code == 409
    shown = photos(org, pm.client, cid, mid).json()
    assert {p["file_name"] for p in shown} == {"slab.png", "wall.jpg"} and all(p["url"] for p in shown)

    assert reject(org, pm.client, cid, mid, "  ").status_code == 422
    assert reject(org, pm.client, cid, mid).status_code == 200
    assert reject(org, pm.client, cid, mid).status_code == 409                 # nothing waits any more
    assert all(i["kind"] != "milestone" for i in open_items(org, pm.client)["items"])
    seen = see(token).json()["milestones"][0]
    assert seen["rejection_reason"] == "Grout the corner" and seen["requested_at"] is None
    told = [x for x in mails(org) if x.to == v["contacts"][0]["email"]]
    assert any("needs changes" in x.subject and "Grout the corner" in x.text for x in told)

    again = ask(token, mid, (JPG,)).json()["milestones"][0]
    assert again["photos"] == 3 and again["rejection_reason"] is None
    assert done(org, pm.client, cid, mid).status_code == 200
    d = detail(org, pm.client, cid)
    assert d["billable"][lines[0]["id"]] == 400 and d["milestones"][0]["requested_at"] is None
    assert any("approved" in x.subject for x in mails(org) if x.to == v["contacts"][0]["email"])
    assert ask(token, mid).status_code == 409                                  # already signed off
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", cid).execute().data]
    assert {"contract.milestone_requested", "contract.milestone_rejected", "contract.milestone_done"} <= set(actions)


def test_marking_done_without_a_request_sends_no_email(service, org, pm, lines, sent):
    cid, mid, _, v = ready(service, org, pm, lines, sent)
    mails(org)
    assert done(org, pm.client, cid, mid).status_code == 200
    assert mails(org) == []


def test_who_and_what_is_refused(service, org, pm, lines, sent):
    cid, mid, token, _ = ready(service, org, pm, lines, sent)
    assert ask("x" * 40, mid).status_code == 404
    assert ask(token, "00000000-0000-0000-0000-000000000000").status_code == 404
    assert ask(token, mid, (("a.txt", b"hello", "text/plain"),)).status_code == 422
    assert ask(token, mid, ()).status_code == 422
    assert ask(token, mid, [PNG] * 11).status_code == 422
    assert see(token).json()["milestones"][0]["photos"] == 0                   # nothing was kept
    assert ask(token, mid).status_code == 201
    engineer = team_member(service, org, "site_engineer")
    assert reject(org, engineer.client, cid, mid).status_code == 403
    assert done(org, engineer.client, cid, mid).status_code == 403
    assert photos(org, engineer.client, cid, mid).status_code == 200           # sees the project, so sees the photos
    other = _make_tenant(service, "ms")
    assert photos(org, other.client, cid, mid).status_code == 404
    assert reject(org, other.client, cid, mid).status_code == 404
