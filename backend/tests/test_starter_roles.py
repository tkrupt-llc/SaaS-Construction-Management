"""The flow's company roles: every company starts with them, with today's permissions."""
import uuid

import pytest
from fastapi.testclient import TestClient

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)

EXPECTED = {
    "executive": {"members.view", "projects.view_all", "audit.view", "opportunities.view_all"},
    "development_manager": {"members.view", "projects.view_all", "projects.create", "opportunities.manage"},
    "procurement_manager": {"members.view", "projects.view_all", "vendors.manage", "templates.manage"},
    "cost_controller": {"members.view", "projects.view_all", "cost_codes.manage"},
    "finance_manager": {"members.view", "projects.view_all", "cost_codes.manage", "payments.manage",
                        "opportunities.view_all"},
    "site_engineer": {"members.view"},
    "auditor": {"members.view", "projects.view_all", "audit.view", "opportunities.view_all"},
}


@pytest.fixture()
def org(service):
    return _make_tenant(service, "sr")


def permissions(service, org) -> dict[str, set[str]]:
    roles = service.table("roles").select("id,key,is_system").eq("organization_id", org.org_id).execute().data
    grants = service.table("role_permissions").select("role_id,permission_key").eq("organization_id", org.org_id).execute().data
    return {r["key"]: {g["permission_key"] for g in grants if g["role_id"] == r["id"]} for r in roles}


def test_new_company_gets_the_starter_roles(service, org):
    found = permissions(service, org)
    for key, perms in EXPECTED.items():
        assert found[key] == perms, key
    assert {"admin", "project_manager"} <= set(found)
    assert found["project_manager"] == {"members.view", "projects.create"}
    # Nobody new can manage the company or its people.
    admin_only = {"organization.manage", "security.manage", "billing.manage", "members.manage", "members.invite",
                  "roles.manage", "projects.manage_all", "projects.setup"}
    for key in EXPECTED:
        assert not (found[key] & admin_only), key


def test_seeding_again_changes_nothing(service, org):
    before = permissions(service, org)
    service.rpc("fn_seed_starter_roles", {"p_organization_id": org.org_id}).execute()
    assert permissions(service, org) == before


def test_a_company_role_with_the_same_name_is_kept(service, org):
    auditor = service.table("roles").select("id").eq("organization_id", org.org_id).eq("key", "auditor").execute().data[0]
    service.table("role_permissions").delete().eq("role_id", auditor["id"]).execute()
    service.table("roles").delete().eq("id", auditor["id"]).execute()
    service.table("roles").insert({"organization_id": org.org_id, "key": "our_auditor", "name": "auditor",
                                   "description": "Ours"}).execute()
    service.rpc("fn_seed_starter_roles", {"p_organization_id": org.org_id}).execute()
    keys = {r["key"] for r in service.table("roles").select("key").eq("organization_id", org.org_id).execute().data}
    assert "auditor" not in keys and "our_auditor" in keys


def test_starter_roles_can_be_invited(service, org):
    listed = {r["key"] for r in api.get("/roles", headers=headers(org.client)).json()}
    assert set(EXPECTED) <= listed
    made = api.post("/invitations", headers=headers(org.client),
                    json={"email": f"exec-{uuid.uuid4().hex[:6]}@example.com", "role": "executive"})
    assert made.status_code in (200, 201), made.text
    # A Project Manager may not invite someone into a role with permissions they lack.
    pm = add_member(service, org.org_id, "project_manager")
    blocked = api.post("/invitations", headers=headers(pm.client),
                       json={"email": f"aud-{uuid.uuid4().hex[:6]}@example.com", "role": "auditor"})
    assert blocked.status_code == 403
