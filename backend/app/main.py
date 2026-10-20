import re

from fastapi import Depends, FastAPI, HTTPException
from postgrest.exceptions import APIError
from pydantic import BaseModel, EmailStr, Field, field_validator

from .db import get_service_client
from .context import Context
from .permissions import require_member
from .routers import health, invitations, organizations

app = FastAPI(title="Bid Management SaaS API")
app.include_router(health.router)
app.include_router(organizations.router)
app.include_router(invitations.router)


class SignupBody(BaseModel):
    email: EmailStr
    password: str = Field(min_length=10, max_length=128)
    full_name: str = Field(min_length=1, max_length=255)
    organization_name: str = Field(min_length=1, max_length=255)
    slug: str = Field(min_length=2, max_length=63)
    timezone: str = "UTC"

    @field_validator("slug")
    @classmethod
    def slug_format(cls, v: str) -> str:
        v = v.lower()
        if not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", v):
            raise ValueError("Workspace URL may only contain lowercase letters, numbers and single hyphens")
        return v


@app.post("/signup", status_code=201)
def signup(body: SignupBody):
    """Create the first admin and their organization (plan Task 1.6)."""
    db = get_service_client()

    if db.table("organizations").select("id").eq("slug", body.slug).execute().data:
        raise HTTPException(409, "Organization slug already taken")

    # email_confirm=True skips email verification: replace with real confirmation
    # once the email service (Phase 4) exists.
    try:
        user = db.auth.admin.create_user({
            "email": body.email, "password": body.password, "email_confirm": True,
            "user_metadata": {"full_name": body.full_name},
        }).user
    except Exception:
        raise HTTPException(409, "Could not create user (email may already be registered)")

    try:
        org = db.rpc("fn_create_organization", {
            "p_name": body.organization_name, "p_slug": body.slug,
            "p_timezone": body.timezone, "p_admin_user_id": user.id,
        }).execute().data[0]
    except APIError as exc:
        # Remove the half-created account so the same email can sign up again.
        # public.users has no FK cascade from auth.users, so delete both rows.
        try:
            db.table("users").delete().eq("id", user.id).execute()
            db.auth.admin.delete_user(user.id)
        except Exception:
            pass
        message = str(exc).lower()
        if "duplicate key" in message or "organizations_slug_key" in message:
            raise HTTPException(409, "Organization slug already taken") from exc
        if "unknown timezone" in message:
            raise HTTPException(422, "Unknown timezone: use an IANA name such as America/New_York") from exc
        raise HTTPException(422, "Could not create organization") from exc
    return {"organization_id": org["id"], "user_id": user.id}


@app.get("/me")
def me(ctx: Context = Depends(require_member)):
    return {"user_id": ctx.user_id, "organization_id": ctx.organization_id, "role": ctx.role}
