import uuid

import pytest
from fastapi.testclient import TestClient
from postgrest.exceptions import APIError
from supabase import create_client

from app_routes import api_routes, dependency_calls
from conftest import ANON, URL

from app.auth import get_user_id
from app.main import app
from app.permissions import require_member

api = TestClient(app)


def token(tenant) -> str:
    return tenant.client.auth.get_session().access_token


def auth(tenant, **extra) -> dict:
    return {"Authorization": f"Bearer {token(tenant)}", **extra}


def test_health():
    assert api.get("/health").json() == {"status": "ok"}


def test_me_requires_token():
    assert api.get("/me").status_code == 401
    assert api.get("/me", headers={"Authorization": "Bearer garbage"}).status_code == 401


def test_me_resolves_own_org(tenant_a, tenant_b):
    assert api.get("/me", headers=auth(tenant_a)).json()["organization_id"] == tenant_a.org_id
    assert api.get("/me", headers=auth(tenant_b)).json()["organization_id"] == tenant_b.org_id


def test_signed_out_token_is_refused_at_once(service):
    """Tokens are verified locally, so a sign-out must still end access before the
    token expires: the backend checks the session still exists."""
    tag = uuid.uuid4().hex[:8]
    email, password = f"signout-{tag}@example.com", uuid.uuid4().hex + "Aa1!"
    user = service.auth.admin.create_user({"email": email, "password": password, "email_confirm": True}).user
    service.rpc("fn_create_organization", {"p_name": f"Signout {tag}", "p_slug": f"signout-{tag}",
                                           "p_timezone": "UTC", "p_admin_user_id": user.id}).execute()
    client = create_client(URL, ANON)
    headers = {"Authorization": f"Bearer {client.auth.sign_in_with_password({'email': email, 'password': password}).session.access_token}"}
    assert api.get("/me", headers=headers).status_code == 200
    assert api.get("/organizations", headers=headers).status_code == 200

    client.auth.sign_out()
    assert api.get("/me", headers=headers).status_code == 401              # organization routes
    assert api.get("/organizations", headers=headers).status_code == 401   # signed-in-only routes


def test_anon_key_is_not_a_user_token():
    assert api.get("/me", headers={"Authorization": f"Bearer {ANON}"}).status_code == 401


def test_client_cannot_choose_organization(tenant_a, tenant_b):
    h = auth(tenant_a, **{"X-Organization-Id": tenant_b.org_id})
    r = api.get(f"/me?organization_id={tenant_b.org_id}", headers=h)
    assert r.json()["organization_id"] == tenant_a.org_id


def test_signup_creates_admin_and_org():
    tag = uuid.uuid4().hex[:8]
    email, pw = f"signup-{tag}@example.com", uuid.uuid4().hex + "Aa1!"
    r = api.post("/signup", json={"email": email, "password": pw, "full_name": "New Admin",
                                  "organization_name": f"Signup Co {tag}", "slug": f"signup-{tag}"})
    assert r.status_code == 201, r.text
    # The test project auto-confirms (checked in conftest), so the user can sign in at once.
    assert r.json()["email_confirmation_required"] is False

    c = create_client(URL, ANON)
    session = c.auth.sign_in_with_password({"email": email, "password": pw}).session
    me = api.get("/me", headers={"Authorization": f"Bearer {session.access_token}"}).json()
    assert me["organization_id"] == r.json()["organization_id"]
    assert me["role"] == "admin"


def test_signup_rejects_duplicate_slug(tenant_a, service):
    slug = service.table("organizations").select("slug").eq("id", tenant_a.org_id).execute().data[0]["slug"]
    r = api.post("/signup", json={"email": f"dup-{uuid.uuid4().hex[:8]}@example.com", "password": "x" * 12 + "Aa1!",
                                  "full_name": "X", "organization_name": "X", "slug": slug})
    assert r.status_code == 409


