from datetime import timedelta
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission
from ..schemas.security import SecurityPolicyUpdate

router = APIRouter(prefix="/organizations", tags=["security"])


def _policy(ctx: Context) -> dict:
    rows = (get_service_client().table("organization_settings").select("require_mfa,session_max_hours")
            .eq("organization_id", ctx.organization_id).execute().data)
    policy = rows[0] if rows else {"require_mfa": False, "session_max_hours": None}
    expires_at = None
    if policy["session_max_hours"] and ctx.session and ctx.session.signed_in_at:
        expires_at = (ctx.session.signed_in_at + timedelta(hours=policy["session_max_hours"])).isoformat()
    return {**policy, "session_expires_at": expires_at,
            "mfa_verified": bool(ctx.session and ctx.session.aal == "aal2")}


@router.get("/security")
def get_security_policy(ctx: Context = Depends(require_member)):
    """The organization's sign-in policy and when the caller's own session ends under it.
    Every member sees it: the client signs out at session_expires_at."""
    return _policy(ctx)


@router.put("/security")
def set_security_policy(body: SecurityPolicyUpdate, ctx: Context = Depends(require_permission("security.manage"))):
    try:
        get_service_client().rpc("fn_set_security_policy", {
            "p_organization_id": ctx.organization_id, "p_require_mfa": body.require_mfa,
            "p_session_max_hours": body.session_max_hours, "p_actor": ctx.user_id,
            "p_actor_aal": ctx.session.aal if ctx.session else None,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc
    return _policy(ctx)


@router.get("/security/members")
def list_member_mfa(ctx: Context = Depends(require_permission("security.manage"))):
    """Which members have an authenticator app set up. Names are included so a
    security manager can find whom to reset without also needing members.view."""
    db = get_service_client()
    try:
        rows = db.rpc("fn_member_mfa_status", {
            "p_organization_id": ctx.organization_id, "p_actor": ctx.user_id,
        }).execute().data
    except APIError as exc:
        raise db_error(exc) from exc
    if not rows:
        return []
    users = {user["id"]: user for user in db.table("users").select("id,email,full_name")
             .in_("id", [row["member_user_id"] for row in rows]).execute().data}
    return sorted(
        ({"user_id": row["member_user_id"], "mfa_enabled": row["mfa_enabled"],
          "email": users.get(row["member_user_id"], {}).get("email", ""),
          "full_name": users.get(row["member_user_id"], {}).get("full_name") or ""}
         for row in rows),
        key=lambda member: (member["full_name"] or member["email"]).lower(),
    )


@router.delete("/members/{user_id}/mfa", status_code=204)
def reset_member_mfa(user_id: UUID, ctx: Context = Depends(require_permission("security.manage"))):
    """Remove a member's authenticators, e.g. after a lost phone. They set one up
    again at their next sign-in if the organization requires it."""
    db = get_service_client()
    try:
        db.rpc("fn_assert_can_reset_mfa", {
            "p_organization_id": ctx.organization_id, "p_user_id": str(user_id), "p_actor": ctx.user_id,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc
    try:
        factors = db.auth.admin.mfa.list_factors({"user_id": str(user_id)})
        for factor in factors:
            db.auth.admin.mfa.delete_factor({"id": factor.id, "user_id": str(user_id)})
    except Exception as exc:
        raise HTTPException(502, "Could not reset two-factor authentication. Please try again.") from exc
    if factors:
        db.rpc("fn_record_auth_event", {
            "p_event_type": "mfa_removed", "p_user_id": str(user_id), "p_organization_id": ctx.organization_id,
            "p_metadata": {"reset_by": ctx.user_id, "factors": len(factors)},
        }).execute()
