"""Task 7.8: named snapshots of an approved budget, to compare with it later."""
import uuid

from fastapi.testclient import TestClient

from test_budget_changes import approved, ask, budget
from test_budgets import add_lines, code_ids, decide, org, pm, start, url  # noqa: F401
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def take(org, client, name="Lender submission"):
    return api.post(url(org, "/snapshots"), headers=headers(client), json={"name": name})


def test_a_snapshot_keeps_the_budget_as_it_was(service, org, pm):
    big, small = approved(org, pm)
    made = take(org, pm.client)
    assert made.status_code == 201, made.text
    listed = made.json()
    assert len(listed) == 1 and listed[0]["name"] == "Lender submission" and listed[0]["created_by_name"]
    assert "lines" not in listed[0] and listed[0]["totals"]["budget"] == 1500

    # The budget moves on; the snapshot does not.
    change = ask(org, pm.client, funding="additional", to_line_id=big["id"], amount=300).json()[0]
    decide(org, change["run_id"])
    assert budget(org, pm.client)["totals"]["budget"] == 1800
    shown = api.get(url(org, f"/snapshots/{listed[0]['id']}"), headers=headers(pm.client)).json()
    assert shown["totals"]["budget"] == 1500
    then = {line["id"]: line for line in shown["lines"]}
    assert then[big["id"]]["revised_amount"] == 1000 and then[small["id"]]["revised_amount"] == 500

    take(org, pm.client, "After change 1")
    names = [s["name"] for s in api.get(url(org, "/snapshots"), headers=headers(pm.client)).json()]
    assert names == ["After change 1", "Lender submission"]            # newest first
    # Snapshots are never changed or removed.
    try:
        service.table("budget_snapshots").delete().eq("id", listed[0]["id"]).execute()
        raise AssertionError("a snapshot was deleted")
    except Exception as exc:
        assert "append-only" in str(exc)


def test_only_an_approved_budget_and_a_name(org, pm):
    assert take(org, pm.client).status_code == 409                     # no budget yet
    start(org, pm.client)
    add_lines(org, pm.client, [{"cost_code_id": code_ids(org)[0], "original_amount": 10}])
    assert take(org, pm.client).status_code == 409                     # a draft


def test_access(service, org, pm):
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    approved(org, pm)
    snapshot = take(org, pm.client).json()[0]
    assert take(org, pm.client, " ").status_code == 422
    assert take(org, engineer.client).status_code == 403
    assert take(org, outsider.client).status_code == 404
    assert len(api.get(url(org, "/snapshots"), headers=headers(engineer.client)).json()) == 1
    assert api.get(url(org, f"/snapshots/{snapshot['id']}"), headers=headers(engineer.client)).status_code == 200
    assert api.get(url(org, "/snapshots"), headers=headers(outsider.client)).status_code == 404
    assert api.get(url(org, f"/snapshots/{uuid.uuid4()}"), headers=headers(pm.client)).status_code == 404
    assert len(engineer.client.table("budget_snapshots").select("id").execute().data) == 1
    assert outsider.client.table("budget_snapshots").select("id").execute().data == []