def test_signup_rejects_existing_email(service):
    tag = uuid.uuid4().hex[:8]
    email = f"taken-{tag}@example.com"
    service.auth.admin.create_user({"email": email, "password": uuid.uuid4().hex + "Aa1!", "email_confirm": True})
    r = api.post("/signup", json={"email": email.upper(), "password": uuid.uuid4().hex + "Aa1!",
                                  "full_name": "X", "organization_name": "X", "slug": f"taken-{tag}"})
    assert r.status_code == 409, r.text
    # No organization was created for the rejected sign-up.
    assert not service.table("organizations").select("id").eq("slug", f"taken-{tag}").execute().data


def test_signup_bad_timezone_leaves_no_account():
    tag = uuid.uuid4().hex[:8]
    body = {"email": f"tz-{tag}@example.com", "password": uuid.uuid4().hex + "Aa1!", "full_name": "TZ",
            "organization_name": f"TZ Co {tag}", "slug": f"tz-{tag}", "timezone": "America/NewYork"}
    r = api.post("/signup", json=body)
    assert r.status_code == 422, r.text
    # The account was rolled back, so a corrected retry with the same email succeeds.
    r = api.post("/signup", json={**body, "timezone": "America/New_York"})
    assert r.status_code == 201, r.text


def test_switch_active_organization(tenant_a, tenant_b, service):
    tag = uuid.uuid4().hex[:8]
    email, password = f"switch-{tag}@example.com", uuid.uuid4().hex + "Aa1!"
    user = service.auth.admin.create_user({"email": email, "password": password, "email_confirm": True}).user
    orgs = [service.rpc("fn_create_organization", {"p_name": f"Switch {i} {tag}", "p_slug": f"switch-{i}-{tag}",
                                                   "p_timezone": "UTC", "p_admin_user_id": user.id}).execute().data[0]["id"]
            for i in (1, 2)]
    session = create_client(URL, ANON).auth.sign_in_with_password({"email": email, "password": password}).session
    headers = {"Authorization": f"Bearer {session.access_token}"}

    assert api.get("/me", headers=headers).status_code == 409
    listed = api.get("/organizations", headers=headers).json()
    assert {o["organization_id"] for o in listed} == set(orgs)

    assert api.put("/organizations/active", headers=headers, json={"organization_id": orgs[1]}).status_code == 200
    assert api.get("/me", headers=headers).json()["organization_id"] == orgs[1]

    # Cannot switch into an organization the user does not belong to.
    r = api.put("/organizations/active", headers=headers, json={"organization_id": tenant_b.org_id})
    assert r.status_code == 404
    assert api.get("/me", headers=headers).json()["organization_id"] == orgs[1]


def test_organization_profile_read_and_update(tenant_a, tenant_b):
    headers = auth(tenant_a)
    current = api.get(f"/organizations/me?organization_id={tenant_b.org_id}", headers=headers)
    assert current.status_code == 200, current.text
    assert current.json()["id"] == tenant_a.org_id
    assert current.json()["membership"]["user_id"] == tenant_a.user_id
    assert current.json()["membership"]["role"] == "admin"

    updated_name = f"Updated {uuid.uuid4().hex[:8]}"
    updated = api.patch("/organizations/me", headers=headers, json={
        "name": updated_name, "organization_id": tenant_b.org_id,
    })
    assert updated.status_code == 200, updated.text
    assert updated.json()["name"] == updated_name
    assert updated.json()["id"] == tenant_a.org_id

    changed = api.patch("/organizations/me", headers=headers, json={
        "legal_name": "Northgate Builders LLC",
        "fiscal_year_start_month": 7,
        "locale": "en-GB",
    })
    assert changed.status_code == 200, changed.text
    assert changed.json()["fiscal_year_start_month"] == 7
    assert changed.json()["locale"] == "en-GB"


def test_invitation_revoke_hides_other_organizations(tenant_a, tenant_b):
    created = api.post("/invitations", headers=auth(tenant_b), json={
        "email": f"private-{uuid.uuid4().hex[:8]}@example.com",
    })
    assert created.status_code == 201, created.text
    response = api.delete(f"/invitations/{created.json()['id']}", headers=auth(tenant_a))
    assert response.status_code == 404, response.text


