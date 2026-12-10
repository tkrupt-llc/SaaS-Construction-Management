"""Phase 2 (Task 2.6): every permission tested against every role shape.

For each permission in the catalog, a fresh organization gets two roles: one
holding only that permission and one holding every permission except it, plus
a role with no permissions at all. Then, with real signed-in members:

  * API: a route that requires permission P lets in the member holding only P,
    refuses (403) the members holding only some other permission, and refuses
    the member holding everything except P
  * API: a route open to any member lets in the member with no permissions
  * database: a function that checks P refuses an actor without P (PT403) and
    lets an actor with P past the check

Routes come from the app, permissions from the catalog and permission-checked
functions from the database, so new modules are covered as soon as they add
them; a new database function fails here until it has a case below."""
import uuid

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError

from app_routes import api_routes, dependency_calls, required_permission
from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.main import app
from app.permissions import require_member

api = TestClient(app)

PERMISSION_ROUTES = [(method, path, required_permission(route)) for method, path, route in api_routes()
                     if required_permission(route)]
MEMBER_ROUTES = [(method, path) for method, path, route in api_routes() if require_member in dependency_calls(route)]


def add_role(service, org_id: str, key: str, permissions: list[str]) -> None:
    role = service.table("roles").insert({"organization_id": org_id, "key": key, "name": key}).execute().data[0]
    if permissions:
        service.table("role_permissions").insert(
            [{"role_id": role["id"], "organization_id": org_id, "permission_key": p} for p in permissions]).execute()


@pytest.fixture(scope="module")
def catalog(service) -> list[str]:
    return sorted(row["key"] for row in service.table("permissions").select("key").execute().data)


@pytest.fixture(scope="module")
def org(service):
    tenant = _make_tenant(service, "x")
    # Two members per permission outgrow the trial plan's seats: put this
    # organization on the unlimited plan.
    enterprise = service.table("plans").select("id").eq("code", "enterprise").execute().data[0]["id"]
    service.table("subscriptions").update({"plan_id": enterprise}).eq("organization_id", tenant.org_id).execute()
    return tenant


@pytest.fixture(scope="module")
def members(service, org, catalog) -> dict:
    """("only", P) and ("except", P) for every permission P, and "none"."""
    found = {}
    for i, permission in enumerate(catalog):
        add_role(service, org.org_id, f"only_{i}", [permission])
        found["only", permission] = add_member(service, org.org_id, f"only_{i}")
        add_role(service, org.org_id, f"except_{i}", [p for p in catalog if p != permission])
        found["except", permission] = add_member(service, org.org_id, f"except_{i}")
    add_role(service, org.org_id, "no_access", [])
    found["none"] = add_member(service, org.org_id, "no_access")
    return found


def call(method: str, path: str, member):
    # Unknown ids and empty bodies: a member who passes the permission check gets
    # 404 or 422 from the route itself, so nothing is changed.
    for name in ("{role_id}", "{user_id}", "{invitation_id}", "{run_id}"):
        path = path.replace(name, str(uuid.uuid4()))
    path = path.replace("{process_key}", "no_such_process")
    body = {} if method in ("POST", "PUT", "PATCH") else None
    return api.request(method, path, headers=headers(member.client), json=body)


def test_routes_and_permissions_were_found(catalog):
    assert PERMISSION_ROUTES and MEMBER_ROUTES
    unknown = {permission for _, _, permission in PERMISSION_ROUTES} - set(catalog)
    assert not unknown, f"routes require permissions missing from the catalog: {unknown}"


@pytest.mark.parametrize("method,path,permission", PERMISSION_ROUTES,
                         ids=[f"{m} {p}" for m, p, _ in PERMISSION_ROUTES])
def test_route_admits_exactly_its_permission(method, path, permission, catalog, members):
    wrong = []
    for held in catalog:
        response = call(method, path, members["only", held])
        if held == permission and response.status_code == 403:
            wrong.append(f"holding only {held}: refused")
        if held != permission and response.status_code != 403:
            wrong.append(f"holding only {held}: allowed ({response.status_code})")
    response = call(method, path, members["except", permission])
    if response.status_code != 403 or response.json()["detail"] != f"This action needs the {permission} permission":
        wrong.append(f"holding everything except {permission}: {response.status_code} {response.text[:80]}")
    assert not wrong, f"{method} {path} requires {permission}: " + "; ".join(wrong)


@pytest.mark.parametrize("method,path", MEMBER_ROUTES, ids=[f"{m} {p}" for m, p in MEMBER_ROUTES])
def test_member_route_admits_a_member_without_permissions(method, path, members):
    # Not refused for lack of a permission; writes may still fail on their
    # (deliberately empty) input.
    response = call(method, path, members["none"])
    assert response.status_code not in (401, 403) and response.status_code < 500, response.text


