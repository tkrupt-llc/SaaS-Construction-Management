"""Task 7.1 (5/9): project setup — the company's project types (with starter phases) and project roles."""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_projects_api import role_id, type_id
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "pq")


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


def new_project(service, org, pm, type_name, name):
    response = api.post("/projects", headers=headers(pm.client),
                        json={"name": name, "project_type_id": type_id(service, org, type_name),
                              "my_project_role_id": role_id(service, org)})
    assert response.status_code == 201, response.text
    return response.json()


def types(client):
    return api.get("/projects/setup/types", headers=headers(client)).json()


def roles(client):
    return api.get("/projects/setup/roles", headers=headers(client)).json()


def test_only_setup_permission_changes_setup(org, pm):
    assert len(types(pm.client)) == 7 and len(roles(pm.client)) == 6   # anyone may read
    assert api.post("/projects/setup/types", headers=headers(pm.client),
                    json={"name": "Solar farm", "phases": ["Construction"]}).status_code == 403
    assert api.post("/projects/setup/roles", headers=headers(pm.client), json={"name": "Architect"}).status_code == 403


def test_add_rename_reorder_and_deactivate_types_and_roles(org):
    added = api.post("/projects/setup/types", headers=headers(org.client),
                     json={"name": "Solar farm", "phases": ["Grid connection", "Panel installation"]})
    assert added.status_code == 201, added.text
    assert [p["name"] for p in added.json()["phases"]] == ["Grid connection", "Panel installation"]
    renamed = api.put(f"/projects/setup/types/{added.json()['id']}", headers=headers(org.client),
                      json={"name": "Solar park", "is_active": False, "phases": ["Construction"]}).json()
    assert (renamed["name"], renamed["is_active"], [p["name"] for p in renamed["phases"]]) == ("Solar park", False,
                                                                                               ["Construction"])
    assert api.post("/projects/setup/types", headers=headers(org.client),
                    json={"name": "solar PARK", "phases": ["x"]}).status_code == 409

    role = api.post("/projects/setup/roles", headers=headers(org.client),
                    json={"name": "Design architect", "manages_project": True}).json()
    assert (role["key"], role["manages_project"], role["is_active"]) == ("design_architect", True, True)
    assert api.post("/projects/setup/roles", headers=headers(org.client),
                    json={"name": "Design  architect"}).status_code == 409
    changed = api.put(f"/projects/setup/roles/{role['id']}", headers=headers(org.client),
                      json={"name": "Architect", "manages_project": False, "is_active": False}).json()
    assert (changed["key"], changed["name"], changed["is_active"]) == ("design_architect", "Architect", False)

    order = [t["id"] for t in types(org.client)][::-1]
    role_order = [r["id"] for r in roles(org.client)][::-1]
    assert api.put("/projects/setup/order", headers=headers(org.client),
                   json={"types": order, "roles": role_order}).status_code == 204
    assert [t["id"] for t in types(org.client)] == order
    assert [r["id"] for r in roles(org.client)] == role_order


def test_type_in_use_cannot_be_deleted_but_can_be_deactivated(service, org, pm):
    new_project(service, org, pm, "General contracting", "Uses GC")
    gc = next(t for t in types(org.client) if t["name"] == "General contracting")
    assert gc["in_use"] is True
    refused = api.delete(f"/projects/setup/types/{gc['id']}", headers=headers(org.client))
    assert refused.status_code == 409
    assert api.put(f"/projects/setup/types/{gc['id']}", headers=headers(org.client),
                   json={"name": gc["name"], "is_active": False, "phases": ["Construction"]}).status_code == 200
    unused = api.post("/projects/setup/types", headers=headers(org.client), json={"name": "Unused", "phases": ["One"]}).json()
    assert api.delete(f"/projects/setup/types/{unused['id']}", headers=headers(org.client)).status_code == 204


def test_role_in_use_cannot_be_deleted(service, org, pm):
    new_project(service, org, pm, "Commercial development", "Uses PM role")
    pm_role = next(r for r in roles(org.client) if r["key"] == "project_manager")
    assert pm_role["in_use"] is True
    assert api.delete(f"/projects/setup/roles/{pm_role['id']}", headers=headers(org.client)).status_code == 409
    spare = api.post("/projects/setup/roles", headers=headers(org.client), json={"name": "Surveyor"}).json()
    assert api.delete(f"/projects/setup/roles/{spare['id']}", headers=headers(org.client)).status_code == 204


def test_editing_a_types_phases_leaves_existing_projects_alone(service, org, pm):
    project = new_project(service, org, pm, "Infrastructure development", "Before the edit")
    infra = next(t for t in types(org.client) if t["name"] == "Infrastructure development")
    assert api.put(f"/projects/setup/types/{infra['id']}", headers=headers(org.client),
                   json={"name": infra["name"], "phases": ["Design", "Build", "Commission"]}).status_code == 200
    after = api.get(f"/projects/{project['id']}", headers=headers(pm.client)).json()
    assert [p["name"] for p in after["phases"]] == ["Enabling works", "Main works"]
