"""Phase 2 (Task 2.4): each organization's sign-in policy (require MFA, session
length), enforced by the backend and by RLS, and resetting a member's MFA.

Uses its own tenants because it turns the policy on."""
import base64
import hashlib
import hmac
import struct
import time
import uuid
from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient
from supabase_auth.helpers import decode_jwt

from conftest import _make_tenant
from test_roles_permissions import add_member, headers

from app.auth import AuthSession, get_auth_session
from app.main import app

api = TestClient(app)


def totp_code(secret: str) -> str:
    """RFC 6238 code for the current 30-second step, as an authenticator app shows it."""
    key = base64.b32decode(secret.upper() + "=" * (-len(secret) % 8))
    digest = hmac.new(key, struct.pack(">Q", int(time.time() // 30)), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    return f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 1_000_000:06d}"


def enroll_mfa(client) -> str:
    """Set up an authenticator on the signed-in client; its session moves to AAL2."""
    factor = client.auth.mfa.enroll({"factor_type": "totp", "friendly_name": f"Phone {uuid.uuid4().hex[:6]}"})
    client.auth.mfa.challenge_and_verify({"factor_id": factor.id, "code": totp_code(factor.totp.secret)})
    # supabase-py resets its database client to the anon key on MFA_CHALLENGE_VERIFIED;
    # a refresh (TOKEN_REFRESHED) puts the new AAL2 token back in place.
    client.auth.refresh_session()
    return factor.id


def detail_code(response) -> str | None:
    detail = response.json().get("detail")
    return detail.get("code") if isinstance(detail, dict) else None


def set_policy(client, require_mfa: bool, session_max_hours: int | None = None):
    """Set the sign-in policy through the settings registry; returns the first failure, else the last response."""
    h = headers(client)
    response = api.put("/settings/security.session_max_hours", headers=h, json={"value": session_max_hours})
    if response.status_code != 200:
        return response
    return api.put("/settings/security.require_mfa", headers=h, json={"value": require_mfa})


@pytest.fixture(scope="module")
def org(service):
    return _make_tenant(service, "q")


@pytest.fixture(scope="module")
def other(service):
    return _make_tenant(service, "w")


@pytest.fixture(scope="module")
def member(service, org):
    return add_member(service, org.org_id, "project_manager")


def test_policy_is_off_by_default(org):
    policy = api.get("/organizations/security", headers=headers(org.client)).json()
    assert policy == {"require_mfa": False, "session_max_hours": None,
                      "session_expires_at": None, "mfa_verified": False}


def test_only_security_managers_set_the_policy(member):
    assert set_policy(member.client, False, 8).status_code == 403


def test_policy_validation(org):
    assert set_policy(org.client, False, 0).status_code == 422
    assert set_policy(org.client, False, 721).status_code == 422


def test_requiring_mfa_needs_the_admin_signed_in_with_mfa(org):
    response = set_policy(org.client, True)
    assert response.status_code == 409, response.text
    assert api.get("/organizations/security", headers=headers(org.client)).json()["require_mfa"] is False


def test_required_mfa_blocks_api_and_direct_reads_until_set_up(service, org, other, member):
    enroll_mfa(org.client)
    response = set_policy(org.client, True)
    assert response.status_code == 200, response.text
    assert response.json()["value"] is True and response.json()["source"] == "organization"
    policy = api.get("/organizations/security", headers=headers(org.client)).json()
    assert policy["require_mfa"] is True and policy["mfa_verified"] is True
    history = (service.table("setting_value_history").select("new_value,changed_by")
               .eq("organization_id", org.org_id).eq("setting_key", "security.require_mfa")
               .order("changed_at", desc=True).limit(1).execute().data)
    assert history[0] == {"new_value": True, "changed_by": org.user_id}

    # The member signed in with a password only: refused by the backend...
    blocked = api.get("/me", headers=headers(member.client))
    assert blocked.status_code == 403 and detail_code(blocked) == "mfa_required"
    # ...and under RLS, where the organization's data is invisible.
    assert member.client.table("projects").select("id").eq("organization_id", org.org_id).execute().data == []
    assert member.client.table("organizations").select("id").eq("id", org.org_id).execute().data == []
    # Not organization-scoped, so still allowed: listing and switching organizations.
    assert api.get("/organizations", headers=headers(member.client)).status_code == 200

    # The admin, at AAL2, keeps full access.
    assert api.get("/me", headers=headers(org.client)).status_code == 200
    assert org.client.table("projects").select("id").eq("id", org.project_id).execute().data

    # Another organization's policy is its own.
    assert api.get("/me", headers=headers(other.client)).status_code == 200

    enroll_mfa(member.client)
    assert api.get("/me", headers=headers(member.client)).status_code == 200
    # (The organization row, not a project: projects are visible to their team only.)
    assert member.client.table("organizations").select("id").eq("id", org.org_id).execute().data


def test_member_mfa_status(org, member):
    rows = api.get("/organizations/security/members", headers=headers(org.client))
    assert rows.status_code == 200, rows.text
    status = {row["user_id"]: row["mfa_enabled"] for row in rows.json()}
    assert status[org.user_id] is True
    assert status[member.user_id] is True
    assert api.get("/organizations/security/members", headers=headers(member.client)).status_code == 403


def test_session_length(service, org):
    assert set_policy(org.client, True, 1).status_code == 200
    policy = api.get("/organizations/security", headers=headers(org.client)).json()
    assert policy["session_max_hours"] == 1
    assert datetime.fromisoformat(policy["session_expires_at"]) > datetime.now(timezone.utc)

    def status(aal, signed_in_at):
        return service.rpc("fn_session_status", {
            "p_organization_id": org.org_id, "p_aal": aal,
            "p_signed_in_at": signed_in_at.isoformat() if signed_in_at else None,
        }).execute().data

    now = datetime.now(timezone.utc)
    assert status("aal2", now - timedelta(minutes=30)) == "ok"
    assert status("aal2", now - timedelta(hours=2)) == "session_expired"
    assert status("aal2", None) == "session_expired"
    assert status("aal1", now) == "mfa_required"

    # A sign-in older than the limit is refused by the backend with its own code.
    # The session is the admin's real one, so only its sign-in time is faked.
    session_id = decode_jwt(org.client.auth.get_session().access_token)["payload"]["session_id"]
    app.dependency_overrides[get_auth_session] = lambda: AuthSession(
        org.user_id, "aal2", now - timedelta(hours=2), session_id)
    try:
        expired = api.get("/me")
    finally:
        app.dependency_overrides.pop(get_auth_session)
    assert expired.status_code == 401 and detail_code(expired) == "session_expired"

    assert set_policy(org.client, True, None).status_code == 200


def test_reset_member_mfa(service, org, other, member):
    h = headers(org.client)
    assert api.delete(f"/organizations/members/{org.user_id}/mfa", headers=h).status_code == 409  # yourself
    assert api.delete(f"/organizations/members/{other.user_id}/mfa", headers=h).status_code == 404  # not ours
    assert api.delete(f"/organizations/members/{org.user_id}/mfa", headers=headers(member.client)).status_code == 403

    response = api.delete(f"/organizations/members/{member.user_id}/mfa", headers=h)
    assert response.status_code == 204, response.text
    status = {row["user_id"]: row["mfa_enabled"] for row in api.get("/organizations/security/members", headers=h).json()}
    assert status[member.user_id] is False
    events = (service.table("auth_events").select("metadata").eq("user_id", member.user_id)
              .eq("event_type", "mfa_removed").execute().data)
    assert events and events[0]["metadata"]["reset_by"] == org.user_id


def test_cannot_reset_someone_who_belongs_to_another_organization(service, org, other):
    shared = add_member(service, org.org_id, "project_manager")
    service.table("memberships").insert(
        {"organization_id": other.org_id, "user_id": shared.user_id, "role": "project_manager"}).execute()
    response = api.delete(f"/organizations/members/{shared.user_id}/mfa", headers=headers(org.client))
    assert response.status_code == 409, response.text
