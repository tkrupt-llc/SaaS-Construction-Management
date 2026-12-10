from datetime import datetime, timezone
from typing import Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..auth import get_user_id
from ..context import Context
from ..db import get_service_client
from ..errors import db_error
from ..permissions import require_member, require_permission
from ..schemas.roles import MemberRoleUpdate
from ..schemas.organizations import (
    ActiveOrganization, OrganizationCreate, OrganizationProfile, OrganizationUpdate,
)

router = APIRouter(prefix="/organizations", tags=["organizations"])

ORGANIZATION_FIELDS = "id,name,legal_name,slug,timezone,fiscal_year_start_month,locale,company_type,setup_done_at"


def _profile(organization_id: str, user_id: str, permissions: frozenset[str] | None = None) -> dict:
    """The organization as the caller sees it, with their membership. One query
    (membership, role name, organization and currency embedded); permissions come
    from the request context when the caller has one."""
    db = get_service_client()
    rows = (db.table("memberships")
            .select(f"user_id,role,is_active,roles(name),organizations!inner({ORGANIZATION_FIELDS},organization_settings(currency))")
            .eq("organization_id", organization_id).eq("user_id", user_id).eq("is_active", True)
            .execute().data)
    if not rows:
        # A service-role query returning no membership is treated as not found,
        # avoiding disclosure of an organization without a valid caller link.
        raise HTTPException(404, "Organization not found")
    member = rows[0]
    organization = dict(member["organizations"])
    settings = organization.pop("organization_settings", None) or {}
    if permissions is None:
        permissions = db.rpc("fn_member_permissions", {
            "p_organization_id": organization_id, "p_user_id": user_id,
        }).execute().data or []
    return {**organization, "currency": settings.get("currency", "USD"), "membership": {
        "user_id": member["user_id"], "role": member["role"], "is_active": member["is_active"],
        "role_name": (member["roles"] or {}).get("name", member["role"]), "permissions": sorted(permissions),
    }}


def _role_names(organization_id: str) -> dict[str, str]:
    rows = get_service_client().table("roles").select("key,name").eq("organization_id", organization_id).execute().data
    return {row["key"]: row["name"] for row in rows}


def set_company_type(organization_id: str, company_type: str, user_id: str) -> None:
    """Also sets the starter cost codes and project types while the company has no projects."""
    try:
        get_service_client().rpc("fn_set_company_type", {
            "p_organization_id": organization_id, "p_company_type": company_type, "p_actor": user_id}).execute()
    except APIError as exc:
        raise db_error(exc) from exc


@router.post("", status_code=201, response_model=OrganizationProfile)
def create_organization(body: OrganizationCreate, user_id: str = Depends(get_user_id)):
    """Create an organization for an existing authenticated user."""
    try:
        data = get_service_client().rpc("fn_create_organization", {
            "p_name": body.name,
            "p_slug": body.slug,
            "p_timezone": body.timezone,
            "p_admin_user_id": user_id,
        }).execute().data
    except APIError as exc:
        message = str(exc).lower()
        if "duplicate key" in message or "organizations_slug_key" in message:
            raise HTTPException(409, "Organization slug already taken") from exc
        if "unknown timezone" in message:
            raise HTTPException(422, "Unknown timezone: use an IANA name such as America/New_York") from exc
        raise HTTPException(422, "Could not create organization") from exc
    organization = data[0]
    # Make the new organization active before the profile update, so a failure
    # there still leaves the caller able to open and fix it.
    get_service_client().rpc("fn_set_active_organization", {
        "p_user_id": user_id,
        "p_organization_id": organization["id"],
    }).execute()
    profile_fields = {
        "legal_name": body.legal_name,
        "fiscal_year_start_month": body.fiscal_year_start_month,
        "locale": body.locale,
    }
    get_service_client().table("organizations").update(profile_fields).eq("id", organization["id"]).execute()
    if body.company_type != "both":
        set_company_type(organization["id"], body.company_type, user_id)
    if body.currency:
        get_service_client().table("organization_settings").update(
            {"currency": body.currency, "updated_by": user_id}
        ).eq("organization_id", organization["id"]).execute()
    return _profile(organization["id"], user_id)


@router.get("")
def list_my_organizations(user_id: str = Depends(get_user_id)):
    """Organizations the caller can work in. Needs no active organization, so a
    user with several memberships can always pick one."""
    db = get_service_client()
    rows = db.rpc("fn_my_organizations", {"p_user_id": user_id}).execute().data
    names = {}
    if rows:
        roles = (db.table("roles").select("organization_id,key,name")
                 .in_("organization_id", [r["organization_id"] for r in rows]).execute().data)
        names = {(role["organization_id"], role["key"]): role["name"] for role in roles}
    return [{"organization_id": r["organization_id"], "name": r["name"], "slug": r["slug"], "role": r["role"],
             "role_name": names.get((r["organization_id"], r["role"]), r["role"]),
             "is_active": r["is_active_context"]} for r in rows]


