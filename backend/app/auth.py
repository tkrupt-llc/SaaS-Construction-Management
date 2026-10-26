from dataclasses import dataclass
from datetime import datetime, timezone

from fastapi import Depends, Header, HTTPException

from .db import get_service_client


@dataclass(frozen=True)
class AuthSession:
    """The verified caller and the sign-in facts the organization's security policy needs."""
    user_id: str
    aal: str | None                  # 'aal1' (password) or 'aal2' (passed an MFA check)
    signed_in_at: datetime | None    # when this session began
    session_id: str | None = None    # auth.sessions row; gone once the user signs out


def _signed_in_at(claims: dict) -> datetime | None:
    # amr lists each authentication in the session, e.g. password at sign-in and
    # totp after the MFA check; the earliest is when the session began.
    times = [entry["timestamp"] for entry in claims.get("amr") or []
             if isinstance(entry, dict) and isinstance(entry.get("timestamp"), (int, float))]
    return datetime.fromtimestamp(min(times), timezone.utc) if times else None


def get_auth_session(authorization: str | None = Header(default=None)) -> AuthSession:
    """Verify the bearer token's signature and expiry and read its claims.

    Verified locally against the project's cached public keys (ES256), with no
    call to Supabase Auth. That alone does not notice a sign-out, so routes use
    get_user_id or get_context, which also confirm the session still exists."""
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(401, "Missing bearer token")
    token = authorization.split(" ", 1)[1].strip()
    if not token:
        raise HTTPException(401, "Missing bearer token")
    try:
        response = get_service_client().auth.get_claims(token)
    except Exception:
        raise HTTPException(401, "Invalid or expired token")
    claims = response["claims"] if response else {}
    # A signed-in user's token; API keys and anonymous tokens carry no user.
    if claims.get("role") != "authenticated" or not claims.get("sub") or not claims.get("session_id"):
        raise HTTPException(401, "Invalid or expired token")
    return AuthSession(claims["sub"], claims.get("aal"), _signed_in_at(claims), claims["session_id"])


def get_user_id(session: AuthSession = Depends(get_auth_session)) -> str:
    """The signed-in user, for routes that need no organization."""
    alive = get_service_client().rpc("fn_session_alive", {
        "p_user_id": session.user_id, "p_session_id": session.session_id,
    }).execute().data
    if not alive:
        raise HTTPException(401, "Invalid or expired token")
    return session.user_id
