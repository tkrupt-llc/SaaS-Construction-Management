import asyncio
import re
from contextlib import asynccontextmanager

from fastapi import Depends, FastAPI, HTTPException
from postgrest.exceptions import APIError
from pydantic import BaseModel, EmailStr, Field, field_validator
from supabase import create_client
from supabase_auth.errors import AuthApiError, AuthWeakPasswordError

from .config import get_settings
from .db import get_service_client
from .context import Context
from .email.worker import run_forever as run_email_worker
from .permissions import require_member
from .routers import approvals, bids, budgets, contracts, documents, cost_codes, delegations, health, holidays, invitations, notifications, organizations, project_cost_codes, project_setup, projects, roles, security, tasks, tax, trades, vendor_documents, vendors
from .routers import email_settings
from .routers import email_webhooks
from .routers import closeout, dashboards, funding, opportunities, payments, reports
from .routers import settings as settings_routes
from .schemas.organizations import CompanyType


@asynccontextmanager
async def lifespan(_app: FastAPI):
    # The email worker sends queued emails every 30 seconds (EMAIL_WORKER=off
    # disables it, e.g. when another process sends).
    worker = asyncio.create_task(run_email_worker()) if get_settings().email_worker else None
    yield
    if worker:
        worker.cancel()


app = FastAPI(title="Bid Management SaaS API", lifespan=lifespan)
app.include_router(health.router)
app.include_router(holidays.router)
app.include_router(project_setup.router)
app.include_router(projects.router)
app.include_router(opportunities.router)
app.include_router(cost_codes.router)
app.include_router(project_cost_codes.router)
app.include_router(tax.router)
app.include_router(budgets.router)
app.include_router(bids.router)
app.include_router(bids.public_router)
app.include_router(bids.board_router)
app.include_router(contracts.router)
app.include_router(documents.router)
app.include_router(contracts.defaults_router)
app.include_router(contracts.vendor_router)
app.include_router(contracts.templates_router)
app.include_router(contracts.signers_router)
app.include_router(payments.router)
app.include_router(closeout.router)
app.include_router(funding.router)
app.include_router(dashboards.router)
app.include_router(reports.router)
app.include_router(tasks.router)
app.include_router(trades.router)
app.include_router(vendors.router)
app.include_router(vendor_documents.router)
app.include_router(organizations.router)
app.include_router(invitations.router)
app.include_router(roles.router)
app.include_router(security.router)
app.include_router(settings_routes.router)
app.include_router(delegations.router)
app.include_router(approvals.router)
app.include_router(notifications.router)
app.include_router(email_settings.router)
app.include_router(email_webhooks.router)


class SignupBody(BaseModel):
    email: EmailStr
    password: str = Field(min_length=10, max_length=128)
    full_name: str = Field(min_length=1, max_length=255)
    organization_name: str = Field(min_length=1, max_length=255)
    slug: str = Field(min_length=2, max_length=63)
    timezone: str = "UTC"
    company_type: CompanyType = "both"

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
    # Checked here because Supabase's sign-up does not report an existing address
    # as an error: it returns a placeholder user, or re-sends the confirmation.
    if db.table("users").select("id").eq("email", str(body.email).lower()).execute().data:
        raise HTTPException(409, "An account with this email already exists. Sign in instead.")
    # Checked before the account exists: no confirmation email for a sign-up that would fail, and
    # nothing to undo (removing a user is slow, as many tables point at users).
    if not db.rpc("fn_is_timezone", {"p_name": body.timezone}).execute().data:
        raise HTTPException(422, "Unknown timezone: use an IANA name such as America/New_York")

    # Supabase's normal sign-up, not the admin API: when the project requires
    # email confirmation (Authentication > Sign In / Providers > Confirm email) it
    # sends the confirmation email, and the user cannot sign in until they click it.
    # Email goes through Supabase's built-in sender until the Phase 4 email service.
    # A client per request, because sign-up may store a session on the client.
    settings = get_settings()
    auth_client = create_client(settings.supabase_url, settings.supabase_anon_key)
    try:
        user = auth_client.auth.sign_up({
            "email": str(body.email), "password": body.password,
            "options": {"data": {"full_name": body.full_name}, "email_redirect_to": settings.frontend_url},
        }).user
    except AuthWeakPasswordError as exc:
        raise HTTPException(422, exc.message) from exc
    except AuthApiError as exc:
        if exc.status == 429:
            raise HTTPException(429, "Too many sign-up emails were sent recently. Please try again in a few minutes.") from exc
        if exc.code in ("user_already_exists", "email_exists"):
            raise HTTPException(409, "An account with this email already exists. Sign in instead.") from exc
        raise HTTPException(422, exc.message or "Could not create the account") from exc
    if user is None or not user.identities:
        raise HTTPException(409, "An account with this email already exists. Sign in instead.")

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
    if body.company_type != "both":
        # The account exists by now: a failure here leaves Both, which Settings can change.
        try:
            organizations.set_company_type(org["id"], body.company_type, user.id)
        except HTTPException:
            pass
    return {
        "organization_id": org["id"],
        "user_id": user.id,
        # False when the project does not require confirmation (the test project).
        "email_confirmation_required": user.email_confirmed_at is None,
    }


@app.get("/me")
def me(ctx: Context = Depends(require_member)):
    return {"user_id": ctx.user_id, "organization_id": ctx.organization_id, "role": ctx.role,
            "permissions": sorted(ctx.permissions)}