@router.put("/active")
def set_active_organization(body: ActiveOrganization, user_id: str = Depends(get_user_id)):
    try:
        get_service_client().rpc("fn_set_active_organization", {
            "p_user_id": user_id,
            "p_organization_id": str(body.organization_id),
        }).execute()
    except APIError as exc:
        # Not a member (or the organization is suspended): don't reveal which.
        raise HTTPException(404, "Organization not found") from exc
    return {"organization_id": str(body.organization_id)}


@router.get("/me", response_model=OrganizationProfile)
def get_organization(ctx: Context = Depends(require_member)):
    return _profile(ctx.organization_id, ctx.user_id, ctx.permissions)


@router.get("/me/setup")
def setup_progress(ctx: Context = Depends(require_member)):
    """Which steps of the Get started list are done."""
    return get_service_client().rpc("fn_setup_progress", {"p_organization_id": ctx.organization_id}).execute().data


@router.put("/me/setup/{step}", status_code=204)
def mark_setup_seen(step: Literal["cost_codes", "approvals"],
                    ctx: Context = Depends(require_permission("organization.manage"))):
    """Tick a step that is done by looking at its page."""
    try:
        get_service_client().rpc("fn_mark_setup_seen", {
            "p_organization_id": ctx.organization_id, "p_step": step, "p_actor": ctx.user_id}).execute()
    except APIError as exc:
        raise db_error(exc) from exc


@router.get("/members")
def list_organization_members(ctx: Context = Depends(require_permission("members.view"))):
    db = get_service_client()
    memberships = (db.table("memberships").select("user_id,role,created_at")
                   .eq("organization_id", ctx.organization_id).eq("is_active", True)
                   .order("created_at").execute().data)
    if not memberships:
        return []

    user_ids = [membership["user_id"] for membership in memberships]
    users = (db.table("users").select("id,email,full_name,is_active,deleted_at")
             .in_("id", user_ids).execute().data)
    role_names = _role_names(ctx.organization_id)
    users_by_id = {
        user["id"]: user for user in users
        if user["is_active"] and user["deleted_at"] is None
    }
    return [
        {
            "user_id": membership["user_id"],
            "email": users_by_id[membership["user_id"]]["email"],
            "full_name": users_by_id[membership["user_id"]]["full_name"],
            "role": membership["role"],
            "role_name": role_names.get(membership["role"], membership["role"]),
            "joined_at": membership["created_at"],
        }
        for membership in memberships
        if membership["user_id"] in users_by_id
    ]


@router.patch("/members/{user_id}")
def change_member_role(user_id: UUID, body: MemberRoleUpdate,
                       ctx: Context = Depends(require_permission("members.manage"))):
    try:
        membership = get_service_client().rpc("fn_set_member_role", {
            "p_organization_id": ctx.organization_id, "p_user_id": str(user_id),
            "p_role": body.role, "p_actor": ctx.user_id,
        }).execute().data[0]
    except APIError as exc:
        raise db_error(exc) from exc
    return {"user_id": membership["user_id"], "role": membership["role"],
            "role_name": _role_names(ctx.organization_id).get(membership["role"], membership["role"])}


@router.delete("/members/{user_id}", status_code=204)
def remove_member(user_id: UUID, ctx: Context = Depends(require_permission("members.manage"))):
    """Deactivate the membership. The account itself stays; the person loses access here."""
    try:
        get_service_client().rpc("fn_deactivate_member", {
            "p_organization_id": ctx.organization_id, "p_user_id": str(user_id), "p_actor": ctx.user_id,
        }).execute()
    except APIError as exc:
        raise db_error(exc) from exc


@router.patch("/me", response_model=OrganizationProfile)
def update_organization(body: OrganizationUpdate, ctx: Context = Depends(require_permission("organization.manage"))):
    changes = body.model_dump(exclude_unset=True)
    currency = changes.pop("currency", None)
    company_type = changes.pop("company_type", None)
    for flag in ("setup_done", "setup_hidden"):
        if changes.pop(flag, None):
            changes[f"{flag}_at"] = datetime.now(timezone.utc).isoformat()
    if not changes and currency is None and company_type is None:
        raise HTTPException(422, "At least one field must be provided")
    db = get_service_client()
    # Currency lives in organization_settings and is guarded by the database:
    # it cannot change once the organization has financial records.
    if currency is not None:
        try:
            db.table("organization_settings").update({"currency": currency, "updated_by": ctx.user_id})                 .eq("organization_id", ctx.organization_id).execute()
        except APIError as exc:
            if "currency cannot change" in str(exc).lower():
                raise HTTPException(409, "Currency cannot change after financial records exist") from exc
            raise HTTPException(422, "Invalid currency") from exc
    if company_type is not None:
        set_company_type(ctx.organization_id, company_type, ctx.user_id)
    if changes:
        try:
            db.table("organizations").update(changes).eq("id", ctx.organization_id).execute()
        except APIError as exc:
            message = str(exc).lower()
            if "duplicate key" in message or "organizations_slug_key" in message:
                raise HTTPException(409, "Organization slug already taken") from exc
            raise HTTPException(422, "Invalid organization profile") from exc
    return _profile(ctx.organization_id, ctx.user_id, ctx.permissions)