# Database functions that check a permission, and how to call each as `actor`.
# Inputs are chosen so an actor holding the permission stops at a later, harmless
# check (unknown id, invalid value) or makes a change only to the test tenant.
FUNCTION_CALLS = {
    "fn_create_opportunity": lambda c: {"p_organization_id": c["org"], "p_actor": c["actor"],
                                        "p_details": {"name": "x", "opportunity_type": "raw_land"}},
    "fn_create_invitation": lambda c: {"p_organization_id": c["org"], "p_email": "x@example.com",
                                       "p_role": "no_such_role", "p_token_hash": uuid.uuid4().hex,
                                       "p_invited_by": c["actor"]},
    # Checks the invitation's organization before the permission, so it needs a real one.
    "fn_revoke_invitation": lambda c: {"p_organization_id": c["org"], "p_invitation_id": c["invitation"],
                                       "p_revoked_by": c["actor"]},
    "fn_create_role": lambda c: {"p_organization_id": c["org"], "p_name": "", "p_description": None,
                                 "p_permissions": [], "p_actor": c["actor"]},
    "fn_update_role": lambda c: {"p_organization_id": c["org"], "p_role_id": str(uuid.uuid4()), "p_name": None,
                                 "p_description": None, "p_permissions": None, "p_actor": c["actor"]},
    "fn_delete_role": lambda c: {"p_organization_id": c["org"], "p_role_id": str(uuid.uuid4()), "p_actor": c["actor"]},
    "fn_set_member_role": lambda c: {"p_organization_id": c["org"], "p_user_id": str(uuid.uuid4()),
                                     "p_role": "project_manager", "p_actor": c["actor"]},
    "fn_deactivate_member": lambda c: {"p_organization_id": c["org"], "p_user_id": str(uuid.uuid4()),
                                       "p_actor": c["actor"]},
    "fn_member_mfa_status": lambda c: {"p_organization_id": c["org"], "p_actor": c["actor"]},
    "fn_assert_can_reset_mfa": lambda c: {"p_organization_id": c["org"], "p_user_id": str(uuid.uuid4()),
                                          "p_actor": c["actor"]},
    "fn_save_approval_chain": lambda c: {"p_organization_id": c["org"], "p_process_key": "no_such_process",
                                         "p_project_id": None, "p_steps": [], "p_actor": c["actor"]},
    "fn_delete_approval_chain": lambda c: {"p_organization_id": c["org"], "p_process_key": "award",
                                           "p_project_id": str(uuid.uuid4()), "p_actor": c["actor"]},
    "fn_reassign_approval": lambda c: {"p_organization_id": c["org"], "p_run_id": str(uuid.uuid4()),
                                       "p_to_user": str(uuid.uuid4()), "p_reason": "x", "p_actor": c["actor"]},
    # Someone else's time away: needs approvals.manage.
    "fn_save_delegation": lambda c: {"p_organization_id": c["org"], "p_user_id": str(uuid.uuid4()),
                                     "p_delegate_user_id": str(uuid.uuid4()), "p_starts_on": "2030-01-01",
                                     "p_ends_on": "2030-01-02", "p_actor": c["actor"]},
    # A type that does not exist: refused after the permission check.
    "fn_create_project": lambda c: {"p_organization_id": c["org"], "p_actor": c["actor"], "p_name": "x",
                                    "p_project_type_id": str(uuid.uuid4()), "p_status": None, "p_details": None,
                                    "p_my_project_role_id": None},
    # Project setup: blank names and unknown ids are refused after the permission check.
    "fn_save_project_type": lambda c: {"p_organization_id": c["org"], "p_type_id": None, "p_name": "",
                                       "p_is_active": True, "p_phases": [], "p_actor": c["actor"]},
    "fn_delete_project_type": lambda c: {"p_organization_id": c["org"], "p_type_id": str(uuid.uuid4()),
                                         "p_actor": c["actor"]},
    "fn_save_project_role": lambda c: {"p_organization_id": c["org"], "p_role_id": None, "p_name": "",
                                       "p_manages_project": False, "p_is_active": True, "p_actor": c["actor"]},
    "fn_delete_project_role": lambda c: {"p_organization_id": c["org"], "p_role_id": str(uuid.uuid4()),
                                         "p_actor": c["actor"]},
    "fn_reorder_project_setup": lambda c: {"p_organization_id": c["org"], "p_types": None, "p_roles": None,
                                           "p_actor": c["actor"]},
    "fn_cancel_delegation": lambda c: {"p_organization_id": c["org"], "p_delegation_id": str(uuid.uuid4()),
                                       "p_actor": c["actor"]},
    # Cost codes and cost types: blank values, unknown ids and an incomplete order are refused after the check.
    "fn_save_cost_code": lambda c: {"p_organization_id": c["org"], "p_cost_code_id": None, "p_code": "",
                                    "p_name": "", "p_parent_id": None, "p_is_active": True, "p_actor": c["actor"]},
    "fn_delete_cost_code": lambda c: {"p_organization_id": c["org"], "p_cost_code_id": str(uuid.uuid4()),
                                      "p_actor": c["actor"]},
    "fn_save_cost_type": lambda c: {"p_organization_id": c["org"], "p_cost_type_id": None, "p_code": "",
                                    "p_name": "", "p_is_active": True, "p_actor": c["actor"]},
    "fn_add_vendor_document": lambda c: {"p_organization_id": c["org"], "p_vendor_id": str(uuid.uuid4()), "p_type": "w9",
                                         "p_file_name": "x", "p_file_path": "x", "p_file_size": 1, "p_actor": c["actor"]},
    "fn_delete_vendor_document": lambda c: {"p_organization_id": c["org"], "p_vendor_id": str(uuid.uuid4()),
                                            "p_document_id": str(uuid.uuid4()), "p_actor": c["actor"]},
    # Out of range, so a holder stops at the value check.
    "fn_save_budget_alert": lambda c: {"p_organization_id": c["org"], "p_percent": 101, "p_actor": c["actor"]},
    "fn_save_vendor": lambda c: {"p_organization_id": c["org"], "p_vendor_id": None, "p_data": {}, "p_actor": c["actor"]},
    "fn_import_vendors": lambda c: {"p_organization_id": c["org"], "p_vendors": [], "p_actor": c["actor"]},
    "fn_mark_setup_seen": lambda c: {"p_organization_id": c["org"], "p_step": "x", "p_actor": c["actor"]},
    # An unknown type, so a holder stops at the value check.
    "fn_set_company_type": lambda c: {"p_organization_id": c["org"], "p_company_type": "x", "p_actor": c["actor"]},
    "fn_save_trade": lambda c: {"p_organization_id": c["org"], "p_trade_id": None, "p_name": "", "p_is_active": True,
                                "p_actor": c["actor"]},
    "fn_delete_trade": lambda c: {"p_organization_id": c["org"], "p_trade_id": str(uuid.uuid4()), "p_actor": c["actor"]},
    "fn_save_contract_signer": lambda c: {"p_organization_id": c["org"], "p_signer_id": None, "p_full_name": "",
                                          "p_email": "", "p_title": None, "p_is_active": True,
                                          "p_actor": c["actor"]},
    "fn_save_contract_defaults": lambda c: {"p_organization_id": c["org"], "p_retention_rate": 10,
                                            "p_payment_terms_days": 30, "p_reminder_days": 3, "p_expire_days": 120,
                                            "p_warranty_months": 12, "p_delay_penalty_per_day": 0,
                                            "p_actor": c["actor"]},
    "fn_delete_cost_type": lambda c: {"p_organization_id": c["org"], "p_cost_type_id": str(uuid.uuid4()),
                                      "p_actor": c["actor"]},
    "fn_reorder_cost_types": lambda c: {"p_organization_id": c["org"], "p_ids": [], "p_actor": c["actor"]},
    # Tax codes: a blank name and an unknown id are refused after the check.
    "fn_save_tax_code": lambda c: {"p_organization_id": c["org"], "p_tax_code_id": None, "p_name": "",
                                   "p_rate": 0, "p_is_active": True, "p_is_default": False, "p_actor": c["actor"]},
    "fn_delete_tax_code": lambda c: {"p_organization_id": c["org"], "p_tax_code_id": str(uuid.uuid4()),
                                     "p_actor": c["actor"]},
    # A dry run of an empty file changes nothing.
    "fn_import_cost_codes": lambda c: {"p_organization_id": c["org"], "p_rows": [], "p_dry_run": True,
                                       "p_actor": c["actor"]},
}


