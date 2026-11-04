"""Task 7.3: the company's tax codes and each project's choice."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_project_cost_codes_api import team_member
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "tx")


@pytest.fixture(scope="module")
def member(service, org):
    return add_member(service, org.org_id, "project_manager")


def add_code(org, name=None, rate=8.25, **extra):
    response = api.post("/tax-codes", headers=headers(org.client),
                        json={"name": name or f"Code {uuid.uuid4().hex[:6]}", "rate": rate, **extra})
    assert response.status_code == 201, response.text
    return response.json()


def default_of(org):
    return next(c for c in api.get("/tax-codes", headers=headers(org.client)).json() if c["is_default"])


def test_new_company_starts_with_no_tax(org, member):
    listed = api.get("/tax-codes", headers=headers(member.client))
    assert listed.status_code == 200, listed.text
    first = listed.json()[0]
    assert first["name"] == "No tax" and first["rate"] == 0 and first["is_default"] and first["is_active"]
    assert set(first) == {"id", "name", "rate", "is_default", "is_active", "in_use"}


def test_every_existing_company_has_one_default(service):
    orgs = {o["id"] for o in service.table("organizations").select("id").limit(200).execute().data}
    defaults = (service.table("tax_codes").select("organization_id").eq("is_default", True)
                .in_("organization_id", list(orgs)).execute().data)
    assert sorted(d["organization_id"] for d in defaults) == sorted(orgs)


def test_writes_need_the_permission(org, member):
    h = headers(member.client)
    some_id = str(uuid.uuid4())
    assert api.post("/tax-codes", headers=h, json={"name": "X", "rate": 1}).status_code == 403
    assert api.patch(f"/tax-codes/{some_id}", headers=h, json={"name": "X"}).status_code == 403
    assert api.delete(f"/tax-codes/{some_id}", headers=h).status_code == 403


def test_rates_and_names(org):
    h = headers(org.client)
    code = add_code(org, rate=8.875)
    assert code["rate"] == 8.875 and code["is_default"] is False
    for rate in (-1, 100.5, 8.8755):
        assert api.post("/tax-codes", headers=h, json={"name": "Bad", "rate": rate}).status_code == 422, rate
    assert api.post("/tax-codes", headers=h, json={"name": "   ", "rate": 1}).status_code == 422
    assert api.post("/tax-codes", headers=h, json={"name": code["name"].upper(), "rate": 1}).status_code == 409
    edited = api.patch(f"/tax-codes/{code['id']}", headers=h, json={"rate": 9})
    assert edited.status_code == 200 and edited.json()["rate"] == 9 and edited.json()["name"] == code["name"]
    assert api.patch(f"/tax-codes/{uuid.uuid4()}", headers=h, json={"rate": 9}).status_code == 404


def test_one_default_that_stays_active(org):
    h = headers(org.client)
    old = default_of(org)
    assert api.patch(f"/tax-codes/{old['id']}", headers=h, json={"is_default": False}).status_code == 409
    assert api.patch(f"/tax-codes/{old['id']}", headers=h, json={"is_active": False}).status_code == 409
    assert api.delete(f"/tax-codes/{old['id']}", headers=h).status_code == 409

    new = add_code(org, is_default=True)
    assert new["is_default"] is True
    assert default_of(org)["id"] == new["id"]
    off = add_code(org)
    assert api.patch(f"/tax-codes/{off['id']}", headers=h, json={"is_active": False}).status_code == 200
    assert api.patch(f"/tax-codes/{off['id']}", headers=h, json={"is_default": True}).status_code == 409
    assert api.patch(f"/tax-codes/{old['id']}", headers=h, json={"is_default": True}).status_code == 200
    assert default_of(org)["id"] == old["id"]
    assert api.delete(f"/tax-codes/{off['id']}", headers=h).status_code == 204


def test_project_uses_the_company_default_or_its_own(org):
    h = headers(org.client)
    start = api.get(f"/projects/{org.project_id}/tax", headers=h)
    assert start.status_code == 200, start.text
    assert start.json()["tax_code_id"] is None
    assert start.json()["effective"]["id"] == default_of(org)["id"]

    code = add_code(org, rate=6.5)
    saved = api.put(f"/projects/{org.project_id}/tax", headers=h, json={"tax_code_id": code["id"]})
    assert saved.status_code == 200, saved.text
    assert saved.json()["tax_code_id"] == code["id"] and saved.json()["effective"]["rate"] == 6.5

    listed = {c["id"]: c for c in api.get("/tax-codes", headers=h).json()}
    assert listed[code["id"]]["in_use"] is True
    assert api.delete(f"/tax-codes/{code['id']}", headers=h).status_code == 409
    assert api.patch(f"/tax-codes/{code['id']}", headers=h, json={"is_active": False}).status_code == 409

    back = api.put(f"/projects/{org.project_id}/tax", headers=h, json={"tax_code_id": None})
    assert back.status_code == 200 and back.json()["tax_code_id"] is None
    assert api.delete(f"/tax-codes/{code['id']}", headers=h).status_code == 204


def test_project_cannot_pick_an_unusable_code(service, org):
    h = headers(org.client)
    off = add_code(org)
    api.patch(f"/tax-codes/{off['id']}", headers=h, json={"is_active": False})
    assert api.put(f"/projects/{org.project_id}/tax", headers=h, json={"tax_code_id": off["id"]}).status_code == 409
    other = _make_tenant(service, "ty")
    foreign = api.get("/tax-codes", headers=headers(other.client)).json()[0]
    assert api.put(f"/projects/{org.project_id}/tax", headers=h, json={"tax_code_id": foreign["id"]}).status_code == 404
    with pytest.raises(Exception, match="not in this organization"):
        service.table("projects").update({"tax_code_id": foreign["id"]}).eq("id", org.project_id).execute()


def test_deleted_project_does_not_block_deleting_its_code(service, org):
    h = headers(org.client)
    code = add_code(org)
    other = _make_tenant(service, "tz")
    other_code = add_code(other)
    service.table("projects").update({"tax_code_id": other_code["id"]}).eq("id", other.project_id).execute()
    service.table("projects").update({"deleted_at": "2026-11-04T00:00:00Z"}).eq("id", other.project_id).execute()
    assert api.delete(f"/tax-codes/{other_code['id']}", headers=headers(other.client)).status_code == 204
    gone = service.table("projects").select("tax_code_id").eq("id", other.project_id).execute().data[0]
    assert gone["tax_code_id"] is None
    assert api.delete(f"/tax-codes/{code['id']}", headers=h).status_code == 204


def test_project_tax_access(service, org):
    manager = team_member(service, org, "project_manager")
    engineer = team_member(service, org, "site_engineer")
    outsider = add_member(service, org.org_id, "project_manager")
    code = default_of(org)["id"]
    url = f"/projects/{org.project_id}/tax"
    assert api.get(url, headers=headers(manager.client)).status_code == 200
    assert api.put(url, headers=headers(manager.client), json={"tax_code_id": code}).status_code == 200
    assert api.get(url, headers=headers(engineer.client)).status_code == 200
    assert api.put(url, headers=headers(engineer.client), json={"tax_code_id": code}).status_code == 403
    assert api.get(url, headers=headers(outsider.client)).status_code == 404
    assert api.put(url, headers=headers(outsider.client), json={"tax_code_id": code}).status_code == 404
