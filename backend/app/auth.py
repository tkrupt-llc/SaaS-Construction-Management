from fastapi import Header, HTTPException

from .db import get_service_client


def get_user_id(authorization: str | None = Header(default=None)) -> str:
    """Verify the bearer token with Supabase Auth and return its user id."""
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
    return user.id