@pytest.fixture(scope="module")
def checked_functions(service) -> dict[str, str]:
    rows = service.rpc("fn_permission_checked_functions").execute().data
    return {row["function_name"]: row["permission_key"] for row in rows}


def test_every_permission_checked_function_is_covered(checked_functions):
    missing = set(checked_functions) - set(FUNCTION_CALLS)
    assert not missing, f"add a case to FUNCTION_CALLS for: {sorted(missing)}"
    gone = set(FUNCTION_CALLS) - set(checked_functions)
    assert not gone, f"no longer check a permission (remove from FUNCTION_CALLS): {sorted(gone)}"


def error_code(service, function: str, args: dict) -> str | None:
    try:
        service.rpc(function, args).execute()
    except APIError as exc:
        return exc.code
    return None


@pytest.mark.parametrize("function", sorted(FUNCTION_CALLS))
def test_function_checks_its_permission(function, service, org, members, checked_functions):
    permission = checked_functions.get(function)
    if permission is None:
        pytest.skip("reported by test_every_permission_checked_function_is_covered")
    # Only made where needed: pending invitations count toward the plan's seat limit.
    invitation = None
    if function == "fn_revoke_invitation":
        invitation = service.rpc("fn_create_invitation", {
            "p_organization_id": org.org_id, "p_email": f"inv-{uuid.uuid4().hex[:8]}@example.com",
            "p_role": "project_manager", "p_token_hash": uuid.uuid4().hex, "p_invited_by": org.user_id,
        }).execute().data[0]["id"]

    def args(member):
        return FUNCTION_CALLS[function]({"org": org.org_id, "actor": member.user_id, "invitation": invitation})

    # Refused first, so the allowed call below cannot change what the refused one sees.
    assert error_code(service, function, args(members["except", permission])) == "PT403"
    assert error_code(service, function, args(members["none"])) == "PT403"
    assert error_code(service, function, args(members["only", permission])) != "PT403"
