"""The Bids page across projects, and a vendor's bids."""
import json

from fastapi.testclient import TestClient

from test_bid_awards import award, opened
from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import create, invite, lines, mail, org, pm, ready, token, vendor  # noqa: F401
from test_budgets import decide
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def board(client):
    response = api.get("/bids", headers=headers(client))
    assert response.status_code == 200, response.text
    return response.json()


def history(client, vendor_id):
    return api.get(f"/vendors/{vendor_id}/bids", headers=headers(client))


def test_the_board_lists_packages_on_projects_you_see(service, org, pm, lines, sent):
    pid, (v, w), links = sent
    draft = create(org, pm.client, name="Later").json()["id"]
    assert submit(links[0], {lines[0]["id"]: 900}).status_code == 200
    rows = {r["id"]: r for r in board(pm.client)}
    assert set(rows) == {pid, draft}
    row = rows[pid]
    assert (row["project_id"], row["status"], row["invited"], row["bids_received"]) == (org.project_id, "open", 2, 1)
    assert row["project_name"] and row["name"] and row["budget"] == 1500 and row["award"] is None
    assert rows[draft]["status"] == "draft" and rows[draft]["deadline"] is None
    assert "900" not in json.dumps(rows)                                    # sealed
    outsider = add_member(service, org.org_id, "project_manager")          # not on the project
    assert board(outsider.client) == []
    assert all(r["id"] in rows for r in board(org.client))                 # the admin sees every project


def test_the_board_shows_the_award(service, org, pm, lines, sent):
    pid, (v, w), (high, low) = opened(service, org, pm, lines, sent)
    decide(org, award(org, pm.client, pid, low["id"]).json()["run_id"])
    row = next(r for r in board(pm.client) if r["id"] == pid)
    assert row["status"] == "awarded" and (row["award"]["vendor_name"], row["award"]["amount"]) == (w["company_name"], 1100)


def test_a_vendors_bids(service, org, pm, lines, sent):
    pid, (v, w), (high, low) = opened(service, org, pm, lines, sent)
    decide(org, award(org, pm.client, pid, low["id"]).json()["run_id"])
    seen = history(pm.client, w["id"])
    assert seen.status_code == 200, seen.text
    [row] = seen.json()
    assert (row["package_id"], row["project_id"], row["status"], row["won"]) == (pid, org.project_id, "awarded", True)
    assert row["submitted_at"] and row["package_name"] and row["project_name"]
    assert history(pm.client, v["id"]).json()[0]["won"] is False
    outsider = add_member(service, org.org_id, "project_manager")
    assert history(outsider.client, w["id"]).json() == []                  # only projects you see
    assert history(pm.client, "00000000-0000-0000-0000-000000000000").status_code == 404   # not this company's vendor
