"""Phase 2: organization-defined roles, the permission matrix and its enforcement.

Uses its own tenant so role and membership changes here cannot affect other tests."""
import uuid
from dataclasses import dataclass

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError
from supabase import Client, create_client

from conftest import ANON, URL, _make_tenant

from app.main import app

api = TestClient(app)


@dataclass
class Member:
    user_id: str
    email: str
    client: Client


def headers(client) -> dict:
    return {"Authorization": f"Bearer {client.auth.get_session().access_token}"}


def new_user(service, label: str) -> tuple[str, str, Client]:
    email, password = f"{label}-{uuid.uuid4().hex[:8]}@example.com", uuid.uuid4().hex + "Aa1!"
    user = service.auth.admin.create_user({"email": email, "password": password, "email_confirm": True}).user
    client = create_client(URL, ANON)
    client.auth.sign_in_with_password({"email": email, "password": password})
    return user.id, email, client


def add_member(service, org_id: str, role: str) -> Member:
    user_id, email, client = new_user(service, role.replace("_", "-"))
    service.table("memberships").insert({"organization_id": org_id, "user_id": user_id, "role": role}).execute()
    return Member(user_id, email, client)


def create_role(service, org_id: str, key: str, permissions: list[str]) -> str:
    role = service.table("roles").insert({"organization_id": org_id, "key": key, "name": key.replace("_", " ").title()}).execute().data[0]
    service.table("role_permissions").insert(
        [{"role_id": role["id"], "organization_id": org_id, "permission_key": p} for p in permissions]
    ).execute()
    return role["id"]


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "r")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "s")


@pytest.fixture(scope="module")
def catalog(service) -> set[str]:
    return {row["key"] for row in service.table("permissions").select("key").execute().data}


@pytest.fixture(scope="module")
def viewer(service, org):
    """A read-only custom role: no longer a starter role, so the tests create it."""
    create_role(service, org.org_id, "viewer", ["members.view"])
    return add_member(service, org.org_id, "viewer")


@pytest.fixture(scope="module")
def coordinator(service, org):
    """A custom role that may see members and invite, but not manage the organization."""
    create_role(service, org.org_id, "coordinator", ["members.view", "members.invite"])
    return add_member(service, org.org_id, "coordinator")


# --- Defaults ------------------------------------------------------------------

def test_new_organization_gets_default_roles(org, catalog):
    roles = {r["key"]: r for r in api.get("/roles", headers=headers(org.client)).json()}
    assert {"admin", "project_manager"} <= set(roles)   # plus the starter roles (test_starter_roles.py)
    assert roles["admin"]["is_system"] is True
    assert set(roles["admin"]["permissions"]) == catalog
    assert roles["project_manager"]["permissions"] == ["members.view", "projects.create"]


def test_me_reports_effective_permissions(org, viewer, catalog):
    assert set(api.get("/me", headers=headers(org.client)).json()["permissions"]) == catalog
    me = api.get("/me", headers=headers(viewer.client)).json()
    assert me["role"] == "viewer" and me["permissions"] == ["members.view"]
    profile = api.get("/organizations/me", headers=headers(viewer.client)).json()
    assert profile["membership"]["role_name"] == "Viewer"
    assert profile["membership"]["permissions"] == ["members.view"]


def test_permission_catalog_is_listed(org, catalog):
    listed = api.get("/permissions", headers=headers(org.client)).json()
    assert {p["key"] for p in listed} == catalog
    assert all(p["module"] and p["label"] for p in listed)


# --- Enforcement ---------------------------------------------------------------

def test_viewer_is_denied_management_actions(viewer):
    h = headers(viewer.client)
    assert api.get("/organizations/members", headers=h).status_code == 200
    assert api.patch("/organizations/me", headers=h, json={"name": "Hijacked"}).status_code == 403
    assert api.get("/invitations", headers=h).status_code == 403
    assert api.post("/invitations", headers=h, json={"email": "x@example.com"}).status_code == 403


def test_custom_role_grants_exactly_its_permissions(coordinator, viewer):
    h = headers(coordinator.client)
    assert api.get("/invitations", headers=h).status_code == 200
    invited = api.post("/invitations", headers=h, json={"email": f"v-{uuid.uuid4().hex[:8]}@example.com", "role": "viewer"})
    assert invited.status_code == 201, invited.text
    assert api.patch("/organizations/me", headers=h, json={"name": "Nope"}).status_code == 403


def test_cannot_invite_into_a_role_with_more_permissions(coordinator):
    response = api.post("/invitations", headers=headers(coordinator.client),
                        json={"email": f"esc-{uuid.uuid4().hex[:8]}@example.com", "role": "admin"})
    assert response.status_code == 403
    assert "permissions you don't have" in response.json()["detail"]


