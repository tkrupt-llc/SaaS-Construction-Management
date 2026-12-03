"""Tasks 8.10 (small) and 8.11, option A: a contract made from an approved award.

Draft → Signed → Void. A signed contract's lines are committed cost on the budget;
drafts and voided contracts don't count."""
from fastapi.testclient import TestClient

from test_bid_awards import award, opened
from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import PDF, invite, lines, mail, org, package, pm, ready, token, vendor  # noqa: F401
from test_budgets import decide
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


def curl(org, rest=""):
    return f"/projects/{org.project_id}/contracts{rest}"


def create(org, client, package_id, kind="subcontract"):
    return api.post(curl(org), headers=headers(client), json={"package_id": package_id, "contract_type": kind})


def detail(org, client, contract_id):
    found = api.get(curl(org, f"/{contract_id}"), headers=headers(client))
    assert found.status_code == 200, found.text
    return found.json()


def edit(org, client, contract_id, **body):
    return api.patch(curl(org, f"/{contract_id}"), headers=headers(client), json=body)


def attach(org, client, contract_id, name="signed.pdf"):
    return api.post(curl(org, f"/{contract_id}/files"), headers=headers(client),
                    files={"file": (name, PDF, "application/octet-stream")})


def sign(org, client, contract_id, signed_on="2026-11-30"):
    return api.post(curl(org, f"/{contract_id}/sign"), headers=headers(client), json={"signed_on": signed_on})


def void(org, client, contract_id, reason="Vendor withdrew"):
    return api.post(curl(org, f"/{contract_id}/void"), headers=headers(client), json={"reason": reason})


def committed(org, client) -> dict:
    lines = api.get(f"/projects/{org.project_id}/budget", headers=headers(client)).json()["lines"]
    return {x["id"]: x["committed_cost"] for x in lines}


def awarded(service, org, pm, lines, sent):
    """The package awarded to the complete bid: 900 + 600."""
    pid, (v, w), (high, _) = opened(service, org, pm, lines, sent)
    made = award(org, pm.client, pid, high["id"], reason="Complete")
    assert made.status_code == 201, made.text
    decide(org, made.json()["run_id"])
    return pid, v


def test_a_contract_from_the_award(service, org, pm, lines, sent):
    big, small = lines
    pid, v = awarded(service, org, pm, lines, sent)
    made = create(org, pm.client, pid)
    assert made.status_code == 201, made.text
    c = made.json()
    assert c["contract_number"] and c["status"] == "draft" and c["contract_type"] == "subcontract"
    assert (c["vendor_name"], c["amount"], c["title"], c["scope"]) == (v["company_name"], 1500, package(org, pm.client, pid)["name"], "Wire the tower")
    assert (c["retention_rate"], c["payment_terms_days"], c["currency"]) == (10, 30, "USD")
    assert {x["line_id"]: (x["amount"], x["budget"]) for x in c["lines"]} == {big["id"]: (900, 1000), small["id"]: (600, 500)}
    assert c["package_id"] == pid and c["can_edit"] is True
    assert create(org, pm.client, pid).status_code == 409                       # one live contract per award
    assert committed(org, pm.client) == {big["id"]: 0, small["id"]: 0}          # a draft doesn't count

    listed = api.get(curl(org), headers=headers(pm.client)).json()
    assert [(x["id"], x["status"], x["package_id"], x["amount"]) for x in listed] == [(c["id"], "draft", pid, 1500)]

    # Terms and lines change while it's a draft.
    changed = edit(org, pm.client, c["id"], contract_type="purchase_order", retention_rate=5, payment_terms_days=45,
                   start_date="2026-12-01", end_date="2027-03-31", scope="Wire floors 1-4",
                   lines=[{"line_id": big["id"], "amount": 1000}, {"line_id": small["id"], "amount": 500}])
    assert changed.status_code == 200, changed.text
    c = changed.json()
    assert (c["contract_type"], c["retention_rate"], c["payment_terms_days"], c["start_date"], c["scope"]) == \
        ("purchase_order", 5, 45, "2026-12-01", "Wire floors 1-4")
    over = [{"line_id": big["id"], "amount": 1100}, {"line_id": small["id"], "amount": 500}]
    assert edit(org, pm.client, c["id"], lines=over).status_code == 422          # more than the amount
    assert edit(org, pm.client, c["id"], end_date="2026-11-01").status_code == 422  # ends before it starts

    # Signing needs the signed copy and lines that add up.
    assert sign(org, pm.client, c["id"]).status_code == 422
    assert attach(org, pm.client, c["id"]).status_code == 201
    assert edit(org, pm.client, c["id"], lines=[{"line_id": big["id"], "amount": 800},
                                                {"line_id": small["id"], "amount": 500}]).status_code == 200
    assert sign(org, pm.client, c["id"]).status_code == 422
    assert edit(org, pm.client, c["id"], lines=[{"line_id": big["id"], "amount": 1000},
                                                {"line_id": small["id"], "amount": 500}]).status_code == 200
    signed = sign(org, pm.client, c["id"])
    assert signed.status_code == 200, signed.text
    c = signed.json()
    assert c["status"] == "executed" and c["signed_at"].startswith("2026-11-30") and len(c["files"]) == 1
    assert committed(org, pm.client) == {big["id"]: 1000, small["id"]: 500}
    assert edit(org, pm.client, c["id"], retention_rate=7).status_code == 409     # frozen once signed
    link = api.get(curl(org, f"/{c['id']}/files/{c['files'][0]['id']}/link"), headers=headers(pm.client))
    assert link.status_code == 200 and link.json()["url"]
    assert api.delete(curl(org, f"/{c['id']}/files/{c['files'][0]['id']}"), headers=headers(pm.client)).status_code == 409

    # Void: no longer committed, and the award can have a new contract.
    assert void(org, pm.client, c["id"], reason=" ").status_code == 422
    assert void(org, pm.client, c["id"]).status_code == 200
    assert detail(org, pm.client, c["id"])["status"] == "terminated"
    assert committed(org, pm.client) == {big["id"]: 0, small["id"]: 0}
    assert create(org, pm.client, pid, "purchase_order").status_code == 201
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", c["id"])
               .order("created_at").execute().data]
    assert {"contract.created", "contract.signed", "contract.voided"} <= set(actions)