def test_invitation_create_accept_and_revoke(tenant_a, tenant_b, service):
    headers_a, headers_b = auth(tenant_a), auth(tenant_b)
    invite = api.post("/invitations", headers=headers_a, json={
        "email": f"invite-{uuid.uuid4().hex[:8]}@example.com", "role": "project_manager",
    })
    assert invite.status_code == 201, invite.text
    invitation = invite.json()
    assert "token" in invitation
    stored = (service.table("organization_invitations").select("token_hash")
              .eq("id", invitation["id"]).execute().data[0])
    assert invitation["token"] not in stored["token_hash"]

    # The invitation recipient must be the authenticated account's email.
    recipient_email = service.table("users").select("email").eq("id", tenant_b.user_id).execute().data[0]["email"]
    matching = api.post("/invitations", headers=headers_a, json={
        "email": recipient_email, "role": "project_manager",
    })
    assert matching.status_code == 201, matching.text
    accepted = api.post("/invitations/accept", headers=headers_b,
                        json={"token": matching.json()["token"]})
    assert accepted.status_code == 200, accepted.text
    assert accepted.json()["organization_id"] == tenant_a.org_id

    revoked = api.delete(f"/invitations/{invitation['id']}", headers=headers_a)
    assert revoked.status_code == 200, revoked.text
    assert revoked.json()["status"] == "revoked"


def test_create_organization_requires_auth_and_assigns_admin(service):
    payload = {"name": "Additional Org", "slug": f"additional-{uuid.uuid4().hex[:8]}", "timezone": "UTC"}
    assert api.post("/organizations", json=payload).status_code == 401

    tag = uuid.uuid4().hex[:8]
    email, password = f"org-create-{tag}@example.com", uuid.uuid4().hex + "Aa1!"
    user = service.auth.admin.create_user({
        "email": email, "password": password, "email_confirm": True,
    }).user
    signed_in = create_client(URL, ANON)
    session = signed_in.auth.sign_in_with_password({"email": email, "password": password}).session
    response = api.post("/organizations", headers={
        "Authorization": f"Bearer {session.access_token}",
    }, json=payload)
    assert response.status_code == 201, response.text
    org_id = response.json()["id"]
    membership = (service.table("memberships").select("role")
                  .eq("organization_id", org_id).eq("user_id", user.id).execute().data)
    assert membership[0]["role"] == "admin"
    with pytest.raises(APIError):
        (service.table("memberships").update({"role": "project_manager"})
         .eq("organization_id", org_id).eq("user_id", user.id).execute())