def test_invite_with_unknown_role_is_rejected(org):
    response = api.post("/invitations", headers=headers(org.client),
                        json={"email": f"u-{uuid.uuid4().hex[:8]}@example.com", "role": "ghost"})
    assert response.status_code == 422


def test_accepted_invitation_grants_the_custom_role(service, org, coordinator):
    user_id, email, client = new_user(service, "joiner")
    invite = api.post("/invitations", headers=headers(org.client), json={"email": email, "role": "coordinator"})
    assert invite.status_code == 201, invite.text
    accepted = api.post("/invitations/accept", headers=headers(client), json={"token": invite.json()["token"]})
    assert accepted.status_code == 200, accepted.text
    assert accepted.json()["role"] == "coordinator"
    me = api.get("/me", headers=headers(client)).json()
    assert me["organization_id"] == org.org_id
    assert sorted(me["permissions"]) == ["members.invite", "members.view"]


def test_database_functions_check_permissions_directly(service, org, viewer):
    """Direct calls to the invitation functions are refused for a role without members.invite."""
    with pytest.raises(APIError):
        service.rpc("fn_create_invitation", {
            "p_organization_id": org.org_id, "p_email": "direct@example.com", "p_role": "viewer",
            "p_token_hash": uuid.uuid4().hex, "p_invited_by": viewer.user_id, "p_valid_days": 7,
        }).execute()


# --- Built-in role and matrix integrity ------------------------------------------

def test_builtin_admin_role_is_protected(service, org):
    admin = service.table("roles").select("id").eq("organization_id", org.org_id).eq("key", "admin").execute().data[0]
    with pytest.raises(APIError):
        service.table("roles").delete().eq("id", admin["id"]).execute()
    with pytest.raises(APIError):
        service.table("roles").update({"name": "Owner"}).eq("id", admin["id"]).execute()
    with pytest.raises(APIError):
        service.table("role_permissions").delete().eq("role_id", admin["id"]).eq("permission_key", "roles.manage").execute()


def test_role_keys_cannot_change(service, org):
    with pytest.raises(APIError):
        service.table("roles").update({"key": "pm"}).eq("organization_id", org.org_id).eq("key", "project_manager").execute()


def test_role_in_use_cannot_be_deleted(service, org, viewer):
    with pytest.raises(APIError):
        service.table("roles").delete().eq("organization_id", org.org_id).eq("key", "viewer").execute()


def test_membership_role_must_exist_in_the_organization(service, org, other):
    user_id, _, _ = new_user(service, "norole")
    with pytest.raises(APIError):
        service.table("memberships").insert({"organization_id": org.org_id, "user_id": user_id, "role": "ghost"}).execute()
    # A custom role of one organization is not valid in another.
    with pytest.raises(APIError):
        service.table("memberships").insert({"organization_id": other.org_id, "user_id": user_id, "role": "coordinator"}).execute()


def test_new_catalog_permission_is_granted_to_admins(service, org):
    key = "probe." + "".join(c for c in uuid.uuid4().hex if c.isalpha())[:8].ljust(3, "x")
    service.table("permissions").insert({"key": key, "module": "Test", "label": "Probe", "description": "Test only."}).execute()
    try:
        perms = api.get("/me", headers=headers(org.client)).json()["permissions"]
        assert key in perms
    finally:
        service.table("permissions").delete().eq("key", key).execute()


# --- Isolation -------------------------------------------------------------------

def test_roles_are_isolated_between_organizations(service, org, other, coordinator):
    own = {r["id"] for r in api.get("/roles", headers=headers(org.client)).json()}
    theirs = {r["id"] for r in api.get("/roles", headers=headers(other.client)).json()}
    assert own and theirs and not (own & theirs)
    assert "coordinator" not in {r["key"] for r in api.get("/roles", headers=headers(other.client)).json()}
    # Row-level security: a signed-in client sees only its own organization's roles.
    rows = other.client.table("roles").select("organization_id").execute().data
    assert {r["organization_id"] for r in rows} == {other.org_id}


def test_rls_follows_permissions(service, org, viewer):
    api.post("/invitations", headers=headers(org.client), json={"email": f"rls-{uuid.uuid4().hex[:8]}@example.com"})
    # Admin holds members.invite: sees invitations. Viewer does not.
    assert org.client.table("organization_invitations").select("id").eq("organization_id", org.org_id).execute().data
    assert viewer.client.table("organization_invitations").select("id").execute().data == []
    # Viewer holds members.view: sees coworkers' memberships.
    visible = {m["user_id"] for m in viewer.client.table("memberships").select("user_id").execute().data}
    assert org.user_id in visible and viewer.user_id in visible
