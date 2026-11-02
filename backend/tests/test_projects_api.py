"""Task 7.1 (3/9): the projects API — list, create, read, update, archive."""
import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "pa")
    service.table("roles").insert({"organization_id": tenant.org_id, "key": "staff", "name": "Staff"}).execute()
    return tenant


@pytest.fixture(scope="module")
def pm(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def outsider(service, org):
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module")
def engineer(service, org):
    return add_member(service, org.org_id, "staff")


def type_id(service, org, name="Vertical residential development"):
    return service.table("project_types").select("id").eq("organization_id", org.org_id).eq("name", name).execute().data[0]["id"]


def role_id(service, org, key="project_manager"):
    return service.table("project_roles").select("id").eq("organization_id", org.org_id).eq("key", key).execute().data[0]["id"]


def create(client, service, org, name="Green Valley", **extra):
    body = {"name": name, "project_type_id": type_id(service, org), "my_project_role_id": role_id(service, org), **extra}
    return api.post("/projects", headers=headers(client), json=body)


def test_create_needs_permission_and_puts_creator_on_the_team(service, org, pm, engineer):
    assert create(engineer.client, service, org).status_code == 403
    created = create(pm.client, service, org, client_name="Acme Homes", city="Austin")
    assert created.status_code == 201, created.text
    project = created.json()
    assert (project["name"], project["status"], project["client_name"], project["city"]) == ("Green Valley", "planning",
                                                                                            "Acme Homes", "Austin")
    assert [m["user_id"] for m in project["team"]] == [pm.user_id]
    assert [r["key"] for r in project["team"][0]["roles"]] == ["project_manager"]
    assert [p["name"] for p in project["phases"]] == ["Site and infrastructure works", "Building construction"]
    assert project["current_phase_id"] == project["phases"][0]["id"]
    assert project["can_edit"] is True


def test_type_is_required_and_must_be_active(service, org, pm):
    assert api.post("/projects", headers=headers(pm.client), json={"name": "No type"}).status_code == 422
    retired = service.table("project_types").insert({"organization_id": org.org_id, "name": "Retired type",
                                                     "is_active": False}).execute().data[0]
    assert create(pm.client, service, org, project_type_id=retired["id"]).status_code == 422


def test_list_shows_only_visible_projects(service, org, pm, outsider):
    mine = create(pm.client, service, org, name="Only mine").json()
    assert mine["id"] in {p["id"] for p in api.get("/projects", headers=headers(pm.client)).json()}
    assert mine["id"] not in {p["id"] for p in api.get("/projects", headers=headers(outsider.client)).json()}
    row = next(p for p in api.get("/projects", headers=headers(pm.client)).json() if p["id"] == mine["id"])
    assert (row["type_name"], row["phase_name"]) == ("Vertical residential development", "Site and infrastructure works")
    assert row["managers"] == [mine["team"][0]["name"]]


def test_get_hides_projects_you_cannot_see(service, org, pm, outsider):
    mine = create(pm.client, service, org, name="Hidden").json()
    assert api.get(f"/projects/{mine['id']}", headers=headers(outsider.client)).status_code == 404
    assert api.get(f"/projects/{mine['id']}", headers=headers(org.client)).status_code == 200   # admin sees all


def test_update_by_manager_not_by_engineer(service, org, pm, engineer):
    project = create(pm.client, service, org, name="Editable").json()
    service.table("project_members").insert({"organization_id": org.org_id, "project_id": project["id"],
                                             "user_id": engineer.user_id}).execute()
    service.table("project_member_roles").insert({"organization_id": org.org_id, "project_id": project["id"],
                                                  "user_id": engineer.user_id,
                                                  "project_role_id": role_id(service, org, "site_engineer")}).execute()
    assert api.patch(f"/projects/{project['id']}", headers=headers(engineer.client), json={"status": "active"}).status_code == 403
    updated = api.patch(f"/projects/{project['id']}", headers=headers(pm.client),
                        json={"status": "active", "current_phase_id": project["phases"][1]["id"],
                              "general_contractor_name": "Build Co"})
    assert updated.status_code == 200, updated.text
    assert (updated.json()["status"], updated.json()["current_phase_id"], updated.json()["general_contractor_name"]) == (
        "active", project["phases"][1]["id"], "Build Co")
    assert "developer_name" not in updated.json()   # the field was dropped from the form and the API


def test_manage_all_edits_any_project(service, org, pm):
    project = create(pm.client, service, org, name="Admin edits").json()
    assert api.patch(f"/projects/{project['id']}", headers=headers(org.client), json={"name": "Renamed"}).json()["name"] == "Renamed"


def test_archive_and_restore(service, org, pm):
    project = create(pm.client, service, org, name="To archive").json()
    assert api.post(f"/projects/{project['id']}/archive", headers=headers(pm.client)).status_code == 200
    assert project["id"] not in {p["id"] for p in api.get("/projects", headers=headers(pm.client)).json()}
    archived = api.get("/projects", headers=headers(pm.client), params={"archived": True}).json()
    assert project["id"] in {p["id"] for p in archived}
    assert api.post(f"/projects/{project['id']}/restore", headers=headers(pm.client)).json()["archived_at"] is None


def test_plan_limit_is_reported(service, org, pm):
    core = service.table("plans").select("id").eq("code", "core").execute().data[0]["id"]
    service.table("subscriptions").update({"plan_id": core}).eq("organization_id", org.org_id).execute()
    try:
        for i in range(12):
            response = create(pm.client, service, org, name=f"Limit {i}")
            if response.status_code != 201:
                break
        assert response.status_code == 409 and "Plan limit" in response.json()["detail"]
    finally:
        pro = service.table("plans").select("id").eq("code", "pro").execute().data[0]["id"]
        service.table("subscriptions").update({"plan_id": pro}).eq("organization_id", org.org_id).execute()


def test_project_rules_and_settings_hidden_from_non_team_members(service, org, pm, outsider):
    project = create(pm.client, service, org, name="Quiet Ridge").json()
    for path in (f"/approvals/rules?project_id={project['id']}", f"/settings?project_id={project['id']}"):
        assert api.get(path, headers=headers(outsider.client)).status_code == 404, path
        assert api.get(path, headers=headers(pm.client)).status_code == 200, path
        assert api.get(path, headers=headers(org.client)).status_code == 200, path  # Admin: View all projects
