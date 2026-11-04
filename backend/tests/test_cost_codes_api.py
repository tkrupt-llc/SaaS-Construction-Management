"""Task 7.2 (3/8): the company's cost codes and cost types over the API."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ca")


@pytest.fixture(scope="module")
def member(service, org):
    return add_member(service, org.org_id, "project_manager")


def test_members_read_both_lists(org, member):
    codes = api.get("/cost-codes", headers=headers(member.client))
    assert codes.status_code == 200, codes.text
    starter = [c for c in codes.json() if c["level"] == 1]
    assert [c["code"] for c in starter][:10] == ["01", "02", "03", "04", "05", "06", "07", "08", "09", "10"]
    assert set(codes.json()[0]) == {"id", "code", "name", "parent_id", "level", "is_active", "in_use"}
    types = api.get("/cost-types", headers=headers(member.client))
    assert types.status_code == 200
    assert [t["code"] for t in types.json()][:6] == ["L", "M", "E", "S", "PS", "O"]


def test_writes_need_the_permission(org, member):
    h = headers(member.client)
    some_id = str(uuid.uuid4())
    for method, path, body in (("post", "/cost-codes", {"code": "X1", "name": "X"}),
                               ("patch", f"/cost-codes/{some_id}", {"name": "X"}),
                               ("delete", f"/cost-codes/{some_id}", None),
                               ("post", "/cost-types", {"code": "X", "name": "X"}),
                               ("patch", f"/cost-types/{some_id}", {"name": "X"}),
                               ("delete", f"/cost-types/{some_id}", None),
                               ("put", "/cost-types/order", {"ids": []})):
        kwargs = {"headers": h} | ({"json": body} if body is not None else {})
        assert getattr(api, method)(path, **kwargs).status_code == 403, (method, path)


def test_admin_manages_codes(service, org):
    h = headers(org.client)
    tag = uuid.uuid4().hex[:4].upper()
    top = api.post("/cost-codes", headers=h, json={"code": tag, "name": "Site works"})
    assert top.status_code == 201, top.text
    other = api.post("/cost-codes", headers=h, json={"code": f"{tag}B", "name": "Other parent"}).json()
    child = api.post("/cost-codes", headers=h, json={"code": f"{tag}.1", "name": "Earthworks",
                                                     "parent_id": top.json()["id"]}).json()
    assert child["level"] == 2
    renamed = api.patch(f"/cost-codes/{child['id']}", headers=h, json={"name": "Grading"})
    assert renamed.status_code == 200 and renamed.json()["name"] == "Grading"
    assert renamed.json()["parent_id"] == top.json()["id"]   # a partial update keeps the rest
    moved = api.patch(f"/cost-codes/{child['id']}", headers=h, json={"parent_id": other["id"]}).json()
    assert moved["parent_id"] == other["id"]
    off = api.patch(f"/cost-codes/{child['id']}", headers=h, json={"is_active": False}).json()
    assert off["is_active"] is False
    duplicate = api.post("/cost-codes", headers=h, json={"code": tag.lower(), "name": "Again"})
    assert duplicate.status_code == 409

    budget = service.table("budgets").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                              "created_by": org.user_id}).execute().data[0]
    service.table("budget_lines").insert({"organization_id": org.org_id, "budget_id": budget["id"],
                                          "cost_code_id": top.json()["id"]}).execute()
    listed = {c["id"]: c for c in api.get("/cost-codes", headers=h).json()}
    assert listed[top.json()["id"]]["in_use"] is True and listed[other["id"]]["in_use"] is False
    used = api.delete(f"/cost-codes/{top.json()['id']}", headers=h)
    assert used.status_code == 409 and "turn it off instead" in used.json()["detail"]
    assert api.delete(f"/cost-codes/{child['id']}", headers=h).status_code == 204
    assert child["id"] not in {c["id"] for c in api.get("/cost-codes", headers=h).json()}


def test_codes_listed_in_tree_order(org):
    h = headers(org.client)
    tag = uuid.uuid4().hex[:4].upper()
    parent = api.post("/cost-codes", headers=h, json={"code": f"Z{tag}", "name": "Zed"}).json()
    api.post("/cost-codes", headers=h, json={"code": f"Z{tag}.2", "name": "Two", "parent_id": parent["id"]})
    api.post("/cost-codes", headers=h, json={"code": f"Z{tag}.1", "name": "One", "parent_id": parent["id"]})
    codes = [c["code"] for c in api.get("/cost-codes", headers=h).json()]
    i = codes.index(f"Z{tag}")
    assert codes[i:i + 3] == [f"Z{tag}", f"Z{tag}.1", f"Z{tag}.2"]


def test_admin_manages_cost_types(org):
    h = headers(org.client)
    tag = uuid.uuid4().hex[:3].upper()
    created = api.post("/cost-types", headers=h, json={"code": f"R{tag}", "name": f"Rental {tag}"})
    assert created.status_code == 201, created.text
    edited = api.patch(f"/cost-types/{created.json()['id']}", headers=h, json={"is_active": False})
    assert edited.status_code == 200 and edited.json()["is_active"] is False and edited.json()["code"] == f"R{tag}"
    ids = [t["id"] for t in api.get("/cost-types", headers=h).json()]
    reordered = [ids[-1]] + ids[:-1]
    assert api.put("/cost-types/order", headers=h, json={"ids": reordered}).status_code == 200
    assert [t["id"] for t in api.get("/cost-types", headers=h).json()] == reordered
    assert api.put("/cost-types/order", headers=h, json={"ids": ids[1:]}).status_code == 422
    assert api.delete(f"/cost-types/{created.json()['id']}", headers=h).status_code == 204
