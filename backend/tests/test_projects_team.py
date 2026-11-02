"""Task 7.1 (4/9): the project team and the project's work phases."""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_projects_api import role_id, type_id
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "pm")
    service.table("roles").insert({"organization_id": tenant.org_id, "key": "staff", "name": "Staff"}).execute()
    return tenant


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "pn")


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def engineer(service, org):
    return add_member(service, org.org_id, "staff")


@pytest.fixture(scope="module")
def outsider(service, org):
    return add_member(service, org.org_id, "staff")


def new_project(service, org, pm, name):
    response = api.post("/projects", headers=headers(pm.client),
                        json={"name": name, "project_type_id": type_id(service, org, "Commercial development"),
                              "my_project_role_id": role_id(service, org)})
    assert response.status_code == 201, response.text
    return response.json()


def set_member(client, project_id, user_id, *role_ids):
    return api.put(f"/projects/{project_id}/team/{user_id}", headers=headers(client),
                   json={"project_role_ids": list(role_ids)})


def roles_of(project, user_id):
    return sorted(r["key"] for m in project["team"] if m["user_id"] == user_id for r in m["roles"])


def test_add_member_with_several_roles_then_change_and_remove(service, org, pm, engineer):
    project = new_project(service, org, pm, "Team A")
    added = set_member(pm.client, project["id"], engineer.user_id,
                       role_id(service, org, "site_engineer"), role_id(service, org, "cost_controller"))
    assert added.status_code == 200, added.text
    assert roles_of(added.json(), engineer.user_id) == ["cost_controller", "site_engineer"]
    changed = set_member(pm.client, project["id"], engineer.user_id, role_id(service, org, "consultant")).json()
    assert roles_of(changed, engineer.user_id) == ["consultant"]
    removed = api.delete(f"/projects/{project['id']}/team/{engineer.user_id}", headers=headers(pm.client))
    assert removed.status_code == 200
    assert engineer.user_id not in {m["user_id"] for m in removed.json()["team"]}


def test_only_editors_change_the_team(service, org, pm, engineer, outsider):
    project = new_project(service, org, pm, "Team B")
    set_member(pm.client, project["id"], engineer.user_id, role_id(service, org, "site_engineer"))
    assert set_member(engineer.client, project["id"], outsider.user_id).status_code == 403


def test_non_members_cannot_join(service, org, other, pm):
    project = new_project(service, org, pm, "Team C")
    assert set_member(pm.client, project["id"], other.user_id).status_code == 422
    assert set_member(pm.client, project["id"], pm.user_id, role_id(service, other)).status_code == 422


def test_last_manager_cannot_leave_or_lose_the_role(service, org, pm):
    project = new_project(service, org, pm, "Team D")
    leave = api.delete(f"/projects/{project['id']}/team/{pm.user_id}", headers=headers(pm.client))
    assert leave.status_code == 409 and "manages it" in leave.json()["detail"]
    assert set_member(pm.client, project["id"], pm.user_id, role_id(service, org, "consultant")).status_code == 409
    # Manage all projects (the admin) may leave a project without a manager.
    assert api.delete(f"/projects/{project['id']}/team/{pm.user_id}", headers=headers(org.client)).status_code == 200


def test_phases_rename_add_reorder_and_protect_the_current(service, org, pm):
    project = new_project(service, org, pm, "Phases")
    site, building, fit_out = project["phases"]
    saved = api.put(f"/projects/{project['id']}/phases", headers=headers(pm.client), json={"phases": [
        {"id": site["id"], "name": "Site works"}, {"name": "Landscaping"}, {"id": building["id"], "name": building["name"]},
    ]})
    assert saved.status_code == 200, saved.text
    assert [p["name"] for p in saved.json()["phases"]] == ["Site works", "Landscaping", "Building construction"]
    assert saved.json()["phases"][0]["id"] == site["id"]
    assert fit_out["id"] not in {p["id"] for p in saved.json()["phases"]}
    # The current phase (Site works) cannot be dropped.
    refused = api.put(f"/projects/{project['id']}/phases", headers=headers(pm.client),
                      json={"phases": [{"id": building["id"], "name": "Building construction"}]})
    assert refused.status_code == 409
    assert api.put(f"/projects/{project['id']}/phases", headers=headers(pm.client), json={"phases": []}).status_code == 422


def test_team_member_gains_visibility(service, org, pm, outsider):
    project = new_project(service, org, pm, "Visibility")
    assert api.get(f"/projects/{project['id']}", headers=headers(outsider.client)).status_code == 404
    set_member(pm.client, project["id"], outsider.user_id)
    seen = api.get(f"/projects/{project['id']}", headers=headers(outsider.client))
    assert seen.status_code == 200 and seen.json()["can_edit"] is False
