"""Cross-tenant tests for the organization endpoints and per-tenant numbering.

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


def formats_by_key(response) -> dict:
    assert response.status_code == 200, response.text
    return {row["counter_key"]: row for row in response.json()}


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

def test_numbering_lists_every_counter_key(x):
    formats = formats_by_key(api.get("/organizations/numbering", headers=headers(x.client)))
    assert {"contract", "change_order", "addendum", "purchase_order", "invoice"} <= set(formats)
    assert formats["contract"]["scope"] == "organization"
    assert formats["change_order"]["scope"] == "contract"


def test_numbering_update_changes_only_own_organization(x, y, service):
    before_y = formats_by_key(api.get("/organizations/numbering", headers=headers(y.client)))

    updated = api.patch("/organizations/numbering", headers=headers(x.client), json={
        "organization_id": y.org_id,  # must be ignored
        "formats": [{"counter_key": "contract", "prefix": "xcon", "padding": 6}],
    })
    after_x = formats_by_key(updated)
    assert (after_x["contract"]["prefix"], after_x["contract"]["padding"]) == ("XCON", 6)

    assert formats_by_key(api.get("/organizations/numbering", headers=headers(y.client))) == before_y
    # Scoped to this test's tenants: earlier runs leave their own XCON rows behind.
    owners = (service.table("organization_numbering_formats").select("organization_id")
              .eq("counter_key", "contract").eq("prefix", "XCON")
              .in_("organization_id", [x.org_id, y.org_id]).execute().data)
    assert {row["organization_id"] for row in owners} == {x.org_id}


def test_numbering_rejects_unknown_key_and_duplicates(x):
    unknown = api.patch("/organizations/numbering", headers=headers(x.client),
                        json={"formats": [{"counter_key": "nope", "prefix": "N", "padding": 3}]})
    assert unknown.status_code == 422
    duplicate = api.patch("/organizations/numbering", headers=headers(x.client), json={"formats": [
        {"counter_key": "invoice", "prefix": "A", "padding": 3},
        {"counter_key": "invoice", "prefix": "B", "padding": 3},
    ]})
    assert duplicate.status_code == 422


def test_numbers_are_per_organization_and_formatted(x, y, service):
    def next_number(tenant, key="purchase_order"):
        return service.rpc("fn_next_document_number", {
            "p_organization_id": tenant.org_id, "p_counter_key": key, "p_scope_id": tenant.org_id,
        }).execute().data

    def formatted(tenant, key, value):
        return service.rpc("fn_format_document_number", {
            "p_organization_id": tenant.org_id, "p_counter_key": key, "p_value": value,
        }).execute().data

    first_x = next_number(x)
    assert next_number(x) == first_x + 1
    assert next_number(y) == 1  # y's sequence is independent of x's

    api.patch("/organizations/numbering", headers=headers(x.client),
              json={"formats": [{"counter_key": "invoice", "prefix": "XI", "padding": 4}]})
    assert formatted(x, "invoice", 12) == "XI-0012"
    assert formatted(y, "invoice", 12) == "INV-00012"  # y still on the platform default
    assert formatted(x, "invoice", 123456) == "XI-123456"  # never truncated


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


def test_clients_cannot_touch_counters_or_formats(x, y):
    try:
        counters = x.client.table("document_counters").select("*").execute().data
        assert counters == []
    except APIError:
        pass  # no access at all is also isolated
    assert x.client.table("organization_numbering_formats").select("organization_id") \
        .eq("organization_id", y.org_id).execute().data == []
    with pytest.raises(APIError):
        x.client.table("organization_numbering_formats").insert(
            {"organization_id": x.org_id, "counter_key": "addendum", "prefix": "HACK", "padding": 3}
        ).execute()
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
