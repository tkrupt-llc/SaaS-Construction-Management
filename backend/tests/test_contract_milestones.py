"""Phase 9, task 2: milestones on a signed contract's lines."""
from fastapi.testclient import TestClient

from test_contract_vendor_link import contract_mail, link_token, see
from test_contracts import attach, awarded, create, curl, detail, sign
from test_bid_submissions import sent  # noqa: F401
from test_bids import lines, org, pm  # noqa: F401
from test_project_cost_codes_api import team_member
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)


def signed(service, org, pm, lines, sent):
    """A signed contract for the complete bid: 900 on the big line, 600 on the small one."""
    pid, v = awarded(service, org, pm, lines, sent)
    c = create(org, pm.client, pid).json()
    attach(org, pm.client, c["id"])
    assert sign(org, pm.client, c["id"]).status_code == 200
    return c, v


def add(org, client, cid, line_id, name="Rough-in", amount=400, **body):
    return api.post(curl(org, f"/{cid}/milestones"), headers=headers(client),
                    json={"line_id": line_id, "name": name, "amount": amount, **body})


def done(org, client, cid, mid, value=True):
    return api.put(curl(org, f"/{cid}/milestones/{mid}/done"), headers=headers(client), json={"done": value})


def test_milestones_decide_what_is_billable(service, org, pm, lines, sent):
    big, small = lines
    pid, v = awarded(service, org, pm, lines, sent)
    draft = create(org, pm.client, pid).json()
    assert add(org, pm.client, draft["id"], big["id"]).status_code == 409        # only on a signed contract
    attach(org, pm.client, draft["id"])
    sign(org, pm.client, draft["id"])
    cid = draft["id"]
    assert detail(org, pm.client, cid)["billable"] == {big["id"]: 900, small["id"]: 600}   # no milestones: the whole line

    first = add(org, pm.client, cid, big["id"], due_date="2027-01-15")
    assert first.status_code == 201, first.text
    assert add(org, pm.client, cid, big["id"], name="Trim", amount=500).status_code == 201
    assert add(org, pm.client, cid, big["id"], name="Extra", amount=1).status_code == 422  # past the line's 900
    assert add(org, pm.client, cid, big["id"], name=" ").status_code == 422
    assert add(org, pm.client, cid, "00000000-0000-0000-0000-000000000000").status_code == 422
    c = detail(org, pm.client, cid)
    rough, trim = sorted(c["milestones"], key=lambda m: m["amount"])
    assert (rough["name"], rough["due_date"], rough["done_at"]) == ("Rough-in", "2027-01-15", None)
    assert c["billable"] == {big["id"]: 0, small["id"]: 600}                    # nothing done yet

    engineer = team_member(service, org, "site_engineer")
    assert done(org, engineer.client, cid, rough["id"]).status_code == 403
    assert done(org, pm.client, cid, rough["id"]).status_code == 200
    c = detail(org, pm.client, cid)
    assert c["billable"][big["id"]] == 400 and next(m for m in c["milestones"] if m["id"] == rough["id"])["done_by"]
    assert api.put(curl(org, f"/{cid}/milestones/{rough['id']}"), headers=headers(pm.client),
                   json={"line_id": big["id"], "name": "Changed", "amount": 300}).status_code == 409   # done: frozen
    assert api.delete(curl(org, f"/{cid}/milestones/{rough['id']}"), headers=headers(pm.client)).status_code == 409
    edited = api.put(curl(org, f"/{cid}/milestones/{trim['id']}"), headers=headers(pm.client),
                     json={"line_id": big["id"], "name": "Trim out", "amount": 450})
    assert edited.status_code == 200, edited.text
    assert api.delete(curl(org, f"/{cid}/milestones/{trim['id']}"), headers=headers(pm.client)).status_code == 200
    assert done(org, pm.client, cid, rough["id"], False).status_code == 200
    assert detail(org, pm.client, cid)["billable"][big["id"]] == 0

    done(org, pm.client, cid, rough["id"])
    seen = see(link_token(contract_mail(org, v))).json()                       # the vendor sees them, without names
    assert [(m["name"], m["amount"], m["done_at"] is not None) for m in seen["milestones"]] == [("Rough-in", 400, True)]
    assert "done_by" not in seen["milestones"][0]
    actions = [x["action"] for x in service.table("audit_log").select("action").eq("entity_id", cid).execute().data]
    assert {"contract.milestone_done", "contract.milestone_undone"} <= set(actions)
