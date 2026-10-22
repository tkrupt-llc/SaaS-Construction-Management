"""Cross-tenant tests for the organization endpoints and per-organization numbering sequences.

Uses its own tenants (x, y): the session tenants are changed by earlier tests
(tenant B joins tenant A and switches its active organization)."""
import uuid
from concurrent.futures import ThreadPoolExecutor

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError
from supabase import create_client

from conftest import ANON, SERVICE, URL, _make_tenant

from app.main import app

api = TestClient(app)


def headers(client) -> dict:
    return {"Authorization": f"Bearer {client.auth.get_session().access_token}"}


@pytest.fixture(scope="module")
def x(service):
    return _make_tenant(service, "x")


@pytest.fixture(scope="module")
def y(service):
    return _make_tenant(service, "y")


@pytest.fixture
def bare(service):
    """A new organization with no financial records, so its currency may change."""
    tag = uuid.uuid4().hex[:8]
    email, password = f"bare-{tag}@example.com", uuid.uuid4().hex + "Aa1!"
    user = service.auth.admin.create_user({"email": email, "password": password, "email_confirm": True}).user
    org = service.rpc("fn_create_organization", {
        "p_name": f"Bare {tag}", "p_slug": f"bare-{tag}", "p_timezone": "UTC", "p_admin_user_id": user.id,
    }).execute().data[0]
    client = create_client(URL, ANON)
    client.auth.sign_in_with_password({"email": email, "password": password})
    return org["id"], client


# --- Members, organization list, switching -----------------------------------

def test_members_list_only_own_organization(x, y):
    for tenant in (x, y):
        members = api.get("/organizations/members", headers=headers(tenant.client))
        assert members.status_code == 200, members.text
        assert {m["user_id"] for m in members.json()} == {tenant.user_id}

    # A client-supplied organization is ignored.
    spoofed = api.get(f"/organizations/members?organization_id={y.org_id}", headers=headers(x.client))
    assert {m["user_id"] for m in spoofed.json()} == {x.user_id}


def test_organization_list_shows_only_own(x, y):
    listed = api.get("/organizations", headers=headers(x.client))
    assert listed.status_code == 200, listed.text
    assert {o["organization_id"] for o in listed.json()} == {x.org_id}


def test_cannot_switch_into_other_organization(x, y):
    response = api.put("/organizations/active", headers=headers(x.client), json={"organization_id": y.org_id})
    assert response.status_code == 404
    assert api.get("/me", headers=headers(x.client)).json()["organization_id"] == x.org_id


# --- Numbering ---------------------------------------------------------------
# One scheme for every organization (document_counter_types); each organization
# still has its own sequences.

def next_number(service, tenant, key, scope_id=None):
    return service.rpc("fn_next_document_number", {
        "p_organization_id": tenant.org_id, "p_counter_key": key, "p_scope_id": scope_id or tenant.org_id,
    }).execute().data


def formatted(service, tenant, key, value):
    return service.rpc("fn_format_document_number", {
        "p_organization_id": tenant.org_id, "p_counter_key": key, "p_value": value,
    }).execute().data


def test_numbering_endpoints_are_gone(x):
    assert api.get("/organizations/numbering", headers=headers(x.client)).status_code in (404, 405)
    assert api.patch("/organizations/numbering", headers=headers(x.client), json={}).status_code in (404, 405)


def test_every_organization_uses_the_same_format(x, y, service):
    scheme = {row["key"]: row for row in service.table("document_counter_types").select("*").execute().data}
    assert {"contract", "change_order", "addendum"} <= set(scheme)
    for key in ("contract", "change_order", "addendum"):
        expected = scheme[key]["default_prefix"] + "-" + "7".rjust(scheme[key]["default_padding"], "0")
        assert formatted(service, x, key, 7) == formatted(service, y, key, 7) == expected
    assert formatted(service, x, "contract", 123456) == "CON-123456"  # never truncated


def test_sequences_are_per_organization(x, y, service):
    first_x = next_number(service, x, "purchase_order")
    assert next_number(service, x, "purchase_order") == first_x + 1
    assert next_number(service, y, "purchase_order") == 1  # y's sequence is independent of x's


def test_scoped_sequences_restart_per_scope(x, service):
    contract_a, contract_b = str(uuid.uuid4()), str(uuid.uuid4())
    assert next_number(service, x, "change_order", contract_a) == 1
    assert next_number(service, x, "change_order", contract_a) == 2
    assert next_number(service, x, "change_order", contract_b) == 1


def test_next_number_is_concurrency_safe(x):
    def take(_):
        client = create_client(URL, SERVICE)
        return client.rpc("fn_next_document_number", {
            "p_organization_id": x.org_id, "p_counter_key": "invoice", "p_scope_id": x.org_id,
        }).execute().data

    with ThreadPoolExecutor(max_workers=10) as pool:
        numbers = list(pool.map(take, range(20)))
    assert len(set(numbers)) == 20
    assert sorted(numbers) == list(range(min(numbers), min(numbers) + 20))


def test_clients_cannot_touch_counters_or_scheme(x, y):
    try:
        counters = x.client.table("document_counters").select("*").execute().data
        assert counters == []
    except APIError:
        pass  # no access at all is also isolated
    with pytest.raises(APIError):
        x.client.table("document_counter_types").update({"default_prefix": "HACK"}).eq("key", "contract").execute()
    with pytest.raises(APIError):
        x.client.rpc("fn_next_document_number", {
            "p_organization_id": y.org_id, "p_counter_key": "contract", "p_scope_id": y.org_id,
        }).execute()


# --- Currency ----------------------------------------------------------------

def test_currency_change_is_scoped(bare, y):
    bare_org, bare_client = bare
    before_y = api.get("/organizations/me", headers=headers(y.client)).json()["currency"]

    changed = api.patch("/organizations/me", headers=headers(bare_client), json={"currency": "eur"})
    assert changed.status_code == 200, changed.text
    assert changed.json()["id"] == bare_org
    assert changed.json()["currency"] == "EUR"
    assert api.get("/organizations/me", headers=headers(y.client)).json()["currency"] == before_y


def test_currency_rejects_invalid_code(bare):
    _, client = bare
    assert api.patch("/organizations/me", headers=headers(client), json={"currency": "EURO"}).status_code == 422


def test_currency_locked_once_financial_records_exist(x):
    if "funding_sources" not in x.seeded:
        pytest.skip(f"funding source seed failed: {x.seed_errors.get('funding_sources')}")
    current = api.get("/organizations/me", headers=headers(x.client)).json()["currency"]
    other = "EUR" if current != "EUR" else "GBP"
    response = api.patch("/organizations/me", headers=headers(x.client), json={"currency": other})
    assert response.status_code == 409, response.text
    assert api.get("/organizations/me", headers=headers(x.client)).json()["currency"] == current
