"""The budget by bid package: budget, award, contract, committed and remaining per package,
and the lines in no package."""
from fastapi.testclient import TestClient

from test_bid_awards import award, opened
from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import create, lines, mail, org, pm, token, url, vendor  # noqa: F401
from test_budgets import decide
from test_change_orders import ask
from test_contracts import attach, create as make_contract, sign
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def by_package(org, client):
    found = api.get(f"/projects/{org.project_id}/budget/by-package", headers=headers(client))
    assert found.status_code == 200, found.text
    return found.json()


def test_the_budget_by_package(service, org, pm, lines, sent):
    big, small = lines
    pid, v, (high, _) = opened(service, org, pm, lines, sent)
    seen = {p["id"]: p for p in by_package(org, pm.client)["packages"]}[pid]
    assert (seen["lines"], seen["budget"], seen["award"], seen["contract"], seen["committed"], seen["remaining"]) == \
        (2, 1500, None, None, 0, 1500)

    decide(org, award(org, pm.client, pid, high["id"], reason="Complete").json()["run_id"])
    c = make_contract(org, pm.client, pid).json()
    seen = {p["id"]: p for p in by_package(org, pm.client)["packages"]}[pid]
    assert seen["award"]["amount"] == 1500 and seen["contract"]["status"] == "draft" and seen["committed"] == 0

    assert attach(org, pm.client, c["id"]).status_code == 201
    assert sign(org, pm.client, c["id"]).status_code == 200
    ask(org, pm.client, c["id"], {big["id"]: 200})                          # in approval
    seen = {p["id"]: p for p in by_package(org, pm.client)["packages"]}[pid]
    assert (seen["committed"], seen["remaining"], seen["pending_changes"]) == (1500, 0, 200)

    assert create(org, pm.client, name="Unused").status_code == 201        # a package with no lines
    data = by_package(org, pm.client)
    assert data["unpackaged"]["lines"] == 0                                 # both lines are in the package
    assert any(p["name"] == "Unused" and p["budget"] == 0 for p in data["packages"])
    outsider = add_member(service, org.org_id, "project_manager")
    assert api.get(f"/projects/{org.project_id}/budget/by-package", headers=headers(outsider.client)).status_code == 404
