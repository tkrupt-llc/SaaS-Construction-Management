"""Task 7.2 (5/8): a project's view of the company cost codes, and its work breakdown."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "cp")


def team_member(service, org, role_key):
    member = add_member(service, org.org_id, "project_manager")
    role = (service.table("project_roles").select("id").eq("organization_id", org.org_id)
            .eq("key", role_key).execute().data[0]["id"])
    service.table("project_members").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                             "user_id": member.user_id}).execute()
    service.table("project_member_roles").insert({"organization_id": org.org_id, "project_id": org.project_id,
                                                  "user_id": member.user_id, "project_role_id": role}).execute()
    return member


@pytest.fixture(scope="module")
def pm(service, org):
    return team_member(service, org, "project_manager")


@pytest.fixture(scope="module")
def engineer(service, org):
    return team_member(service, org, "site_engineer")


@pytest.fixture(scope="module")
def outsider(service, org):
    return add_member(service, org.org_id, "project_manager")


def url(org, rest=""):
    return f"/projects/{org.project_id}{rest}"


def test_hiding_a_parent_hides_its_children(org, pm):
    h = headers(org.client)
    tag = uuid.uuid4().hex[:4].upper()
    parent = api.post("/cost-codes", headers=h, json={"code": tag, "name": "Parent"}).json()
    child = api.post("/cost-codes", headers=h, json={"code": f"{tag}.1", "name": "Child",
                                                     "parent_id": parent["id"]}).json()
    saved = api.put(url(org, "/cost-codes/hidden"), headers=headers(pm.client), json={"cost_code_ids": [parent["id"]]})
    assert saved.status_code == 200, saved.text
    rows = {r["id"]: r for r in saved.json()}
    assert (rows[parent["id"]]["hidden"], rows[parent["id"]]["hidden_directly"]) == (True, True)
    assert (rows[child["id"]]["hidden"], rows[child["id"]]["hidden_directly"]) == (True, False)
    assert set(rows[child["id"]]) == {"id", "code", "name", "parent_id", "level", "is_active", "in_use",
                                      "hidden", "hidden_directly"}
    listed = {r["id"]: r for r in api.get(url(org, "/cost-codes"), headers=headers(pm.client)).json()}
    assert listed[child["id"]]["hidden"] is True
    cleared = api.put(url(org, "/cost-codes/hidden"), headers=headers(pm.client), json={"cost_code_ids": []})
    assert not any(r["hidden"] for r in cleared.json())


def test_team_reads_and_only_editors_write(org, engineer):
    h = headers(engineer.client)
    assert api.get(url(org, "/cost-codes"), headers=h).status_code == 200
    assert api.get(url(org, "/wbs"), headers=h).status_code == 200
    assert api.put(url(org, "/cost-codes/hidden"), headers=h, json={"cost_code_ids": []}).status_code == 403
    assert api.post(url(org, "/wbs"), headers=h, json={"name": "Nope"}).status_code == 403


def test_outsider_gets_not_found(org, outsider):
    h = headers(outsider.client)
    assert api.get(url(org, "/cost-codes"), headers=h).status_code == 404
    assert api.get(url(org, "/wbs"), headers=h).status_code == 404
    assert api.put(url(org, "/cost-codes/hidden"), headers=h, json={"cost_code_ids": []}).status_code == 404
    assert api.post(url(org, "/wbs"), headers=h, json={"name": "Nope"}).status_code == 404


def test_wbs_through_the_api(org, pm):
    h = headers(pm.client)
    root = api.post(url(org, "/wbs"), headers=h, json={"name": f"Site {uuid.uuid4().hex[:4]}", "code": None})
    assert root.status_code == 201, root.text
    root = root.json()
    a = api.post(url(org, "/wbs"), headers=h, json={"name": "Tower A", "parent_id": root["id"]}).json()
    b = api.post(url(org, "/wbs"), headers=h, json={"name": "Tower B", "parent_id": root["id"], "code": "TB"}).json()
    level = api.post(url(org, "/wbs"), headers=h, json={"name": "Level 1", "parent_id": a["id"]}).json()
    assert set(level) == {"id", "code", "name", "parent_id", "level", "position", "is_active", "in_use"}
    assert level["level"] == 3

    renamed = api.patch(url(org, f"/wbs/{a['id']}"), headers=h, json={"name": "Tower A (north)"})
    assert renamed.status_code == 200 and renamed.json()["parent_id"] == root["id"]
    moved = api.patch(url(org, f"/wbs/{level['id']}"), headers=h, json={"parent_id": b["id"]}).json()
    assert moved["parent_id"] == b["id"]

    order = api.put(url(org, "/wbs/order"), headers=h, json={"parent_id": root["id"], "ids": [b["id"], a["id"]]})
    assert order.status_code == 200, order.text
    names = [r["name"] for r in order.json()]
    assert names.index("Tower B") < names.index("Level 1") < names.index("Tower A (north)")   # tree order

    assert api.delete(url(org, f"/wbs/{b['id']}"), headers=h).status_code == 409   # has a sub-item
    assert api.delete(url(org, f"/wbs/{level['id']}"), headers=h).status_code == 204
    assert level["id"] not in {r["id"] for r in api.get(url(org, "/wbs"), headers=h).json()}
