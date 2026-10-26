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


# fn_request_context statuses other than 'ok'. The sign-in policy ones carry a
# code so the client knows to ask for MFA or to sign in again.
_REFUSALS = {
    "session_revoked": (401, "Invalid or expired token"),
    "user_inactive": (403, "User is inactive"),
    "no_membership": (403, "No active organization membership"),
    "choose_organization": (409, "Multiple organizations: set an active organization first"),
    "session_expired": (401, {"code": "session_expired",
                              "message": "Your session has ended under your organization's sign-in policy. Sign in again."}),
    "mfa_required": (403, {"code": "mfa_required",
                           "message": "Your organization requires two-factor authentication."}),
}


def get_context(session: AuthSession = Depends(get_auth_session)) -> Context:
    """Resolve active organization from trusted membership data, never request input.

    One database call checks the session still exists, the user and membership
    are active, picks the active organization, applies its sign-in policy (the
    same check RLS applies to direct reads) and returns the caller's permissions."""
    row = get_service_client().rpc("fn_request_context", {
        "p_user_id": session.user_id, "p_session_id": session.session_id, "p_aal": session.aal,
        "p_signed_in_at": session.signed_in_at.isoformat() if session.signed_in_at else None,
    }).execute().data[0]
    if row["status"] != "ok":
        status_code, detail = _REFUSALS.get(row["status"], (403, "Access denied"))
        raise HTTPException(status_code, detail)
    return Context(session.user_id, row["organization_id"], row["role"], frozenset(row["permissions"] or []), session)
