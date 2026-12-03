"""Bidding improvements (2026-12-03): vendor questions, addenda and deadline reminders."""
from datetime import datetime, timedelta, timezone

from fastapi.testclient import TestClient

from test_bid_submissions import close, submit, sent  # noqa: F401
from test_bids import PDF, lines, mail, org, pm, ready, token, url, vendor, visit  # noqa: F401
from test_email import FakeProvider
from test_project_cost_codes_api import team_member
from test_roles_permissions import headers

from app.email.worker import process_due
from app.main import app
from app.routers.bids import send_bid_reminders

api = TestClient(app)


def ask(link, question):
    return api.post("/vendor-bids/questions", json={"token": link, "question": question})


def answer(org, client, pid, qid, text):
    return api.post(url(org, f"/{pid}/questions/{qid}/answer"), headers=headers(client), json={"answer": text})


def addendum(org, client, pid, title="Revised drawings", description="", files=()):
    return api.post(url(org, f"/{pid}/addenda"), headers=headers(client), data={"title": title, "description": description},
                    files=[("files", (name, data, "application/octet-stream")) for name, data in files])


def the_package(org, client, pid):
    return next(p for p in api.get(url(org), headers=headers(client)).json()["packages"] if p["id"] == pid)


def send_all(org):
    provider = FakeProvider()
    process_due(provider, limit=100, organization_id=org.org_id)
    return provider.sent


def test_vendors_ask_and_every_vendor_gets_the_answer(service, org, pm, sent):
    pid, (v, w), (a, b) = sent
    assert ask(a, " ").status_code == 422
    asked = ask(a, "Is the conduit included?")
    assert asked.status_code == 200, asked.text
    assert [(q["question"], q["answer"], q["mine"]) for q in asked.json()["questions"]] == [("Is the conduit included?", None, True)]
    assert visit(b).json()["questions"] == []                          # others see it only once answered
    told = [m for m in send_all(org) if m.to == pm.email]
    assert told and "Is the conduit included?" in told[-1].text and v["company_name"] in told[-1].subject

    q = the_package(org, pm.client, pid)["questions"][0]
    assert (q["vendor_name"], q["answer"]) == (v["company_name"], None)
    engineer = team_member(service, org, "site_engineer")
    assert answer(org, engineer.client, pid, q["id"], "Yes").status_code == 403
    done = answer(org, pm.client, pid, q["id"], "Yes, all conduit.")
    assert done.status_code == 200, done.text
    assert answer(org, pm.client, pid, q["id"], "Again").status_code == 409
    messages = mail(org, v, w)
    for vendor_ in (v, w):
        assert "Yes, all conduit." in messages[vendor_["id"]].text and v["company_name"] not in messages[vendor_["id"]].text
    seen = visit(token(messages[w["id"]])).json()["questions"]           # the new link works too
    assert [(x["question"], x["answer"], x["mine"]) for x in seen] == [("Is the conduit included?", "Yes, all conduit.", False)]
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", pid).execute().data]
    assert "bid.question_answered" in actions

    ask(a, "And the fixtures?")
    close(service, pid)
    assert ask(a, "Too late?").status_code == 409
    waiting = [x for x in the_package(org, pm.client, pid)["questions"] if x["answer"] is None][0]
    assert answer(org, pm.client, pid, waiting["id"], "No").status_code == 409


def test_addenda_while_bidding_is_open(service, org, pm, lines, sent):
    draft = ready(org, pm.client, lines)
    assert addendum(org, pm.client, draft).status_code == 409             # only while open
    pid, (v, w), (a, _) = sent
    assert addendum(org, pm.client, pid, title="a\nb").status_code == 422
    assert addendum(org, pm.client, pid, files=[("x.pdf", PDF)] * 6).status_code == 422
    made = addendum(org, pm.client, pid, description="Floors 3-4 changed.", files=[("rev.pdf", PDF)])
    assert made.status_code == 201, made.text
    p = the_package(org, pm.client, pid)
    assert [(x["number"], x["title"], x["description"]) for x in p["addenda"]] == [("ADD-001", "Revised drawings", "Floors 3-4 changed.")]
    assert [(f["file_name"], f["addendum_number"]) for f in p["files"]] == [("rev.pdf", "ADD-001")]
    assert addendum(org, pm.client, pid, title="Site visit moved").status_code == 201
    assert [x["number"] for x in the_package(org, pm.client, pid)["addenda"]] == ["ADD-001", "ADD-002"]

    to_w = [m for m in send_all(org) if m.to == w["contacts"][0]["email"]]
    assert {m.subject.split(":")[0] for m in to_w} == {"ADD-001", "ADD-002"}
    assert any("Site visit moved" in m.text and "Floors" not in m.text for m in to_w)
    seen = visit(a).json()
    assert [x["number"] for x in seen["addenda"]] == ["ADD-001", "ADD-002"]
    file_id = seen["files"][0]["id"]
    assert api.post(f"/vendor-bids/files/{file_id}", json={"token": a}).status_code == 200

    engineer = team_member(service, org, "site_engineer")
    assert addendum(org, engineer.client, pid).status_code == 403
    close(service, pid)
    assert addendum(org, pm.client, pid).status_code == 409


def test_one_reminder_before_the_deadline(service, org, pm, lines, sent):
    pid, (v, w), (a, _) = sent
    assert submit(a, {lines[0]["id"]: 900, lines[1]["id"]: 600}).status_code == 200
    mail(org, v, w)
    assert send_bid_reminders(org.org_id) == 0                           # the deadline is days away
    soon = datetime.now(timezone.utc) + timedelta(hours=30)
    service.table("bid_packages").update({"deadline": soon.isoformat()}).eq("id", pid).execute()
    assert send_bid_reminders(org.org_id) == 0                           # invited less than a day ago
    service.table("bid_invitations").update({"sent_at": (soon - timedelta(days=3)).isoformat()}).eq("bid_package_id", pid).execute()
    assert send_bid_reminders(org.org_id) == 1                           # only the vendor without a bid
    messages = mail(org, v, w)
    assert messages[w["id"]] and "Reminder" in messages[w["id"]].subject and visit(token(messages[w["id"]])).status_code == 200
    assert send_bid_reminders(org.org_id) == 0                           # once
    later = soon + timedelta(hours=10)
    service.table("bid_packages").update({"deadline": later.isoformat()}).eq("id", pid).execute()
    assert send_bid_reminders(org.org_id) == 1                           # a later deadline allows another
    assert [i["reminder_sent_at"] is not None for i in the_package(org, pm.client, pid)["invitations"]].count(True) == 1
