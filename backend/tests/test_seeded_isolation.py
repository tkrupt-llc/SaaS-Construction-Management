"""Isolation with real data: each tenant owns one row in these tables.
A must see its OWN row (proves the read path works) and none of B's (proves isolation)."""
import pytest

SEEDED_TABLES = ["vendors", "vendor_contacts", "holidays", "cost_codes",
                 "opportunities", "funding_sources", "lessons_learned", "tasks"]


@pytest.mark.parametrize("table", SEEDED_TABLES)
def test_sees_own_row_but_not_others(table, tenant_a, tenant_b):
    for t in (tenant_a, tenant_b):
        if table not in t.seeded:
            pytest.fail(f"could not seed {table}: {t.seed_errors.get(table)}")

    rows = tenant_a.client.table(table).select("organization_id").execute().data
    orgs = {r["organization_id"] for r in rows}
    assert tenant_a.org_id in orgs, f"A cannot read its own {table} row"
    assert tenant_b.org_id not in orgs, f"A can see B's {table} data"


@pytest.mark.parametrize("table", SEEDED_TABLES)
def test_cannot_modify_other_tenants_row(table, tenant_a, tenant_b, service):
    from postgrest.exceptions import APIError
    if table not in tenant_b.seeded:
        pytest.skip("not seeded")
    before = service.table(table).select("*").eq("organization_id", tenant_b.org_id).execute().data
    try:
        tenant_a.client.table(table).delete().eq("organization_id", tenant_b.org_id).execute()
    except APIError:
        pass  # permission denied is also a pass
    after = service.table(table).select("*").eq("organization_id", tenant_b.org_id).execute().data
    assert len(after) == len(before) > 0
