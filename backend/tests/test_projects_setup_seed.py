"""Task 7.1 (1/9): project setup tables, starter data and project permissions."""
import pytest

from conftest import _make_tenant

TYPES = [
    ("Raw land acquisition", ["Acquisition and due diligence", "Entitlements"]),
    ("Horizontal land development", ["Site preparation", "Infrastructure", "Plot handover"]),
    ("Vertical residential development", ["Site and infrastructure works", "Building construction"]),
    ("Commercial development", ["Site and infrastructure works", "Building construction", "Fit-out"]),
    ("Infrastructure development", ["Enabling works", "Main works"]),
    ("Renovation or redevelopment", ["Strip-out and demolition", "Renovation works"]),
    ("General contracting", ["Construction"]),
]
ROLES = [("project_manager", "Project manager", True), ("construction_manager", "Construction manager", False),
         ("procurement_manager", "Procurement manager", False), ("cost_controller", "Cost controller", False),
         ("site_engineer", "Site engineer", False), ("consultant", "Consultant", False)]
PERMISSIONS = {"projects.view_all", "projects.manage_all", "projects.create", "projects.setup"}


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "ps")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "pt")


def setup_of(service, org_id):
    types = (service.table("project_types").select("id,name,is_active").eq("organization_id", org_id)
             .order("sort_order").execute().data)
    phases = {t["id"]: [p["name"] for p in service.table("project_type_phases").select("name")
                        .eq("project_type_id", t["id"]).order("position").execute().data] for t in types}
    roles = (service.table("project_roles").select("key,name,manages_project,is_active").eq("organization_id", org_id)
             .order("sort_order").execute().data)
    return [(t["name"], phases[t["id"]]) for t in types], [(r["key"], r["name"], r["manages_project"]) for r in roles]


def test_new_organization_gets_starter_setup(service, org):
    types, roles = setup_of(service, org.org_id)
    assert types == TYPES
    assert roles == ROLES


def test_seeding_twice_adds_nothing(service, org):
    service.rpc("fn_seed_project_setup", {"p_organization_id": org.org_id}).execute()
    assert setup_of(service, org.org_id) == (TYPES, ROLES)


def test_project_permissions_and_defaults(service, org):
    catalog = {r["key"] for r in service.table("permissions").select("key").like("key", "projects.%").execute().data}
    assert catalog == PERMISSIONS
    held = {}
    for role in service.table("roles").select("id,key").eq("organization_id", org.org_id).execute().data:
        keys = {r["permission_key"] for r in service.table("role_permissions").select("permission_key")
                .eq("role_id", role["id"]).execute().data}
        held[role["key"]] = keys & PERMISSIONS
    assert held["admin"] == PERMISSIONS
    assert held["project_manager"] == {"projects.create"}


def test_other_organizations_cannot_read_setup(service, org, other):
    assert other.client.table("project_types").select("id").eq("organization_id", org.org_id).execute().data == []
    assert other.client.table("project_roles").select("id").eq("organization_id", org.org_id).execute().data == []
    assert org.client.table("project_types").select("id").eq("organization_id", org.org_id).execute().data != []
