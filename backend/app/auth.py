from dataclasses import dataclass
from datetime import datetime, timezone

from fastapi import Depends, Header, HTTPException
from supabase_auth.helpers import decode_jwt

from .db import get_service_client


@dataclass(frozen=True)
class AuthSession:
    """The verified caller and the sign-in facts the organization's security policy needs."""
    user_id: str
    aal: str | None                  # 'aal1' (password) or 'aal2' (passed an MFA check)
    signed_in_at: datetime | None    # when this session began


def _signed_in_at(claims: dict) -> datetime | None:
    # amr lists each authentication in the session, e.g. password at sign-in and
    # totp after the MFA check; the earliest is when the session began.
    times = [entry["timestamp"] for entry in claims.get("amr") or []
             if isinstance(entry, dict) and isinstance(entry.get("timestamp"), (int, float))]
    return datetime.fromtimestamp(min(times), timezone.utc) if times else None


def get_auth_session(authorization: str | None = Header(default=None)) -> AuthSession:
    """Verify the bearer token with Supabase Auth and read its claims."""
    if not authorization or not authorization.lower().startswith("bearer "):
        raise HTTPException(401, "Missing bearer token")
    token = authorization.split(" ", 1)[1].strip()
    if not token:
        raise HTTPException(401, "Missing bearer token")
    try:
        user = get_service_client().auth.get_user(token).user
    except Exception:
        raise HTTPException(401, "Invalid or expired token")
    if user is None:
        raise HTTPException(401, "Invalid or expired token")
    # Supabase Auth has just accepted this token, so its payload can be trusted.
    claims = decode_jwt(token)["payload"]
    return AuthSession(user.id, claims.get("aal"), _signed_in_at(claims))


def get_user_id(session: AuthSession = Depends(get_auth_session)) -> str:
    return session.user_id
