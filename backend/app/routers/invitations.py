import hashlib
import secrets

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..auth import get_user_id
from ..config import get_settings
from ..context import Context
from ..db import get_service_client
from ..permissions import require_permission
from ..schemas.invitations import InvitationAccept, InvitationCreate

router = APIRouter(prefix="/invitations", tags=["invitations"])


@router.get("")
def list_invitations(ctx: Context = Depends(require_permission("members.invite"))):
    data = (get_service_client().table("organization_invitations")
            .select("id,email,role,status,expires_at,created_at")
            .eq("organization_id", ctx.organization_id)
            .eq("status", "pending")
            .order("created_at", desc=True)
            .execute().data)
    return data


def _rpc_error(exc: APIError) -> HTTPException:
    message = str(exc).lower()
    if "different email address" in message:
        return HTTPException(403, "This invitation was sent to a different email address. Sign in using the invited account.")
    if "organization is suspended" in message:
        return HTTPException(403, "This organization is currently unavailable.")
    if "already a member" in message:
        return HTTPException(409, "This email is already an active member of the organization.")
    if "one open invitation" in message or "uq_org_invitations_one_pending" in message or "duplicate key" in message:
        return HTTPException(409, "An invitation for this email is already pending.")
    if "unknown role" in message:
        return HTTPException(422, "That role does not exist in this organization.")
    if "permissions you do not have" in message:
        return HTTPException(403, "You can't invite someone to a role with permissions you don't have.")
    if "pt403" in message or "different email" in message or "permission" in message:
        return HTTPException(403, "Invitation action is not permitted")
    if "pt404" in message or "not found" in message:
        return HTTPException(404, "Invitation not found")
    if any(word in message for word in ("pt409", "already", "expired", "pending")):
        return HTTPException(409, "Invitation is invalid, expired, or already processed")
    return HTTPException(422, "Invitation request could not be completed")


def _queue_invitation_email(ctx: Context, invitation: dict, raw_token: str) -> None:
    db = get_service_client()
    organization = db.table("organizations").select("name").eq("id", ctx.organization_id).execute().data[0]
    inviter = db.table("users").select("email,full_name").eq("id", ctx.user_id).execute().data[0]
    role = (db.table("roles").select("name").eq("organization_id", ctx.organization_id)
            .eq("key", invitation["role"]).execute().data)
    db.rpc("fn_queue_email", {
        "p_organization_id": ctx.organization_id, "p_recipient_email": invitation["email"],
        "p_recipient_type": "invitee", "p_email_type": "invitation", "p_template": "invitation",
        "p_payload": {"organization_name": organization["name"],
                      "inviter_name": inviter["full_name"] or inviter["email"],
                      "role_name": role[0]["name"] if role else invitation["role"],
                      "accept_url": f"{get_settings().frontend_url}/?invite={raw_token}"},
        "p_reference_type": "organization_invitations", "p_reference_id": invitation["id"],
    }).execute()


@router.post("", status_code=201)
def create_invitation(body: InvitationCreate, ctx: Context = Depends(require_permission("members.invite"))):
    raw_token = secrets.token_urlsafe(32)
    token_hash = hashlib.sha256(raw_token.encode("utf-8")).hexdigest()
    try:
        data = get_service_client().rpc("fn_create_invitation", {
            "p_organization_id": ctx.organization_id,
            "p_email": str(body.email),
            "p_role": body.role,
            "p_token_hash": token_hash,
            "p_invited_by": ctx.user_id,
            "p_valid_days": body.valid_days,
        }).execute().data
    except APIError as exc:
        raise _rpc_error(exc) from exc
    invitation = data[0]
    _queue_invitation_email(ctx, invitation, raw_token)
    # The raw token is also returned once, so the link can still be copied while
    # emails go to the console provider; only its hash is stored in Supabase.
    return {"id": invitation["id"], "email": invitation["email"],
            "role": invitation["role"], "expires_at": invitation["expires_at"],
            "token": raw_token}


@router.post("/accept")
def accept_invitation(body: InvitationAccept, user_id: str = Depends(get_user_id)):
    token_hash = hashlib.sha256(body.token.encode("utf-8")).hexdigest()
    try:
        data = get_service_client().rpc("fn_accept_invitation", {
            "p_token_hash": token_hash,
            "p_user_id": user_id,
        }).execute().data
    except APIError as exc:
        raise _rpc_error(exc) from exc
    membership = data[0]
    # An invitation link should take the recipient into the organization they
    # just joined, even if they already had another active organization.
    get_service_client().rpc("fn_set_active_organization", {
        "p_user_id": user_id,
        "p_organization_id": membership["organization_id"],
    }).execute()
    return {"organization_id": membership["organization_id"], "role": membership["role"]}


@router.delete("/{invitation_id}")
def revoke_invitation(invitation_id: str, ctx: Context = Depends(require_permission("members.invite"))):
    try:
        data = get_service_client().rpc("fn_revoke_invitation", {
            "p_organization_id": ctx.organization_id,
            "p_invitation_id": invitation_id,
            "p_revoked_by": ctx.user_id,
        }).execute().data
    except APIError as exc:
        raise _rpc_error(exc) from exc
    invitation = data[0]
    return {"id": invitation["id"], "status": invitation["status"]}