def test_a_total_priced_package_is_split_by_budget(service, org, pm, lines):
    big, small = lines
    pid = ready(org, pm.client, lines, pricing="total")
    v = vendor(org)
    assert invite(org, pm.client, pid, v).status_code == 201
    assert submit(token(mail(org, v)[v["id"]]), {}, total="2500.75").status_code == 200
    close(service, pid)
    assert open_bids(org, pm.client, pid).status_code == 200
    bid = compare(org, pm.client, pid).json()["bids"][0]
    decide(org, award(org, pm.client, pid, bid["id"]).json()["run_id"])
    c = create(org, pm.client, pid).json()
    assert {x["line_id"]: x["amount"] for x in c["lines"]} == {big["id"]: 1667.17, small["id"]: 833.58}


def test_who_works_on_contracts_and_the_company_defaults(service, org, pm, lines, sent):
    pid, _ = awarded(service, org, pm, lines, sent)
    assert create(org, pm.client, "00000000-0000-0000-0000-000000000000").status_code == 404
    engineer = team_member(service, org, "site_engineer")
    assert create(org, engineer.client, pid).status_code == 403
    outsider = add_member(service, org.org_id, "project_manager")
    assert api.get(curl(org), headers=headers(outsider.client)).status_code == 404

    assert api.put("/organizations/contract-defaults", headers=headers(pm.client),
                   json={"retention_rate": 5, "payment_terms_days": 45}).status_code == 403
    saved = api.put("/organizations/contract-defaults", headers=headers(org.client),
                    json={"retention_rate": 5, "payment_terms_days": 45})
    assert saved.status_code == 200 and saved.json() == {"retention_rate": 5, "payment_terms_days": 45,
                                                         "reminder_days": 3, "expire_days": 120,
                                                         "warranty_months": 12, "delay_penalty_per_day": 0}
    terms = api.put("/organizations/contract-defaults", headers=headers(org.client),
                    json={"retention_rate": 5, "payment_terms_days": 45, "warranty_months": 24, "delay_penalty_per_day": 150})
    assert (terms.json()["warranty_months"], terms.json()["delay_penalty_per_day"]) == (24, 150)
    assert api.put("/organizations/contract-defaults", headers=headers(org.client),
                   json={"retention_rate": 5, "payment_terms_days": 45, "warranty_months": 121}).status_code == 422
    timing = api.put("/organizations/contract-defaults", headers=headers(org.client),
                     json={"retention_rate": 5, "payment_terms_days": 45, "reminder_days": 0, "expire_days": 30})
    assert (timing.json()["reminder_days"], timing.json()["expire_days"]) == (0, 30)
    assert (timing.json()["warranty_months"], timing.json()["delay_penalty_per_day"]) == (24, 150)   # left out: kept
    assert api.put("/organizations/contract-defaults", headers=headers(org.client),
                   json={"retention_rate": 5, "payment_terms_days": 45, "expire_days": 0}).status_code == 422
    assert api.put("/organizations/contract-defaults", headers=headers(org.client),
                   json={"retention_rate": 101, "payment_terms_days": 45}).status_code == 422
    assert api.get("/organizations/contract-defaults", headers=headers(pm.client)).json()["retention_rate"] == 5
    c = create(org, pm.client, pid).json()
    assert (c["retention_rate"], c["payment_terms_days"]) == (5, 45)
    assert (c["warranty_months"], c["delay_penalty_per_day"]) == (24, 150)                # the company defaults
    assert edit(org, pm.client, c["id"], warranty_months=18, delay_penalty_per_day=0).status_code == 200
    assert (detail(org, pm.client, c["id"])["warranty_months"], detail(org, pm.client, c["id"])["delay_penalty_per_day"]) == (18, 0)
    assert edit(org, pm.client, c["id"], warranty_months=None).status_code == 422
    seen = detail(org, engineer.client, c["id"])                                 # the team reads
    assert seen["can_edit"] is False
    assert edit(org, engineer.client, c["id"], retention_rate=1).status_code == 403
