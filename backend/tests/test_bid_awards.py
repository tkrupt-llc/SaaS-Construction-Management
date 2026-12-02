"""Task 8.9 with the small 8.10 (option B): award an opened bid through approval, then tell the vendors."""
import json

from fastapi.testclient import TestClient

from test_approval_details import subject
from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import invite, lines, mail, org, package, pm, ready, token, url, vendor  # noqa: F401
from test_budgets import decide
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def award(org, client, pid, bid_id, **body):
    return api.post(url(org, f"/{pid}/award"), headers=headers(client), json={"bid_id": bid_id, **body})


def opened(service, org, pm, lines, sent):
    """Two bids, opened: the higher complete one first, then the lower incomplete one."""
    pid, vendors, links = sent
    big, small = lines
    assert submit(links[0], {big["id"]: 900, small["id"]: 600}, exclusions="Lifts").status_code == 200
    assert submit(links[1], {big["id"]: 1100}).status_code == 200
    close(service, pid)
    assert open_bids(org, pm.client, pid).status_code == 200
    bids = {b["vendor_id"]: b for b in compare(org, pm.client, pid).json()["bids"]}
    return pid, vendors, [bids[v["id"]] for v in vendors]


def test_awarding_through_approval(service, org, pm, lines, sent):
    pid, (v, w), (high, low) = opened(service, org, pm, lines, sent)
    mail(org, v, w)                                                       # clear the receipts
    assert award(org, pm.client, pid, high["id"]).status_code == 422      # not the lowest: say why
    made = award(org, pm.client, pid, high["id"], reason="  Prices every line  ")
    assert made.status_code == 201, made.text
    run = made.json()["run_id"]

    p = package(org, pm.client, pid)
    assert p["status"] == "evaluating"
    assert (p["award"]["status"], p["award"]["vendor_name"], p["award"]["amount"], p["award"]["run_id"]) == \
        ("in_review", v["company_name"], 1500, run)
    assert compare(org, pm.client, pid).json()["award"]["status"] == "in_review"
    assert award(org, pm.client, pid, low["id"]).status_code == 409       # one at a time
    assert api.post(url(org, f"/{pid}/cancel"), headers=headers(pm.client)).status_code == 409

    seen = subject(org.client, run)["award"]
    assert (seen["package_name"], seen["vendor_name"], seen["amount"], seen["budget"]) == (p["name"], v["company_name"], 1500, 1500)
    assert seen["reason"] == "Prices every line" and seen["exclusions"] == "Lifts" and seen["pricing"] == "lines"
    assert seen["includes_tax"] is True and seen["notify_others"] is True
    assert sorted((x["budget"], x["price"]) for x in seen["lines"]) == [(500, 600), (1000, 900)]
    assert seen["others"] == [{"vendor_name": w["company_name"], "total": 1100, "includes_tax": True, "complete": False}]
    assert all(m is None for m in mail(org, v, w).values())               # nobody is told before approval

    decide(org, run)
    p = package(org, pm.client, pid)
    assert p["status"] == "awarded" and p["award"]["status"] == "awarded" and p["award"]["awarded_at"]
    sent_mail = mail(org, v, w)
    assert "awarded" in sent_mail[v["id"]].subject.lower() and "1,500" in sent_mail[v["id"]].text
    lost = sent_mail[w["id"]]
    assert "not selected" in lost.text.lower() and v["company_name"] not in lost.text and "1,500" not in lost.text
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", pid)
               .order("created_at").execute().data]
    assert actions[-2:] == ["bid.award_requested", "bid.awarded"]
    assert api.post(url(org, f"/{pid}/cancel"), headers=headers(pm.client)).status_code == 409
    assert award(org, pm.client, pid, low["id"]).status_code == 409


def test_a_rejected_award_can_be_asked_again(service, org, pm, lines, sent):
    pid, (v, w), (high, low) = opened(service, org, pm, lines, sent)
    mail(org, v, w)
    first = award(org, pm.client, pid, high["id"], reason="Complete").json()["run_id"]
    decide(org, first, "rejected")
    p = package(org, pm.client, pid)
    assert p["status"] == "evaluating" and p["award"]["status"] == "rejected"
    second = award(org, pm.client, pid, low["id"], notify_others=False)       # the lowest needs no reason
    assert second.status_code == 201, second.text
    withdrawn = api.post(f"/approvals/requests/{second.json()['run_id']}/cancel", headers=headers(pm.client), json={"notes": "No"})
    assert withdrawn.status_code == 200, withdrawn.text
    assert package(org, pm.client, pid)["award"]["status"] == "withdrawn"
    third = award(org, pm.client, pid, low["id"], notify_others=False).json()["run_id"]
    decide(org, third)
    assert package(org, pm.client, pid)["status"] == "awarded"
    sent_mail = mail(org, v, w)
    assert sent_mail[v["id"]] is None and "awarded" in sent_mail[w["id"]].subject.lower()   # nobody else told


def test_awards_are_checked(service, org, pm, lines, sent):
    pid, (v, w), links = sent
    big, _ = lines
    assert submit(links[0], {big["id"]: 900}).status_code == 200
    first_id = service.table("bid_submissions").select("id").eq("vendor_id", v["id"]).execute().data[0]["id"]
    assert award(org, pm.client, pid, first_id).status_code == 409         # still sealed
    assert submit(links[0], {big["id"]: 800}).status_code == 200            # replaces the first
    close(service, pid)
    assert open_bids(org, pm.client, pid).status_code == 200
    assert award(org, pm.client, pid, first_id).status_code == 404         # an old version
    other = ready(org, pm.client, lines)
    assert award(org, pm.client, other, first_id).status_code == 409       # a draft package
    current = compare(org, pm.client, pid).json()["bids"][0]["id"]
    outsider = add_member(service, org.org_id, "project_manager")      # not on the project
    assert award(org, outsider.client, pid, current).status_code == 404
    assert award(org, pm.client, pid, current, reason="x" * 5001).status_code == 422
    assert award(org, pm.client, pid, current).status_code == 201
    assert "800" not in json.dumps(package(org, pm.client, other))
