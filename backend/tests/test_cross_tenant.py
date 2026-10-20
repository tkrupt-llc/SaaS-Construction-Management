import re

import pytest
from postgrest.exceptions import APIError

from conftest import SCHEMA_FILE


def _tenant_tables() -> list[str]:
    """Every table with an organization_id column, in the schema file and in
    every migration applied after it."""
    sources = [SCHEMA_FILE, *sorted((SCHEMA_FILE.parent / "migrations").glob("*.sql"))]
    tables = []
    for path in sources:
        for block in path.read_text().split("CREATE TABLE ")[1:]:
            name = block.split("(", 1)[0].strip().removeprefix("public.")
            body = block.split("\n);", 1)[0]
            if re.search(r"\borganization_id\b", body) and name not in tables:
                tables.append(name)
    return tables


def test_sees_only_own_organization(tenant_a, tenant_b):
    rows = tenant_a.client.table("organizations").select("id").execute().data
    assert [r["id"] for r in rows] == [tenant_a.org_id]


def test_sees_only_own_projects(tenant_a, tenant_b):
    rows = tenant_a.client.table("projects").select("id").execute().data
    ids = {r["id"] for r in rows}
    assert tenant_a.project_id in ids
    assert tenant_b.project_id not in ids


def test_cannot_read_other_project_by_id(tenant_a, tenant_b):
    rows = tenant_a.client.table("projects").select("*").eq("id", tenant_b.project_id).execute().data
    assert rows == []


def test_cannot_insert_into_other_org(tenant_a, tenant_b):
    with pytest.raises(APIError):
        tenant_a.client.table("projects").insert(
            {"organization_id": tenant_b.org_id, "name": "intrusion", "created_by": tenant_a.user_id}
        ).execute()


def test_clients_cannot_write_at_all(tenant_a):
    # Plan: reads under RLS, ALL writes go through the backend (service_role).
    with pytest.raises(APIError):
        tenant_a.client.table("projects").insert(
            {"organization_id": tenant_a.org_id, "name": "direct write", "created_by": tenant_a.user_id}
        ).execute()


def test_cannot_update_other_org(tenant_a, tenant_b, service):
    try:
        tenant_a.client.table("projects").update({"name": "hacked"}).eq("id", tenant_b.project_id).execute()
    except APIError:
        pass  # permission denied is also a pass
    name = service.table("projects").select("name").eq("id", tenant_b.project_id).execute().data[0]["name"]
    assert name != "hacked"


def test_anon_reads_nothing(anon, tenant_a):
    for table in ("organizations", "projects", "memberships"):
        try:
            assert anon.table(table).select("*").execute().data == []
        except APIError:
            pass  # permission denied is also a pass


def test_client_cannot_call_service_only_function(tenant_a):
    with pytest.raises(APIError):
        tenant_a.client.rpc(
            "fn_create_organization",
            {"p_name": "x", "p_slug": "x-evil", "p_timezone": "UTC", "p_admin_user_id": tenant_a.user_id},
        ).execute()


@pytest.mark.parametrize("table", _tenant_tables())
def test_no_rows_leak_from_other_org(table, tenant_a, tenant_b):
    """Sweep: tenant A must never see rows owned by tenant B, on every tenant table.
    Meaningful only for tables where B has rows; add seed data as modules are built."""
    try:
        rows = tenant_a.client.table(table).select("organization_id").eq("organization_id", tenant_b.org_id).execute().data
    except APIError:
        return  # no access at all is also isolated
    assert rows == []