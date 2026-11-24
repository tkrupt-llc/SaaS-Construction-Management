"""Task 8.1: the starter trades and a company's own."""
import uuid

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ta")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "tb")


def trades(client) -> dict[str, dict]:
    response = api.get("/trades", headers=headers(client))
    assert response.status_code == 200, response.text
    return {t["name"]: t for t in response.json()}


def add(client, name):
    return api.post("/trades", headers=headers(client), json={"name": name})


def test_every_company_starts_with_the_starter_list(org, other):
    mine = trades(org.client)
    assert {"Concrete", "Electrical", "Plumbing", "Materials Supplier"} <= set(mine)
    assert mine["Concrete"] == {"id": mine["Concrete"]["id"], "name": "Concrete", "is_own": False,
                                "is_active": True, "in_use": False}
    assert trades(other.client)["Concrete"]["id"] == mine["Concrete"]["id"]


def test_a_company_adds_renames_and_deletes_its_own(org, other):
    made = add(org.client, " Rock Removal ")
    assert made.status_code == 201 and made.json()["name"] == "Rock Removal" and made.json()["is_own"] is True
    trade_id = made.json()["id"]
    assert "Rock Removal" not in trades(other.client)
    assert add(other.client, "Rock Removal").status_code == 201            # names are per company
    assert add(org.client, "rock removal").status_code == 409
    assert add(org.client, "concrete").status_code == 409                  # a starter name
    assert add(org.client, " ").status_code == 422
    path = f"/trades/{trade_id}"
    renamed = api.patch(path, headers=headers(org.client), json={"name": "Blasting"})
    assert renamed.json()["name"] == "Blasting" and renamed.json()["is_active"] is True
    assert api.patch(path, headers=headers(org.client), json={"is_active": False}).json()["is_active"] is False
    assert api.patch(path, headers=headers(other.client), json={"name": "X"}).status_code == 404
    assert api.delete(path, headers=headers(other.client)).status_code == 404
    assert api.delete(path, headers=headers(org.client)).status_code == 204
    assert "Blasting" not in trades(org.client)


def test_a_starter_trade_only_turns_on_and_off(org, other):
    path = f"/trades/{trades(org.client)['Elevators']['id']}"
    assert api.patch(path, headers=headers(org.client), json={"is_active": False}).json()["is_active"] is False
    assert trades(other.client)["Elevators"]["is_active"] is True          # only for this company
    assert api.patch(path, headers=headers(org.client), json={"name": "Lifts"}).status_code == 409
    assert api.delete(path, headers=headers(org.client)).status_code == 409
    assert api.patch(path, headers=headers(org.client), json={"is_active": True}).json()["is_active"] is True


def test_a_used_trade_stays(service, org):
    own = add(org.client, f"Used {uuid.uuid4().hex[:5]}").json()
    vendor = service.table("vendors").insert({"organization_id": org.org_id, "company_name": "V"}).execute().data[0]
    service.table("vendor_trades").insert({"organization_id": org.org_id, "vendor_id": vendor["id"],
                                           "trade_id": own["id"]}).execute()
    assert trades(org.client)[own["name"]]["in_use"] is True
    assert api.delete(f"/trades/{own['id']}", headers=headers(org.client)).status_code == 409


def test_a_record_cannot_use_another_companys_trade(service, org, other):
    theirs = add(other.client, f"Theirs {uuid.uuid4().hex[:5]}").json()
    vendor = service.table("vendors").insert({"organization_id": org.org_id, "company_name": "V"}).execute().data[0]
    with pytest.raises(APIError, match="Trade not found"):
        service.table("vendor_trades").insert({"organization_id": org.org_id, "vendor_id": vendor["id"],
                                               "trade_id": theirs["id"]}).execute()
    # Direct reads: starter trades and the company's own only.
    seen = {t["organization_id"] for t in org.client.table("trades").select("organization_id").execute().data}
    assert seen <= {None, org.org_id}


def test_manage_vendors_is_needed(service, org):
    pm = add_member(service, org.org_id, "project_manager")
    buyer = add_member(service, org.org_id, "procurement_manager")
    path = f"/trades/{trades(pm.client)['Roofing']['id']}"                 # any member reads
    assert add(pm.client, "Nope").status_code == 403
    assert api.patch(path, headers=headers(pm.client), json={"is_active": False}).status_code == 403
    assert api.delete(path, headers=headers(pm.client)).status_code == 403
    assert add(buyer.client, f"Buyer {uuid.uuid4().hex[:5]}").status_code == 201