def test_api_routes_have_explicit_auth_dependencies(service):
    """Every route is reviewed: public, signed-in without membership, any member, or a
    named permission from the catalog. A new route fails here until it is classified."""
    public = {
        ("GET", "/health"), ("POST", "/signup"),
        ("GET", "/openapi.json"), ("GET", "/docs"),
        ("GET", "/docs/oauth2-redirect"), ("GET", "/redoc"),
        ("POST", "/webhooks/ses/events"),
        ("POST", "/vendor-bids/open"), ("POST", "/vendor-bids/submit"), ("POST", "/vendor-bids/files/{file_id}"),
        ("POST", "/vendor-bids/questions"),
        ("POST", "/vendor-contracts/open"), ("POST", "/vendor-contracts/files/{file_id}"),
        ("POST", "/vendor-contracts/invoices"), ("POST", "/vendor-contracts/milestones/{milestone_id}/request"), ("POST", "/vendor-contracts/invoices/{invoice_id}/file"),
    }
    authenticated_without_membership = {
        ("POST", "/organizations"),
        ("GET", "/organizations"),
        ("PUT", "/organizations/active"),
        ("POST", "/invitations/accept"),
    }
    any_member = {
        ("GET", "/me"),
        ("GET", "/organizations/me"),
        ("GET", "/roles"),
        ("GET", "/permissions"),
        ("GET", "/organizations/security"),
        # Settings: every member may read them; each setting's own edit
        # permission is checked in the database (fn_setting_scope_check).
        ("GET", "/settings"),
        ("PUT", "/settings/{key}"),
        ("DELETE", "/settings/{key}"),
        # Approvals: who may decide, answer or withdraw is checked in the
        # database per request (fn_decide_approval and friends).
        ("GET", "/approvals/rules"),
        # Cost codes and cost types: every member reads the company lists.
        ("GET", "/cost-codes"),
        ("GET", "/cost-types"),
        ("GET", "/tax-codes"),
        ("GET", "/approvals/inbox"),
        ("GET", "/approvals/submitted"),
        ("GET", "/approvals/requests/{run_id}"),
        ("GET", "/approvals/requests/{run_id}/invoice-file"),
        ("POST", "/approvals/requests/{run_id}/decision"),
        ("POST", "/approvals/requests/{run_id}/answer"),
        ("POST", "/approvals/requests/{run_id}/cancel"),
        # Delegation for someone else needs approvals.manage, checked inside the route.
        ("GET", "/approvals/delegations"),
        ("POST", "/approvals/delegations"),
        ("DELETE", "/approvals/delegations/{delegation_id}"),
        ("GET", "/organizations/holidays"),
        ("GET", "/projects"),
        ("GET", "/projects/setup/types"),
        ("GET", "/projects/setup/roles"),
        ("GET", "/projects/{project_id}"),
        ("PATCH", "/projects/{project_id}"),
        ("POST", "/projects/{project_id}/archive"),
        ("POST", "/projects/{project_id}/restore"),
        ("PUT", "/projects/{project_id}/team/{user_id}"),
        ("DELETE", "/projects/{project_id}/team/{user_id}"),
        ("PUT", "/projects/{project_id}/phases"),
        ("GET", "/projects/{project_id}/cost-codes"),
        ("PUT", "/projects/{project_id}/cost-codes/hidden"),
        ("GET", "/projects/{project_id}/wbs"),
        ("POST", "/projects/{project_id}/wbs"),
        ("PATCH", "/projects/{project_id}/wbs/{item_id}"),
        ("DELETE", "/projects/{project_id}/wbs/{item_id}"),
        ("PUT", "/projects/{project_id}/wbs/order"),
        ("GET", "/projects/{project_id}/tax"),
        ("GET", "/projects/{project_id}/budget"),
        ("POST", "/projects/{project_id}/budget"),
        ("POST", "/projects/{project_id}/budget/lines"),
        ("PATCH", "/projects/{project_id}/budget/lines/{line_id}"),
        ("DELETE", "/projects/{project_id}/budget/lines/{line_id}"),
        ("PUT", "/projects/{project_id}/budget/lines/{line_id}/forecast"),
        ("PUT", "/projects/{project_id}/budget/lines/{line_id}/contingency"),
        ("GET", "/projects/{project_id}/budget/lines/{line_id}/history"),
        ("GET", "/projects/{project_id}/budget/ledger"),
        ("GET", "/projects/{project_id}/budget/snapshots"),
        ("POST", "/projects/{project_id}/budget/snapshots"),
        ("GET", "/projects/{project_id}/budget/snapshots/{snapshot_id}"),
        ("GET", "/projects/{project_id}/budget/changes"),
        ("POST", "/projects/{project_id}/budget/changes"),
        ("POST", "/projects/{project_id}/budget/submit"),
        ("GET", "/budget-health"),
        ("GET", "/projects/{project_id}/tasks"),
        ("GET", "/email-settings"),
        ("GET", "/projects/{project_id}/bids"),
        ("POST", "/projects/{project_id}/bids"),
        ("PATCH", "/projects/{project_id}/bids/{package_id}"),
        ("DELETE", "/projects/{project_id}/bids/{package_id}"),
        ("POST", "/projects/{project_id}/bids/{package_id}/files"),
        ("GET", "/projects/{project_id}/bids/{package_id}/files/{file_id}/link"),
        ("DELETE", "/projects/{project_id}/bids/{package_id}/files/{file_id}"),
        ("POST", "/projects/{project_id}/bids/{package_id}/invitations"),
        ("POST", "/projects/{project_id}/bids/{package_id}/invitations/{invitation_id}/resend"),
        ("PUT", "/projects/{project_id}/bids/{package_id}/deadline"),
        ("POST", "/projects/{project_id}/bids/{package_id}/questions/{question_id}/answer"),
        ("POST", "/projects/{project_id}/bids/{package_id}/addenda"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/vendor-link"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/milestones"),
        ("PUT", "/projects/{project_id}/contracts/{contract_id}/milestones/{milestone_id}"),
        ("DELETE", "/projects/{project_id}/contracts/{contract_id}/milestones/{milestone_id}"),
        ("PUT", "/projects/{project_id}/contracts/{contract_id}/milestones/{milestone_id}/done"),
        ("PUT", "/projects/{project_id}/contracts/{contract_id}/milestones/{milestone_id}/reject"),
        ("GET", "/projects/{project_id}/contracts/{contract_id}/milestones/{milestone_id}/photos"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/invoices"),
        ("GET", "/projects/{project_id}/contracts/{contract_id}/invoices/{invoice_id}/file"),
        ("POST", "/projects/{project_id}/bids/{package_id}/cancel"),
        ("POST", "/projects/{project_id}/bids/{package_id}/open"),
        ("POST", "/projects/{project_id}/bids/{package_id}/award"),
        ("GET", "/projects/{project_id}/bids/{package_id}/comparison"),
        ("GET", "/projects/{project_id}/bids/{package_id}/bid-files/{file_id}/link"),
        ("GET", "/trades"),
        ("GET", "/vendors"),
        ("GET", "/vendors/{vendor_id}/bids"),
        ("GET", "/bids"),
        ("GET", "/projects/{project_id}/contracts"),
        ("POST", "/projects/{project_id}/contracts"),
        ("GET", "/projects/{project_id}/contracts/{contract_id}"),
        ("PATCH", "/projects/{project_id}/contracts/{contract_id}"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/sign"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/void"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/files"),
        ("GET", "/projects/{project_id}/contracts/{contract_id}/files/{file_id}/link"),
        ("DELETE", "/projects/{project_id}/contracts/{contract_id}/files/{file_id}"),
        ("GET", "/organizations/contract-defaults"),
        ("GET", "/contract-templates"),
        ("GET", "/contract-signers"),
        ("GET", "/projects/{project_id}/budget/by-package"),
        ("GET", "/projects/{project_id}/documents"),
        ("POST", "/projects/{project_id}/documents/folders"),
        ("PATCH", "/projects/{project_id}/documents/folders/{folder_id}"),
        ("DELETE", "/projects/{project_id}/documents/folders/{folder_id}"),
        ("POST", "/projects/{project_id}/documents"),
        ("POST", "/projects/{project_id}/documents/{document_id}/versions"),
        ("GET", "/projects/{project_id}/documents/{document_id}/versions"),
        ("GET", "/projects/{project_id}/documents/{document_id}/versions/{version_id}/link"),
        ("PATCH", "/projects/{project_id}/documents/{document_id}"),
        ("DELETE", "/projects/{project_id}/documents/{document_id}"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/change-orders"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/retention-release"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/lien-waiver"),
        ("GET", "/projects/{project_id}/contracts/{contract_id}/lien-waiver/link"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/close"),
        ("GET", "/projects/{project_id}/closeout"),
        ("GET", "/projects/{project_id}/funding"),
        ("POST", "/projects/{project_id}/funding/sources"),
        ("PUT", "/projects/{project_id}/funding/sources/{source_id}"),
        ("DELETE", "/projects/{project_id}/funding/sources/{source_id}"),
        ("POST", "/projects/{project_id}/funding/draws"),
        ("PUT", "/projects/{project_id}/funding/draws/{draw_id}"),
        ("DELETE", "/projects/{project_id}/funding/draws/{draw_id}"),
        ("POST", "/projects/{project_id}/funding/entries"),
        ("PUT", "/projects/{project_id}/funding/entries/{entry_id}"),
        ("DELETE", "/projects/{project_id}/funding/entries/{entry_id}"),
        ("GET", "/projects/{project_id}/dashboard"),
        ("GET", "/portfolio"),
        ("GET", "/my-open-items"),
        ("GET", "/projects/{project_id}/report"),
        ("GET", "/projects/{project_id}/export.xlsx"),
        ("GET", "/portfolio/export.xlsx"),
        ("GET", "/opportunities"),
        ("POST", "/opportunities"),
        ("GET", "/opportunities/{opportunity_id}"),
        ("PATCH", "/opportunities/{opportunity_id}"),
        ("POST", "/opportunities/{opportunity_id}/scenarios"),
        ("PATCH", "/opportunities/{opportunity_id}/scenarios/{scenario_id}"),
        ("DELETE", "/opportunities/{opportunity_id}/scenarios/{scenario_id}"),
        ("POST", "/opportunities/{opportunity_id}/go-no-go"),
        ("POST", "/opportunities/{opportunity_id}/convert"),
        ("POST", "/opportunities/{opportunity_id}/contacts"),
        ("PUT", "/opportunities/{opportunity_id}/contacts/{contact_id}"),
        ("DELETE", "/opportunities/{opportunity_id}/contacts/{contact_id}"),
        ("POST", "/opportunities/{opportunity_id}/activities"),
        ("DELETE", "/opportunities/{opportunity_id}/activities/{activity_id}"),
        ("PUT", "/opportunities/{opportunity_id}/next-step"),
        ("POST", "/projects/{project_id}/close"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/signature/send"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/signature/cancel"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/signature/refresh"),
        ("POST", "/projects/{project_id}/contracts/{contract_id}/signature/simulate"),
        ("GET", "/contract-templates/placeholders"),
        ("GET", "/contract-templates/starters"),
        ("GET", "/contract-templates/starters/{contract_type}"),
        ("GET", "/projects/{project_id}/contracts/{contract_id}/templates/{template_id}/filled"),
        ("GET", "/contract-templates/{template_id}/link"),
        ("GET", "/email-settings/templates"),
        ("GET", "/email-settings/notifications"),
        ("PUT", "/email-settings/notifications/{key}"),
        ("POST", "/projects/{project_id}/tasks"),
        ("PATCH", "/projects/{project_id}/tasks/{task_id}"),
        ("DELETE", "/projects/{project_id}/tasks/{task_id}"),
        ("POST", "/projects/{project_id}/schedule/submit"),
        ("PUT", "/projects/{project_id}/tax"),
        ("GET", "/notifications"),
        ("GET", "/notifications/unread-count"),
        ("POST", "/notifications/{notification_id}/read"),
        ("POST", "/notifications/read-all"),
    }
    needs_permission = {
        ("GET", "/organizations/members"): "members.view",
        ("PATCH", "/organizations/me"): "organization.manage",
        ("PUT", "/organizations/contract-defaults"): "organization.manage",
        ("POST", "/contract-templates"): "templates.manage",
        ("POST", "/contract-signers"): "organization.manage",
        ("PUT", "/contract-signers/{signer_id}"): "organization.manage",
        ("POST", "/contract-templates/starters/{contract_type}"): "templates.manage",
        ("DELETE", "/contract-templates/{template_id}"): "templates.manage",
        ("PUT", "/email-settings/sender"): "organization.manage",
        ("PUT", "/organizations/budget-alert"): "organization.manage",
        ("GET", "/payments"): "payments.manage",
        ("POST", "/payments"): "payments.manage",
        ("POST", "/payments/{payment_id}/reverse"): "payments.manage",
        ("GET", "/payments/{payment_id}/file"): "payments.manage",
        ("GET", "/payments/invoices/{invoice_id}/file"): "payments.manage",
        ("GET", "/payments/export/invoices.csv"): "payments.manage",
        ("GET", "/payments/export/payments.csv"): "payments.manage",
        ("POST", "/vendors"): "vendors.manage",
        ("GET", "/vendors/{vendor_id}/documents"): "vendors.manage",
        ("POST", "/vendors/{vendor_id}/documents"): "vendors.manage",
        ("GET", "/vendors/{vendor_id}/documents/{document_id}/link"): "vendors.manage",
        ("DELETE", "/vendors/{vendor_id}/documents/{document_id}"): "vendors.manage",
        ("PATCH", "/vendors/{vendor_id}"): "vendors.manage",
        ("POST", "/trades"): "vendors.manage",
        ("PATCH", "/trades/{trade_id}"): "vendors.manage",
        ("DELETE", "/trades/{trade_id}"): "vendors.manage",
        ("PUT", "/email-settings/templates/{template_key}"): "organization.manage",
        ("DELETE", "/email-settings/templates/{template_key}"): "organization.manage",
        ("POST", "/organizations/holidays"): "organization.manage",
        ("DELETE", "/organizations/holidays/{holiday_id}"): "organization.manage",
        ("POST", "/projects"): "projects.create",
        ("POST", "/projects/setup/types"): "projects.setup",
        ("PUT", "/projects/setup/types/{type_id}"): "projects.setup",
        ("DELETE", "/projects/setup/types/{type_id}"): "projects.setup",
        ("POST", "/projects/setup/roles"): "projects.setup",
        ("PUT", "/projects/setup/roles/{role_id}"): "projects.setup",
        ("DELETE", "/projects/setup/roles/{role_id}"): "projects.setup",
        ("PUT", "/projects/setup/order"): "projects.setup",
        ("POST", "/tax-codes"): "organization.manage",
        ("PATCH", "/tax-codes/{tax_code_id}"): "organization.manage",
        ("DELETE", "/tax-codes/{tax_code_id}"): "organization.manage",
        ("POST", "/cost-codes"): "cost_codes.manage",
        ("PATCH", "/cost-codes/{cost_code_id}"): "cost_codes.manage",
        ("DELETE", "/cost-codes/{cost_code_id}"): "cost_codes.manage",
        ("POST", "/cost-types"): "cost_codes.manage",
        ("PATCH", "/cost-types/{cost_type_id}"): "cost_codes.manage",
        ("DELETE", "/cost-types/{cost_type_id}"): "cost_codes.manage",
        ("PUT", "/cost-types/order"): "cost_codes.manage",
        ("GET", "/cost-codes/export"): "cost_codes.manage",
        ("GET", "/cost-codes/import/template"): "cost_codes.manage",
        ("POST", "/cost-codes/import/preview"): "cost_codes.manage",
        ("POST", "/cost-codes/import"): "cost_codes.manage",
        ("GET", "/invitations"): "members.invite",
        ("POST", "/invitations"): "members.invite",
        ("DELETE", "/invitations/{invitation_id}"): "members.invite",
        ("POST", "/roles"): "roles.manage",
        ("PATCH", "/roles/{role_id}"): "roles.manage",
        ("DELETE", "/roles/{role_id}"): "roles.manage",
        ("PATCH", "/organizations/members/{user_id}"): "members.manage",
        ("DELETE", "/organizations/members/{user_id}"): "members.manage",
        ("GET", "/organizations/security/members"): "security.manage",
        ("DELETE", "/organizations/members/{user_id}/mfa"): "security.manage",
        ("PUT", "/approvals/rules/{process_key}"): "approvals.manage",
        ("DELETE", "/approvals/rules/{process_key}"): "approvals.manage",
        ("GET", "/approvals/requests"): "approvals.manage",
        ("POST", "/approvals/requests/{run_id}/reassign"): "approvals.manage",
    }
    catalog = {row["key"] for row in service.table("permissions").select("key").execute().data}
    assert set(needs_permission.values()) <= catalog, "a route requires a permission missing from the catalog"

    seen = set()
    for method, path, route in api_routes():
        key = (method, path)
        seen.add(key)
        if key in public:
            continue
        calls = dependency_calls(route)
        if key in authenticated_without_membership:
            assert get_user_id in calls, f"{key} has no verified-user dependency"
        elif key in any_member:
            assert require_member in calls, f"{key} has no membership dependency"
        else:
            assert key in needs_permission, f"Unexpected unreviewed route: {key}"
            required = {getattr(call, "required_permission", None) for call in calls}
            assert needs_permission[key] in required, f"{key} does not require {needs_permission[key]}"

    # Every classified route was actually found, so the checks above cannot pass vacuously.
    missing = (authenticated_without_membership | any_member | set(needs_permission)) - seen
    assert not missing, f"Classified routes not found on the app: {sorted(missing)}"
