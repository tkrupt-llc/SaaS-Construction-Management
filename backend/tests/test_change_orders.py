"""Task 8.12: change orders on signed contracts, decided through the Change order approval.
Approved: the contract amount, its lines (committed cost) and its end date change.
Rejected or withdrawn: nothing changes. The original amount stays as it was."""
from fastapi.testclient import TestClient

from test_approval_details import subject
from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import lines, mail, org, pm, token, vendor  # noqa: F401
from test_budgets import decide
from test_contracts import attach, awarded, committed, create, curl, detail, edit, sign, void
from test_project_cost_codes_api import team_member
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)


def signed(service, org, pm, lines, sent):
    """A signed contract: 900 + 600 = 1,500, ending 2027-03-31."""
    pid, _ = awarded(service, org, pm, lines, sent)
    c = create(org, pm.client, pid).json()
    assert edit(org, pm.client, c["id"], end_date="2027-03-31").status_code == 200
    assert attach(org, pm.client, c["id"]).status_code == 201
    assert sign(org, pm.client, c["id"]).status_code == 200
    return c


def ask(org, client, contract_id, changes, **body):
    return api.post(curl(org, f"/{contract_id}/change-orders"), headers=headers(client),
                    json={"title": "Extra circuits", "description": "Owner added two rooms",
                          "lines": [{"line_id": k, "amount": v} for k, v in changes.items()], **body})


def test_an_approved_change_order(service, org, pm, lines, sent):
    big, small = lines
    c = signed(service, org, pm, lines, sent)
    made = ask(org, pm.client, c["id"], {big["id"]: 250, small["id"]: -100}, schedule_days=10)
    assert made.status_code == 201, made.text
    run = made.json()["run_id"]

    seen = detail(org, pm.client, c["id"])
    co = seen["change_orders"][0]
    assert (co["status"], co["amount"], co["schedule_days"], co["run_id"]) == ("submitted", 150, 10, run)
    assert co["code"] and {x["line_id"]: x["amount"] for x in co["lines"]} == {big["id"]: 250, small["id"]: -100}
    assert seen["amount"] == 1500 and committed(org, pm.client) == {big["id"]: 900, small["id"]: 600}  # pending: not yet

    shown = subject(org.client, run)["change_order"]
    assert (shown["contract_number"], shown["amount"], shown["contract_amount"], shown["after"]) == \
        (c["contract_number"], 150, 1500, 1650)
    assert sorted((x["on_contract"], x["change"], x["after"]) for x in shown["lines"]) == [(600, -100, 500), (900, 250, 1150)]
    assert void(org, pm.client, c["id"]).status_code == 409                       # not under a pending change

    decide(org, run)
    after = detail(org, pm.client, c["id"])
    assert (after["amount"], after["original_amount"], after["end_date"]) == (1650, 1500, "2027-04-10")
    assert after["change_orders"][0]["status"] == "approved"
    assert {x["line_id"]: x["amount"] for x in after["lines"]} == {big["id"]: 1150, small["id"]: 500}
    assert committed(org, pm.client) == {big["id"]: 1150, small["id"]: 500}
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", c["id"])
               .order("created_at").execute().data]
    assert {"contract.change_order_requested", "contract.change_order_approved"} <= set(actions)
    listed = api.get(curl(org), headers=headers(pm.client)).json()
    assert listed[0]["amount"] == 1650


def test_rejected_and_withdrawn_change_nothing(service, org, pm, lines, sent):
    big, small = lines
    c = signed(service, org, pm, lines, sent)
    first = ask(org, pm.client, c["id"], {big["id"]: 100}).json()["run_id"]
    decide(org, first, "rejected")
    second = ask(org, pm.client, c["id"], {}, title="Two more weeks", schedule_days=14).json()["run_id"]
    withdrawn = api.post(f"/approvals/requests/{second}/cancel", headers=headers(pm.client), json={"notes": "Not needed"})
    assert withdrawn.status_code == 200, withdrawn.text
    seen = detail(org, pm.client, c["id"])
    assert [x["status"] for x in seen["change_orders"]] == ["cancelled", "rejected"]
    assert (seen["amount"], seen["end_date"]) == (1500, "2027-03-31")
    assert committed(org, pm.client) == {big["id"]: 900, small["id"]: 600}


def test_change_orders_are_checked(service, org, pm, lines, sent):
    big, small = lines
    pid, _ = awarded(service, org, pm, lines, sent)
    draft = create(org, pm.client, pid).json()
    assert ask(org, pm.client, draft["id"], {big["id"]: 100}).status_code == 409      # a draft changes directly
    assert attach(org, pm.client, draft["id"]).status_code == 201
    assert sign(org, pm.client, draft["id"]).status_code == 200
    c = draft
    assert ask(org, pm.client, c["id"], {}).status_code == 422                         # changes nothing
    assert ask(org, pm.client, c["id"], {big["id"]: 0}).status_code == 422
    assert ask(org, pm.client, c["id"], {small["id"]: -601}).status_code == 422        # below zero on the line
    assert ask(org, pm.client, c["id"], {big["id"]: 10}, title=" ").status_code == 422
    assert ask(org, pm.client, c["id"], {"00000000-0000-0000-0000-000000000000": 10}).status_code == 422
    engineer = team_member(service, org, "site_engineer")
    assert ask(org, engineer.client, c["id"], {big["id"]: 10}).status_code == 403
    assert len(detail(org, engineer.client, c["id"])["change_orders"]) == 0           # the team reads them
