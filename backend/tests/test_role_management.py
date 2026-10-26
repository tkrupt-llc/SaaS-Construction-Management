"""Phase 2 (Task 2.3): creating, editing and deleting roles; changing members' roles
and removing members. Uses its own tenants because it changes roles and memberships."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, create_role, headers

from app.main import app

api = TestClient(app)


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "m")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "n")


@pytest.fixture(scope="module", autouse=True)
def viewer_role(service, org):
    """A read-only custom role the member tests move people in and out of."""
    create_role(service, org.org_id, "viewer", ["members.view"])


def roles_by_key(tenant) -> dict:
    return {r["key"]: r for r in api.get("/roles", headers=headers(tenant.client)).json()}


def me(member) -> dict:
    return api.get("/me", headers=headers(member.client)).json()


# --- Roles -------------------------------------------------------------------

def test_admin_creates_edits_and_deletes_a_role(org):
    h = headers(org.client)
    created = api.post("/roles", headers=h, json={
        "name": "Cost Controller", "description": "Budgets and costs", "permissions": ["members.view"],
    })
    assert created.status_code == 201, created.text
    role = created.json()
    assert role["key"] == "cost_controller" and role["permissions"] == ["members.view"]
    assert role["member_count"] == 0 and role["is_system"] is False

    updated = api.patch(f"/roles/{role['id']}", headers=h, json={
        "name": "Cost Control", "permissions": ["members.view", "audit.view"],
    })
    assert updated.status_code == 200, updated.text
    assert updated.json()["name"] == "Cost Control"
    assert updated.json()["key"] == "cost_controller"  # the key never changes
    assert updated.json()["permissions"] == ["audit.view", "members.view"]

    assert api.delete(f"/roles/{role['id']}", headers=h).status_code == 204
    assert "cost_controller" not in roles_by_key(org)


def test_role_validation(org):
    h = headers(org.client)
    assert api.post("/roles", headers=h, json={"name": "Project Manager"}).status_code == 409  # name taken
    assert api.post("/roles", headers=h, json={"name": "X", "permissions": ["nope.nothing"]}).status_code == 422
    assert api.post("/roles", headers=h, json={"name": "  "}).status_code == 422


def test_builtin_admin_role_is_read_only(org):
    admin = roles_by_key(org)["admin"]
    h = headers(org.client)
    assert api.patch(f"/roles/{admin['id']}", headers=h, json={"permissions": ["members.view"]}).status_code == 409
    assert api.delete(f"/roles/{admin['id']}", headers=h).status_code == 409


def test_role_in_use_cannot_be_deleted(service, org):
    add_member(service, org.org_id, "project_manager")
    pm = roles_by_key(org)["project_manager"]
    response = api.delete(f"/roles/{pm['id']}", headers=headers(org.client))
    assert response.status_code == 409
    assert "move them to another role" in response.json()["detail"]


def test_editing_a_role_changes_members_access(service, org):
    create_role(service, org.org_id, "support", ["members.view"])
    member = add_member(service, org.org_id, "support")
    assert me(member)["permissions"] == ["members.view"]
    role = roles_by_key(org)["support"]
    api.patch(f"/roles/{role['id']}", headers=headers(org.client), json={"permissions": ["members.view", "members.invite"]})
    assert me(member)["permissions"] == ["members.invite", "members.view"]
    assert api.get("/invitations", headers=headers(member.client)).status_code == 200


def test_role_manager_cannot_grant_permissions_they_lack(service, org):
    create_role(service, org.org_id, "role_admin", ["roles.manage", "members.view"])
    manager = add_member(service, org.org_id, "role_admin")
    h = headers(manager.client)
    assert api.post("/roles", headers=h, json={"name": "Limited", "permissions": ["members.view"]}).status_code == 201
    assert api.post("/roles", headers=h, json={"name": "Too strong", "permissions": ["organization.manage"]}).status_code == 403
    # Nor edit a role that already holds more than they do.
    pm_role = roles_by_key(org)["project_manager"]
    api.patch(f"/roles/{pm_role['id']}", headers=headers(org.client), json={"permissions": ["members.view", "audit.view"]})
    assert api.patch(f"/roles/{pm_role['id']}", headers=h, json={"name": "PM"}).status_code == 403


def test_without_roles_manage_roles_are_read_only(service, org):
    viewer = add_member(service, org.org_id, "viewer")
    h = headers(viewer.client)
    assert api.get("/roles", headers=h).status_code == 200
    assert api.post("/roles", headers=h, json={"name": "Mine"}).status_code == 403


# --- Members -----------------------------------------------------------------

def test_admin_changes_a_members_role(service, org):
    member = add_member(service, org.org_id, "viewer")
    response = api.patch(f"/organizations/members/{member.user_id}", headers=headers(org.client), json={"role": "project_manager"})
    assert response.status_code == 200, response.text
    assert response.json()["role_name"] == "Project Manager"
    assert me(member)["role"] == "project_manager"


def test_member_role_rules(service, org):
    h = headers(org.client)
    member = add_member(service, org.org_id, "viewer")
    assert api.patch(f"/organizations/members/{member.user_id}", headers=h, json={"role": "ghost"}).status_code == 422
    assert api.patch(f"/organizations/members/{org.user_id}", headers=h, json={"role": "viewer"}).status_code == 409  # own role
    assert api.patch(f"/organizations/members/{uuid.uuid4()}", headers=h, json={"role": "viewer"}).status_code == 404


def test_member_manager_cannot_outrank_themselves(service, org):
    create_role(service, org.org_id, "people_lead", ["members.view", "members.manage"])
    lead = add_member(service, org.org_id, "people_lead")
    viewer = add_member(service, org.org_id, "viewer")
    h = headers(lead.client)
    # Can move a viewer between roles they fully hold...
    assert api.patch(f"/organizations/members/{viewer.user_id}", headers=h, json={"role": "people_lead"}).status_code == 200
    # ...but cannot make anyone an admin, or touch an admin.
    assert api.patch(f"/organizations/members/{viewer.user_id}", headers=h, json={"role": "admin"}).status_code == 403
    assert api.patch(f"/organizations/members/{org.user_id}", headers=h, json={"role": "viewer"}).status_code == 403
    assert api.delete(f"/organizations/members/{org.user_id}", headers=h).status_code == 403


def test_removing_a_member_ends_their_access(service, org):
    member = add_member(service, org.org_id, "viewer")
    assert me(member)["organization_id"] == org.org_id
    assert api.delete(f"/organizations/members/{member.user_id}", headers=headers(org.client)).status_code == 204
    assert api.get("/me", headers=headers(member.client)).status_code == 403
    members = {m["user_id"] for m in api.get("/organizations/members", headers=headers(org.client)).json()}
    assert member.user_id not in members


def test_cannot_remove_yourself_or_the_last_admin(service, org):
    h = headers(org.client)
    assert api.delete(f"/organizations/members/{org.user_id}", headers=h).status_code == 409
    # A second admin cannot demote the only other admin to leave none... but two admins can demote each other.
    second = add_member(service, org.org_id, "admin")
    assert api.patch(f"/organizations/members/{second.user_id}", headers=h, json={"role": "viewer"}).status_code == 200
    assert api.patch(f"/organizations/members/{org.user_id}", headers=headers(second.client), json={"role": "viewer"}).status_code == 403


def test_deleting_a_role_removes_only_inactive_memberships(service, org):
    create_role(service, org.org_id, "temp_role", ["members.view"])
    member = add_member(service, org.org_id, "temp_role")
    role = roles_by_key(org)["temp_role"]
    assert api.delete(f"/roles/{role['id']}", headers=headers(org.client)).status_code == 409  # still in use
    api.delete(f"/organizations/members/{member.user_id}", headers=headers(org.client))
    assert api.delete(f"/roles/{role['id']}", headers=headers(org.client)).status_code == 204


# --- Isolation ---------------------------------------------------------------

def test_cannot_manage_another_organizations_roles_or_members(service, org, other):
    their_role = roles_by_key(other)["project_manager"]
    h = headers(org.client)
    assert api.patch(f"/roles/{their_role['id']}", headers=h, json={"name": "Taken over"}).status_code == 404
    assert api.delete(f"/roles/{their_role['id']}", headers=h).status_code == 404
    assert api.patch(f"/organizations/members/{other.user_id}", headers=h, json={"role": "project_manager"}).status_code == 404
    assert api.delete(f"/organizations/members/{other.user_id}", headers=h).status_code == 404
    assert roles_by_key(other)["project_manager"]["name"] == "Project Manager"
