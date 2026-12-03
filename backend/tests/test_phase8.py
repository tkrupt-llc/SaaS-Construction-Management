"""Task 8.14: Phase 8 tests (plan v1.8): award thresholds, budget check mode, and one
company never reaching another's bids, contracts, templates, signers or documents.
Sealed bids are covered in test_bid_submissions; scoring weights were left out (8.7)."""
import uuid

from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_approval_engine import save
from test_bid_awards import award, opened
from test_bid_submissions import close, compare, open_bids, sent, submit  # noqa: F401
from test_bids import PDF, lines, mail, org, pm, token, url, vendor  # noqa: F401
from test_budgets import decide
from test_contracts import attach, create, curl, sign
from test_roles_permissions import headers

from app.main import app

api = TestClient(app)


def steps(client, run_id):
    found = api.get(f"/approvals/requests/{run_id}", headers=headers(client))
    assert found.status_code == 200, found.text
    return [s["name"] for s in found.json()["steps"]]


def test_awards_go_to_the_approver_for_their_amount(service, org, pm, lines, sent):
    """Plan: awards route by amount (the $50k/$250k/$1M bands are seeded in Phase 5,
    decision 4); here a company's own bands: PM up to 1,200, the admin above."""
    bands = [{"name": "PM award", "approver_role": "project_manager", "applies_up_to": 1200},
             {"name": "Admin award", "approver_role": "admin", "applies_above": 1200}]
    assert save(org.client, "award", bands).status_code == 200
    pid, _, (high, low) = opened(service, org, pm, lines, sent)
    big = award(org, pm.client, pid, high["id"], reason="Complete").json()["run_id"]       # 1,500
    assert steps(pm.client, big) == ["Admin award"]
    decide(org, big, "rejected")
    small = award(org, pm.client, pid, low["id"]).json()["run_id"]                        # 1,100
    assert steps(pm.client, small) == ["PM award"]


def test_block_mode_does_not_stop_an_approved_award_becoming_a_contract(service, org, pm, lines, sent):
    """The company's budget control set to block: a contract line over its budget line
    (600 on a 500 line) is still allowed, because the award was approved with the budget in view."""
    service.table("organization_settings").update({"budget_control_mode": "block"}).eq("organization_id", org.org_id).execute()
    pid, _, (high, _) = opened(service, org, pm, lines, sent)
    decide(org, award(org, pm.client, pid, high["id"], reason="Complete").json()["run_id"])
    made = create(org, pm.client, pid)
    assert made.status_code == 201, made.text
    assert sorted(x["amount"] for x in made.json()["lines"]) == [600, 900]


def test_another_company_reaches_nothing(service, org, pm, lines, sent):
    """Every Phase 8 route, called by another company with this company's ids: never a 2xx."""
    pid, (v, _), (high, _) = opened(service, org, pm, lines, sent)
    decide(org, award(org, pm.client, pid, high["id"], reason="Complete").json()["run_id"])
    c = create(org, pm.client, pid).json()
    assert attach(org, pm.client, c["id"]).status_code == 201
    contract_file = api.get(curl(org, f"/{c['id']}"), headers=headers(pm.client)).json()["files"][0]["id"]
    assert sign(org, pm.client, c["id"]).status_code == 200
    template = api.post("/contract-templates/starters/subcontract", headers=headers(org.client)).json()["id"]
    signer = api.post("/contract-signers", headers=headers(org.client),
                      json={"full_name": "Pat", "email": f"pat-{uuid.uuid4().hex[:6]}@example.com"}).json()[0]["id"]
    docs = api.get(f"/projects/{org.project_id}/documents", headers=headers(pm.client)).json()
    folder = docs["folders"][0]["id"]
    added = api.post(f"/projects/{org.project_id}/documents", headers=headers(pm.client), data={"folder_id": folder},
                     files={"file": ("a.pdf", PDF, "application/octet-stream")}).json()
    doc = added["folders"][0]["documents"][0]
    bid_file = next(iter(compare(org, pm.client, pid).json()["bids"][0].get("files", [])), None)

    other = _make_tenant(service, "px")
    me = headers(other.client)
    project = f"/projects/{org.project_id}"
    calls = [
        ("GET", f"{project}/bids", None), ("GET", url(org, f"/{pid}/comparison"), None),
        ("POST", url(org, f"/{pid}/award"), {"bid_id": high["id"]}), ("POST", url(org, f"/{pid}/open"), None),
        ("GET", f"/vendors/{v['id']}/bids", None),
        ("GET", f"{project}/contracts", None), ("GET", curl(org, f"/{c['id']}"), None),
        ("PATCH", curl(org, f"/{c['id']}"), {"retention_rate": 1}),
        ("GET", curl(org, f"/{c['id']}/files/{contract_file}/link"), None),
        ("POST", curl(org, f"/{c['id']}/void"), {"reason": "x"}),
        ("GET", curl(org, f"/{c['id']}/templates/{template}/filled"), None),
        ("POST", curl(org, f"/{c['id']}/signature/send"), {"signer_id": signer, "template_id": template}),
        ("POST", curl(org, f"/{c['id']}/change-orders"), {"title": "x", "schedule_days": 5}),
        ("GET", f"/contract-templates/{template}/link", None), ("DELETE", f"/contract-templates/{template}", None),
        ("PUT", f"/contract-signers/{signer}", {"full_name": "x", "email": "x@example.com"}),
        ("GET", f"{project}/documents", None), ("GET", f"{project}/documents/{doc['id']}/versions", None),
        ("GET", f"{project}/documents/{doc['id']}/versions/{doc['version_id']}/link", None),
        ("PATCH", f"{project}/documents/{doc['id']}", {"name": "x"}), ("DELETE", f"{project}/documents/{doc['id']}", None),
        ("DELETE", f"{project}/documents/folders/{folder}", None),
    ]
    if bid_file:
        calls.append(("GET", url(org, f"/{pid}/bid-files/{bid_file['id']}/link"), None))
    for method, path, body in calls:
        response = api.request(method, path, headers=me, json=body)
        assert response.status_code in (403, 404), (method, path, response.status_code, response.text)
    # And this company's things are all still there.
    assert api.get(curl(org, f"/{c['id']}"), headers=headers(pm.client)).json()["status"] == "executed"
    assert [t["id"] for t in api.get("/contract-templates", headers=headers(org.client)).json()] == [template]
    assert api.get("/contract-templates", headers=me).json() == []
    assert api.get("/contract-signers", headers=me).json() == []
