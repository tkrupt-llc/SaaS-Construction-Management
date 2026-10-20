from fastapi import APIRouter, Depends, HTTPException
from postgrest.exceptions import APIError

from ..auth import get_user_id
from ..context import Context
from ..db import get_service_client
from ..permissions import require_admin, require_member
from ..schemas.organizations import (
    ActiveOrganization, NumberingFormat, NumberingUpdate, OrganizationCreate, OrganizationProfile, OrganizationUpdate,
)

router = APIRouter(prefix="/organizations", tags=["organizations"])

ORGANIZATION_FIELDS = "id,name,legal_name,slug,timezone,fiscal_year_start_month,locale"


def _with_membership(organization: dict, user_id: str) -> dict:
    db = get_service_client()
    membership = (db.table("memberships").select("user_id,role,is_active")
                  .eq("organization_id", organization["id"]).eq("user_id", user_id)
                  .eq("is_active", True).execute().data)
    if not membership:
        # A service-role query returning no membership is treated as not found,
        # avoiding disclosure of an organization without a valid caller link.
        raise HTTPException(404, "Organization not found")
    settings = (db.table("organization_settings").select("currency")
                .eq("organization_id", organization["id"]).execute().data)
    currency = settings[0]["currency"] if settings else "USD"
    return {**organization, "currency": currency, "membership": membership[0]}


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
    organization = (get_service_client().table("organizations").update(profile_fields)
                    .eq("id", organization["id"])
                    .select(ORGANIZATION_FIELDS)
                    .execute().data[0])
    if body.currency:
        get_service_client().table("organization_settings").update(
            {"currency": body.currency, "updated_by": user_id}
        ).eq("organization_id", organization["id"]).execute()
    return _with_membership(organization, user_id)


@router.get("")
def list_my_organizations(user_id: str = Depends(get_user_id)):
    """Organizations the caller can work in. Needs no active organization, so a
    user with several memberships can always pick one."""
    rows = get_service_client().rpc("fn_my_organizations", {"p_user_id": user_id}).execute().data
    return [{"organization_id": r["organization_id"], "name": r["name"], "slug": r["slug"],
             "role": r["role"], "is_active": r["is_active_context"]} for r in rows]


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
    rows = (get_service_client().table("organizations").select(ORGANIZATION_FIELDS)
            .eq("id", ctx.organization_id).execute().data)
    if not rows:
        raise HTTPException(404, "Organization not found")
    return _with_membership(rows[0], ctx.user_id)


@router.get("/members")
def list_organization_members(ctx: Context = Depends(require_member)):
    db = get_service_client()
    memberships = (db.table("memberships").select("user_id,role,created_at")
                   .eq("organization_id", ctx.organization_id).eq("is_active", True)
                   .order("created_at").execute().data)
    if not memberships:
        return []

    user_ids = [membership["user_id"] for membership in memberships]
    users = (db.table("users").select("id,email,full_name,is_active,deleted_at")
             .in_("id", user_ids).execute().data)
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
            "joined_at": membership["created_at"],
        }
        for membership in memberships
        if membership["user_id"] in users_by_id
    ]


@router.get("/numbering", response_model=list[NumberingFormat])
def get_document_numbering(ctx: Context = Depends(require_member)):
    """Effective format for every counter key: the organization's override or the platform default."""
    return get_service_client().rpc("fn_numbering_formats", {"p_organization_id": ctx.organization_id}).execute().data


@router.patch("/numbering", response_model=list[NumberingFormat])
def update_document_numbering(body: NumberingUpdate, ctx: Context = Depends(require_admin)):
    db = get_service_client()
    known = {row["key"] for row in db.table("document_counter_types").select("key").execute().data}
    unknown = sorted({item.counter_key for item in body.formats} - known)
    if unknown:
        raise HTTPException(422, f"Unknown document type: {', '.join(unknown)}")
    rows = [{"organization_id": ctx.organization_id, "counter_key": item.counter_key,
             "prefix": item.prefix, "padding": item.padding, "updated_by": ctx.user_id}
            for item in body.formats]
    try:
        db.table("organization_numbering_formats").upsert(rows, on_conflict="organization_id,counter_key").execute()
    except APIError as exc:
        raise HTTPException(422, "Invalid numbering format") from exc
    return db.rpc("fn_numbering_formats", {"p_organization_id": ctx.organization_id}).execute().data


@router.patch("/me", response_model=OrganizationProfile)
def update_organization(body: OrganizationUpdate, ctx: Context = Depends(require_admin)):
    changes = body.model_dump(exclude_unset=True)
    currency = changes.pop("currency", None)
    if not changes and currency is None:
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
    if changes:
        try:
            db.table("organizations").update(changes).eq("id", ctx.organization_id).execute()
        except APIError as exc:
            message = str(exc).lower()
            if "duplicate key" in message or "organizations_slug_key" in message:
                raise HTTPException(409, "Organization slug already taken") from exc
            raise HTTPException(422, "Invalid organization profile") from exc
    rows = db.table("organizations").select(ORGANIZATION_FIELDS).eq("id", ctx.organization_id).execute().data
    if not rows:
        raise HTTPException(404, "Organization not found")
    return _with_membership(rows[0], ctx.user_id)
