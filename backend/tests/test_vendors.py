"""Task 8.2: the vendor registry."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "va")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "vb")


def name():
    return f"Vendor {uuid.uuid4().hex[:8]}"


def add(client, **body):
    return api.post("/vendors", headers=headers(client), json={"company_name": name(), **body})


def edit(client, vendor_id, **body):
    return api.patch(f"/vendors/{vendor_id}", headers=headers(client), json=body)


def vendors(client):
    response = api.get("/vendors", headers=headers(client))
    assert response.status_code == 200, response.text
    return {v["id"]: v for v in response.json()}


def trade_ids(client, *names):
    rows = {t["name"]: t["id"] for t in api.get("/trades", headers=headers(client)).json()}
    return [rows[n] for n in names]


def contact(email=None, **extra):
    return {"full_name": "Ann", "email": email or f"{uuid.uuid4().hex[:8]}@example.com", **extra}


def test_a_vendor_needs_only_a_name(org):
    made = add(org.client)
    assert made.status_code == 201, made.text
    v = made.json()
    assert v["is_active"] is True and v["trades"] == [] and v["contacts"] == [] and v["insurance_expires_on"] is None
    assert vendors(org.client)[v["id"]] == v
    assert add(org.client, company_name=" ").status_code == 422
    assert api.post("/vendors", headers=headers(org.client), json={"phone": "1"}).status_code == 422
    assert add(org.client, company_name=f" {v['company_name'].upper()} ").status_code == 409


def test_a_full_vendor_and_a_partial_edit(org):
    full = dict(phone="555", address="1 Main", city="Austin", state="TX", zip_code="73301", license_number="EC-1",
                license_expires_on="2027-06-30", insurance_expires_on="2026-12-15", rating_performance=5,
                rating_quality=4, rating_payment=3, rating_note="Reliable",
                trade_ids=trade_ids(org.client, "Electrical", "Concrete"), contacts=[contact(), contact(is_primary=True)])
    v = add(org.client, **full).json()
    for key in full.keys() - {"trade_ids", "contacts"}:
        assert v[key] == full[key], key
    assert [t["name"] for t in v["trades"]] == ["Concrete", "Electrical"]
    assert [c["is_primary"] for c in v["contacts"]] == [True, False]
    after = edit(org.client, v["id"], phone="666").json()
    assert after == {**v, "phone": "666"}                                # nothing else changes
    cleared = edit(org.client, v["id"], rating_quality=None, insurance_expires_on=None).json()
    assert cleared["rating_quality"] is None and cleared["insurance_expires_on"] is None
    off = edit(org.client, v["id"], is_active=False).json()
    assert off["is_active"] is False and off["trades"] == v["trades"]
    assert edit(org.client, v["id"], rating_quality=6).status_code == 422
    assert edit(org.client, v["id"], company_name=" ").status_code == 422
    assert edit(org.client, uuid.uuid4(), phone="1").status_code == 404


def test_contacts_keep_one_primary_and_their_ids(org):
    v = add(org.client, contacts=[contact("A@Example.com"), contact("b@example.com")]).json()
    first, second = v["contacts"]
    assert first["email"] == "a@example.com" and first["is_primary"] and not second["is_primary"]
    moved = edit(org.client, v["id"], contacts=[{**first, "is_primary": False}, {**second, "is_primary": True},
                                                contact("c@example.com")]).json()["contacts"]
    assert len(moved) == 3 and moved[0]["id"] == second["id"] and {first["id"], second["id"]} <= {c["id"] for c in moved}
    left = edit(org.client, v["id"], contacts=[{**second, "full_name": "Bea"}]).json()["contacts"]
    assert len(left) == 1 and left[0]["full_name"] == "Bea" and left[0]["is_primary"]
    assert edit(org.client, v["id"], contacts=[contact("x@e.com"), contact("X@e.com")]).status_code == 422
    assert edit(org.client, v["id"], contacts=[contact(is_primary=True), contact(is_primary=True)]).status_code == 422
    assert edit(org.client, v["id"], contacts=[contact("nope")]).status_code == 422
    assert edit(org.client, v["id"], contacts=[contact(id=str(uuid.uuid4()))]).status_code == 404
    other_vendor = add(org.client, contacts=[contact()]).json()
    assert edit(org.client, v["id"], contacts=[other_vendor["contacts"][0]]).status_code == 404
    assert len(vendors(org.client)[v["id"]]["contacts"]) == 1            # a refused save changes nothing


def test_only_active_trades_on_the_list(org, other):
    own = api.post("/trades", headers=headers(org.client), json={"name": f"T {uuid.uuid4().hex[:6]}"}).json()
    theirs = api.post("/trades", headers=headers(other.client), json={"name": f"T {uuid.uuid4().hex[:6]}"}).json()
    v = add(org.client, trade_ids=[own["id"]]).json()
    assert add(org.client, trade_ids=[theirs["id"]]).status_code == 422
    assert add(org.client, trade_ids=[str(uuid.uuid4())]).status_code == 422
    api.patch(f"/trades/{own['id']}", headers=headers(org.client), json={"is_active": False})
    assert add(org.client, trade_ids=[own["id"]]).status_code == 422
    kept = edit(org.client, v["id"], trade_ids=[own["id"], *trade_ids(org.client, "Roofing")])
    assert kept.status_code == 200 and len(kept.json()["trades"]) == 2   # a turned-off trade stays
    assert edit(org.client, v["id"], trade_ids=[]).json()["trades"] == []


def test_access_and_companies(service, org, other):
    pm = add_member(service, org.org_id, "project_manager")
    buyer = add_member(service, org.org_id, "procurement_manager")
    v = add(buyer.client, contacts=[contact()]).json()
    assert v["id"] in vendors(pm.client)                                  # every member reads
    assert add(pm.client).status_code == 403
    assert edit(pm.client, v["id"], phone="1").status_code == 403
    assert v["id"] not in vendors(other.client)
    assert edit(other.client, v["id"], phone="1").status_code == 404
    assert add(other.client, company_name=v["company_name"]).status_code == 201   # names are per company
    assert other.client.table("vendors").select("id").eq("id", v["id"]).execute().data == []
    assert other.client.table("vendor_contacts").select("id").eq("vendor_id", v["id"]).execute().data == []
