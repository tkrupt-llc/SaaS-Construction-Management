from dataclasses import dataclass, field

from fastapi import Depends, HTTPException

from .auth import AuthSession, get_auth_session
from .db import get_service_client


@dataclass(frozen=True)
class Context:
    user_id: str
    organization_id: str
    role: str
    permissions: frozenset[str] = field(default_factory=frozenset)
    session: AuthSession | None = None

    def can(self, permission: str) -> bool:
        return permission in self.permissions


def get_context(session: AuthSession = Depends(get_auth_session)) -> Context:
    """Resolve active organization from trusted membership data, never request input."""
    user_id = session.user_id
    db = get_service_client()
    profile = db.table("users").select("is_active,deleted_at").eq("id", user_id).execute().data
    if not profile or not profile[0]["is_active"] or profile[0]["deleted_at"]:
        raise HTTPException(403, "User is inactive")

    rows = (db.table("memberships").select("organization_id,role,organizations!inner(status,deleted_at)")
            .eq("user_id", user_id).eq("is_active", True).execute().data)
    rows = [r for r in rows if r["organizations"]["status"] == "active"
            and not r["organizations"]["deleted_at"]]
    if not rows:
        raise HTTPException(403, "No active organization membership")

    active = db.table("user_organization_context").select("active_organization_id").eq("user_id", user_id).execute().data
    chosen = next((r for r in rows if active and r["organization_id"] == active[0]["active_organization_id"]), None)
    if chosen is None:
        if len(rows) > 1:
            raise HTTPException(409, "Multiple organizations: set an active organization first")
        chosen = rows[0]
    _enforce_security_policy(chosen["organization_id"], session)
    permissions = db.rpc("fn_member_permissions", {
        "p_organization_id": chosen["organization_id"], "p_user_id": user_id,
    }).execute().data or []
    return Context(user_id, chosen["organization_id"], chosen["role"], frozenset(permissions), session)


def _enforce_security_policy(organization_id: str, session: AuthSession) -> None:
    """The organization's sign-in policy (MFA, session length). The same database
    function also limits what the caller can read directly under RLS. The detail
    carries a code so the client knows to ask for MFA or to sign in again."""
    status = get_service_client().rpc("fn_session_status", {
        "p_organization_id": organization_id, "p_aal": session.aal,
        "p_signed_in_at": session.signed_in_at.isoformat() if session.signed_in_at else None,
    }).execute().data
    if status == "session_expired":
        raise HTTPException(401, {"code": "session_expired",
                                  "message": "Your session has ended under your organization's sign-in policy. Sign in again."})
    if status == "mfa_required":
        raise HTTPException(403, {"code": "mfa_required",
                                  "message": "Your organization requires two-factor authentication."})
