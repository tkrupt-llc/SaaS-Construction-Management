"""Two-tenant test harness: two isolated organizations, each with an admin user
and one project, plus a signed-in client per tenant and a service client."""
import json
import os
import time
import urllib.request
import uuid
from dataclasses import dataclass, field
from pathlib import Path

import httpx
import pytest
from dotenv import load_dotenv
from supabase import Client, create_client

# Tests create real users and organizations, so they must never run against the
# working project in backend/.env. Locally they read backend/.env.test (the test
# project); in CI the workflow provides the test project's secrets.
TEST_ENV = Path(__file__).resolve().parents[1] / ".env.test"
if TEST_ENV.exists():
    load_dotenv(TEST_ENV, override=True)
elif os.environ.get("CI") != "true":
    pytest.exit(
        "No backend/.env.test found. Tests write test tenants, so they only run against the "
        "test Supabase project: copy backend/env.example to backend/.env.test and fill in the "
        "test project's values.",
        returncode=2,
    )

URL = os.environ["SUPABASE_URL"]
ANON = os.environ["SUPABASE_ANON_KEY"]
SERVICE = os.environ["SUPABASE_SERVICE_ROLE_KEY"]
SCHEMA_FILE = Path(__file__).resolve().parents[2] / "supabase" / "schema_v4_6.sql"


def _require_auto_confirm() -> None:
    """Sign-up tests use @example.com addresses. With "Confirm email" on, every run
    would send real confirmation emails that bounce, so the test project must
    auto-confirm. Supabase Auth's public settings endpoint reports it."""
    request = urllib.request.Request(f"{URL}/auth/v1/settings", headers={"apikey": ANON})
    with urllib.request.urlopen(request, timeout=20) as response:
        settings = json.load(response)
    if not settings.get("mailer_autoconfirm"):
        pytest.exit(
            "The test project has 'Confirm email' turned on, so sign-up tests would send real "
            "emails. Turn it off in the test project: Authentication > Sign In / Providers > "
            "Email > Confirm email.",
            returncode=2,
        )


_require_auto_confirm()


@dataclass
class Tenant:
    org_id: str
    user_id: str
    project_id: str
    client: Client  # signed in as this tenant's admin (authenticated role, RLS applies)
    seeded: dict = field(default_factory=dict)       # table -> id of the row seeded for this tenant
    seed_errors: dict = field(default_factory=dict)  # table -> error text if seeding failed


@pytest.fixture(scope="session")
def service() -> Client:
    return create_client(URL, SERVICE)


@pytest.fixture(scope="session")
def anon() -> Client:
    return create_client(URL, ANON)


def _retry_connect(call, attempts: int = 3):
    """Retry a call whose connection never opened. CI runners occasionally time out
    on the TLS handshake to Supabase, and one such timeout in a module fixture errors
    every test in that module. Only connect errors are retried: the request was never
    sent, so retrying cannot create a row twice."""
    for attempt in range(attempts):
        try:
            return call()
        except (httpx.ConnectTimeout, httpx.ConnectError):
            if attempt == attempts - 1:
                raise
            time.sleep(2 * (attempt + 1))


def _make_tenant(service: Client, label: str) -> Tenant:
    tag = uuid.uuid4().hex[:8]
    # example.test is reserved and rejected by Pydantic's strict EmailStr check.
    email, password = f"{label}-{tag}@example.com", uuid.uuid4().hex + "Aa1!"

    user = _retry_connect(lambda: service.auth.admin.create_user(
        {"email": email, "password": password, "email_confirm": True}
    )).user  # trigger fn_handle_new_auth_user creates public.users

    org = _retry_connect(lambda: service.rpc(
        "fn_create_organization",
        {"p_name": f"Test {label} {tag}", "p_slug": f"test-{label}-{tag}",
         "p_timezone": "UTC", "p_admin_user_id": user.id},
    ).execute()).data[0]

    project = _retry_connect(lambda: service.table("projects").insert(
        {"organization_id": org["id"], "name": f"{label} project", "created_by": user.id}
    ).execute()).data[0]

    client = create_client(URL, ANON)
    _retry_connect(lambda: client.auth.sign_in_with_password({"email": email, "password": password}))
    tenant = Tenant(org["id"], user.id, project["id"], client)
    _seed(service, tenant, label)
    return tenant


def _seed(service: Client, t: Tenant, label: str) -> None:
    """One row per tenant in a spread of tables, so isolation tests have real data to leak."""
    def put(table: str, row: dict):
        try:
            data = service.table(table).insert({"organization_id": t.org_id, **row}).execute().data[0]
            t.seeded[table] = data["id"] if "id" in data else data.get("organization_id")
            return data
        except Exception as e:  # report, don't hide: a failed seed is a finding
            t.seed_errors[table] = str(e)[:300]

    vendor = put("vendors", {"company_name": f"Vendor {label}"})
    if vendor:
        put("vendor_contacts", {"vendor_id": vendor["id"], "full_name": f"Contact {label}", "email": f"c-{label}@example.test"})
    put("holidays", {"holiday_date": "2030-01-01", "name": f"Holiday {label}", "source": "manual"})
    put("cost_codes", {"code": f"{label.upper()}-100", "name": f"Code {label}"})
    put("opportunities", {"name": f"Opp {label}", "opportunity_type": "raw_land", "created_by": t.user_id})
    put("funding_sources", {"project_id": t.project_id, "source_type": "bank_loan", "name": f"Loan {label}",
                            "committed_amount": 1000, "created_by": t.user_id})
    put("lessons_learned", {"project_id": t.project_id, "category": "delay", "description": f"Lesson {label}",
                            "recorded_by": t.user_id})
    trade = service.table("trades").select("id").limit(1).execute().data
    if not trade:  # trades is a global table with no seed data yet; create one for the tests
        trade = service.table("trades").insert({"name": "Test Trade", "phase": "both"}).execute().data
    if trade:
        put("tasks", {"project_id": t.project_id, "trade_id": trade[0]["id"], "name": f"Task {label}",
                      "phase": "development", "bid_type": "competitive", "created_by": t.user_id})
    else:
        t.seed_errors["tasks"] = "no rows in trades to reference"


@pytest.fixture(scope="session")
def tenant_a(service) -> Tenant:
    return _make_tenant(service, "a")


@pytest.fixture(scope="session")
def tenant_b(service) -> Tenant:
    return _make_tenant(service, "b")
