"""Phase 3 (Tasks 3.1, 3.2): the settings registry and layered resolution.

A test-only setting, test.layered, is registered for the module's duration so
every level (plan, organization, project) can be exercised without depending
on a real module's rules. Contract-level values need a contract, which needs an
award; they are tested with the contracts module (Phase 8)."""
import uuid

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app

api = TestClient(app)
KEY = "test.layered"


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "g")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "h")


@pytest.fixture(scope="module")
def member(service, org):
    # Project Manager holds neither organization.manage nor security.manage.
    return add_member(service, org.org_id, "project_manager")


@pytest.fixture(scope="module", autouse=True)
def layered_setting(service):
    service.table("setting_definitions").upsert({
        "key": KEY, "module": "Test", "label": "Layered test value", "description": "Used by the settings tests.",
        "value_type": "number", "default_value": 10, "min_value": 0, "max_value": 100,
        "allowed_levels": ["organization", "project", "contract"], "edit_permission": "organization.manage",
    }).execute()
    yield
    service.table("setting_definitions").delete().eq("key", KEY).execute()  # values and plan values cascade


def setting(client, key: str, **params) -> dict:
    response = api.get("/settings", headers=headers(client), params=params)
    assert response.status_code == 200, response.text
    return next(s for s in response.json() if s["key"] == key)


def put(client, key: str, value, **scope):
    return api.put(f"/settings/{key}", headers=headers(client), json={"value": value, **scope})


def history(service, org_id: str, key: str) -> list[dict]:
    return (service.table("setting_value_history").select("level,old_value,new_value,changed_by")
            .eq("organization_id", org_id).eq("setting_key", key).order("changed_at").execute().data)


def test_registry_lists_every_setting_with_its_default(org, member):
    mfa = setting(org.client, "security.require_mfa")
    assert mfa["value"] is False and mfa["source"] == "platform"
    assert mfa["module"] == "Security" and mfa["allowed_levels"] == ["organization"]
    assert mfa["can_edit"] is True
    assert setting(member.client, "security.require_mfa")["can_edit"] is False  # may read, not edit
    assert setting(org.client, "vendor_links.reuse")["value"] == "until_deadline"


def test_organization_value_overrides_default_and_is_recorded(service, org):
    assert put(org.client, KEY, 25).json()["value"] == 25
    assert setting(org.client, KEY)["source"] == "organization"
    assert put(org.client, KEY, 30).status_code == 200

    reset = api.delete(f"/settings/{KEY}", headers=headers(org.client))
    assert reset.status_code == 200, reset.text
    assert (reset.json()["value"], reset.json()["source"]) == (10, "platform")

    assert [(h["old_value"], h["new_value"]) for h in history(service, org.org_id, KEY)] == [
        (None, 25), (25, 30), (30, None)]
    assert {h["changed_by"] for h in history(service, org.org_id, KEY)} == {org.user_id}


def test_values_are_validated_against_the_registry(org):
    assert put(org.client, KEY, 101).status_code == 422            # above max
    assert put(org.client, KEY, "ten").status_code == 422          # wrong type
    assert put(org.client, "vendor_links.valid_days", 2.5).status_code == 422   # not a whole number
    assert put(org.client, "vendor_links.valid_days", None).status_code == 422  # needs a value
    assert put(org.client, "vendor_links.reuse", "forever").status_code == 422  # not a listed option
    assert put(org.client, "no_such.setting", 1).status_code == 404
    no_limit = put(org.client, "security.session_max_hours", None)  # null is a value where allowed
    assert no_limit.status_code == 200 and no_limit.json()["source"] == "organization"


def test_a_setting_is_set_only_at_its_allowed_levels(org):
    response = put(org.client, "security.require_mfa", False, level="project", project_id=org.project_id)
    assert response.status_code == 422
    # A project-level value needs its project, and an organization value takes none.
    assert put(org.client, KEY, 5, level="project").status_code == 422
    assert put(org.client, KEY, 5, project_id=org.project_id).status_code == 422


def test_project_value_overrides_the_organization_for_that_project_only(service, org):
    second = service.table("projects").insert(
        {"organization_id": org.org_id, "name": "Second project", "created_by": org.user_id}).execute().data[0]["id"]
    assert put(org.client, KEY, 20).status_code == 200
    assert put(org.client, KEY, 5, level="project", project_id=org.project_id).status_code == 200

    here = setting(org.client, KEY, project_id=org.project_id)
    assert (here["value"], here["source"], here["level"]) == (5, "project", "project")
    elsewhere = setting(org.client, KEY, project_id=second)
    assert (elsewhere["value"], elsewhere["source"]) == (20, "organization")
    assert setting(org.client, KEY)["value"] == 20

    api.delete(f"/settings/{KEY}", headers=headers(org.client), params={"level": "project", "project_id": org.project_id})
    assert setting(org.client, KEY, project_id=org.project_id)["source"] == "organization"
    api.delete(f"/settings/{KEY}", headers=headers(org.client))


def test_plan_value_applies_when_the_organization_sets_none(service, org):
    plan_id = (service.table("subscriptions").select("plan_id").eq("organization_id", org.org_id)
               .execute().data[0]["plan_id"])
    service.table("plan_setting_values").upsert({"plan_id": plan_id, "setting_key": KEY, "value": 40}).execute()
    try:
        assert (setting(org.client, KEY)["value"], setting(org.client, KEY)["source"]) == (40, "plan")
        assert put(org.client, KEY, 35).status_code == 200
        assert setting(org.client, KEY)["source"] == "organization"
        api.delete(f"/settings/{KEY}", headers=headers(org.client))
        assert setting(org.client, KEY)["source"] == "plan"
    finally:
        service.table("plan_setting_values").delete().eq("plan_id", plan_id).eq("setting_key", KEY).execute()


def test_each_setting_needs_its_own_edit_permission(service, org, member):
    assert put(member.client, "security.require_mfa", False).status_code == 403
    assert put(member.client, KEY, 50).status_code == 403
    assert api.delete(f"/settings/{KEY}", headers=headers(member.client)).status_code == 403
    # The same check holds for a direct database call, whatever route is used.
    with pytest.raises(APIError) as refused:
        service.rpc("fn_set_setting", {
            "p_organization_id": org.org_id, "p_key": KEY, "p_level": "organization", "p_project_id": None,
            "p_contract_id": None, "p_value": 50, "p_actor": member.user_id,
        }).execute()
    assert refused.value.code == "PT403"


def test_settings_are_isolated_between_organizations(service, org, other):
    assert put(other.client, KEY, 77).status_code == 200
    try:
        assert setting(org.client, KEY)["value"] == 10
        # Another organization's project is not found, for reading or writing.
        assert api.get("/settings", headers=headers(org.client), params={"project_id": other.project_id}).status_code == 404
        assert put(org.client, KEY, 1, level="project", project_id=other.project_id).status_code == 404
        assert api.get("/settings", headers=headers(org.client),
                       params={"contract_id": str(uuid.uuid4())}).status_code == 404
        # Row-level security: members read only their own organization's values.
        assert org.client.table("setting_values").select("id").eq("organization_id", other.org_id).execute().data == []
        assert other.client.table("setting_values").select("id").eq("organization_id", other.org_id).execute().data
    finally:
        api.delete(f"/settings/{KEY}", headers=headers(other.client))
