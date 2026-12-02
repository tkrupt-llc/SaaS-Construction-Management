# Bid & Vendor Management

Multi-tenant SaaS for construction bid, vendor and financial management.
FastAPI backend, React + Vite frontend, PostgreSQL on Supabase.

## Environments

Each environment is its own Supabase project. Never point tests at a project
that holds real data: tests create users and organizations.

| Environment | Used by | Config | Status |
|---|---|---|---|
| Dev | local development | `backend/.env`, `frontend/.env.local` | in use |
| Test | pytest locally and in CI | `backend/.env.test`, GitHub secrets | in use |
| Staging | pre-release checks | not yet | planned |
| Production | customers | not yet | planned |

Env files are git-ignored. Templates: `backend/env.example`, `frontend/.env.example`.

## Database

The schema is `supabase/schema_v4_6.sql` plus the files in `supabase/migrations/`,
applied in name order by the migration runner. It records each file in
`app_migrations.applied`, so it only runs what a database has not had yet.

```bash
python scripts/migrate.py            # apply pending files (DATABASE_URL from env or backend/.env)
python scripts/migrate.py --status   # list applied and pending files
python scripts/migrate.py --env-file backend/.env.test   # target the test project
```

To change the database, add a new file `supabase/migrations/YYYYMMDD_description.sql`.
Never edit a file that has been applied: the runner refuses to continue when an
applied file's checksum changes. New `SECURITY DEFINER` functions need
`SET search_path = public, pg_temp` and `REVOKE EXECUTE ... FROM PUBLIC, anon, authenticated`,
or the Supabase security linter flags them.

### Settings

Every configurable rule is a row in `setting_definitions` (the registry): key,
module, type, default, validation, the levels it may be set at (organization,
project, contract) and the permission that edits it. A module adds its rules
with an `INSERT INTO setting_definitions` in its migration. Nothing else is needed:
the settings screens are generated from the registry, and code reads the effective
value with `fn_setting(organization_id, key, project_id, contract_id)`, which
applies the layers (contract, project, organization, plan, platform default;
the most specific wins). Do not add per-module settings tables or columns.

### Approvals

Anything that needs sign-off goes through the approval engine, not its own
approval table. The processes (go/no-go, award, change order, invoice, retention
release) are rows in `approval_processes`; each organization has a chain of steps
per process, optionally overridden per project, edited on the Approval rules
screen. A step can apply to an amount range (above one amount, up to another), so
a chain can be bands or cumulative. A module starts a request with `fn_start_approval(organization_id,
process_key, record_id, project_id, title, amount, actor)` and learns the outcome
by setting its process's `on_finish` hook to a function that takes the request
id. Until the modules exist, `python scripts/sample_approval.py --email <you>`
starts a sample request in the dev database.

A step can also have a time limit ("days to complete", business or calendar
days; business days skip the organization's weekend, set by `calendar.weekend`, and
its holidays, both under Settings, Organization). The clock
stops while a request is on hold or waiting for a clarification answer.
`fn_enqueue_reminders` (pg_cron, every 15 minutes) reminds the step's approvers
the day before it is due and every day while it is overdue; reminders are queued
in `reminders` for the email service and shown at once in the notifications bell.
Someone away can hand their approvals to a colleague for a date range
(`approval_delegations`; decisions are recorded "on behalf of" them), and those
who manage approvals can reassign a request's current step, with a reason.

A step can go to a company role, a named person, or a project role ("this
project's Project manager"); a project-role step goes to whoever holds that role
on the request's project, so a request whose chain has one needs a project.

New Supabase project: enable the `pg_cron` extension first, then run the runner
against it. It refuses to run on a non-empty, untracked database; for a database
already built from these files, run `--baseline` once.

A step can need more than one approval (`approval_steps.approvals_needed`): 1, a
number up to 10, or 0 for everyone who holds the role. `fn_step_approvals_needed` caps it
at the people able to approve at that moment, each person counts once, and one rejection
ends the request.
### Projects

A member sees a project when they are on its team, or when their role holds View
all projects or Manage all projects (`fn_user_can_see_project`; the `projects`
read policy uses it too). Team members hold project roles (Project manager, Cost
controller, ...; several per person, several people per role). Project roles grant
no permissions: they place people on the team, receive approval steps, and, when
the role "manages the project", let its holders edit the project and its team
(`fn_user_can_edit_project`; Manage all projects can edit any project). A project
always keeps someone who manages it, unless the change is made with Manage all
projects.

Each project has its own work phases (the End-to-End Flow's Project > Phase level),
copied from its type's starter phases when it is created; budgets, bid packages,
milestones and tasks are grouped under them in later phases. Progress is the
status (planning, active, on hold, completed, cancelled); the current phase is a
marker. Project types and project roles are per company, under Settings, Project
setup (Manage project setup). New companies start with seven types and six roles
(`fn_seed_project_setup`).

### Cost codes

Costs are recorded against three separate structures. **Cost codes** say what
kind of cost it is (Land, Concrete); they form one company-wide tree of up to six
levels, used by every project. **Cost types** (Labor, Materials, Equipment,
Subcontract, Professional services, Other) say how the money is spent, and are
optional on each record. **The work breakdown (WBS)** says which part of the
project, for example Tower A, then Level 1; each project has its own tree of up
to four levels. A project uses every active company code and can hide the ones
it doesn't need (`project_hidden_cost_codes`; hiding a code hides its sub-codes).

The company lists are edited under Settings, Cost codes (Manage cost codes), where
they can also be imported from and exported to Excel or CSV
(`fn_import_cost_codes`, which validates the whole file, then applies all rows or
none). A project's WBS and hidden codes are edited by whoever can edit the project.
A code, type or WBS item that is in use cannot be deleted, only turned off, and a
code in use keeps its number. "In use" is answered by `fn_cost_code_in_use`,
`fn_cost_type_in_use` and `fn_wbs_item_in_use`: a module that adds references to
them (budget lines, costs, contracts, tasks) extends those functions.

### Budgets

Each project has one budget, on its Budget tab. A line needs a cost code and may add
a phase, work breakdown item and cost type; the same combination can't repeat.
Whoever can edit the project builds a draft and submits it, which starts the `budget`
approval process (`fn_submit_budget`). Its finish hook approves the budget, which
freezes the original amounts and shows it to the project team; a rejected or
withdrawn request leaves a draft. Figures come from `v_budget_line_status`, and later
phases fill committed and paid. Line details are protected through
`fn_cost_type_in_use` and `fn_wbs_item_in_use`, and a phase on a line can't be removed.

On an approved budget, a project editor can enter the expected remaining cost on a line
(`fn_set_budget_forecast`). It moves Forecast and Variance but not the approved budget,
and clearing it returns the line to the automatic figure. Each change is kept in
`audit_log`. There is no separate ledger table: figures come from the source records.

An approved budget changes through a change request on the Budget tab
(`fn_request_budget_change`, process `budget_change`). One request adds an amount to a
line, funded from another line, a line marked as contingency, or additional funding.
Approval writes `budget_adjustments`; only additional funding raises the project total.
An approved budget takes new lines at zero, funded by a change request, and each line's
panel shows its history (`fn_budget_line_history`): the original amount, approved
changes and forecast entries.
Editors can save a named snapshot of an approved budget (`budget_snapshots`, append-only)
and compare it line by line with the budget now.

### Trades

Trades group vendors and bids. A starter list (`trades` with no organization) is shared by
every company; a company adds its own and turns off starter trades
(`organization_hidden_trades`) under Settings, Trades, with Manage vendors. Vendors
themselves belong to one company.

### Vendors

The Vendors page lists the company's vendors with trades, contacts, rating, license and
insurance dates (yellow within 30 days of expiry, red once past). Every member reads them;
Manage vendors edits. `fn_save_vendor` saves a vendor with its trades and contacts. A
vendor is turned off rather than deleted. Its documents are for Manage vendors only, in a
private bucket opened through links that last a minute.

### Bid packages

A project's Bids tab holds packages: scope, deadline, files (private `bid-files` bucket) and
lines of the approved budget. Project editors, and Manage vendors, invite vendors by email with
a link that needs no login and works until the deadline (`magic_link_tokens` holds its hash).
Vendors see scope and files through `/vendor-bids`, never the budget or other vendors.
They price each line of the package there, and may replace their bid until the deadline. Bids are
sealed (`bid_submissions` is readable only through the API) until someone who runs bidding opens
them after the deadline, which then cannot move; they are compared against the budget.

### Schedule

A project's Schedule tab lists tasks with dates, and optionally a phase, work breakdown
item, cost code and responsible person. Tasks live in `tasks`, whose bid-era fields are
now optional. Whoever can edit the project submits the schedule (`fn_submit_schedule`,
process `schedule_baseline`), which locks tasks while in review. Approval copies each
task's dates to its baseline, and slip is the end date minus the baseline end date.

### Tax codes

A company keeps a list of tax codes under Settings, Organization (Manage organization),
each with a name and a rate. One is the company default; every company starts with
**No tax 0%**. A project uses the default or picks its own code on its Settings tab
(whoever can edit the project). `fn_project_tax` answers which code is in effect. A
code that is the default or in use cannot be turned off or deleted; a module that
references tax codes extends `fn_tax_code_in_use`.

### Email

Code never sends email directly. It queues a row in `email_log` (a template name
plus the values it needs) with `fn_queue_email`, and the email worker, started
with the API, sends due emails every 30 seconds and retries a failure up to 5
times. Approval emails are queued by a trigger on `approval_decisions`, so any
module that starts approvals gets them; invitations are queued by the
invitations API. Templates live in `backend/app/email/templates.py`.

`EMAIL_PROVIDER` picks where mail goes: `console` (the default) prints each email
and saves it as an `.eml` file under `backend/.mail/`; `smtp` sends through
`SMTP_HOST`/`SMTP_PORT`, for example a local Mailpit inbox
(`docker run -p 8025:8025 -p 1025:1025 axllent/mailpit`, then open
http://localhost:8025). For production, `ses` sends through AWS SES v2 using the
standard AWS credential chain (`AWS_SES_REGION` and optional
`AWS_SES_CONFIGURATION_SET`). Set `AWS_SES_SNS_TOPIC_ARN` to the expected SNS
topic and configure the SES configuration set to publish delivery, bounce and
complaint events to it; the signed endpoint is `/webhooks/ses/events`.

Every email comes from the platform address (`EMAIL_FROM_ADDRESS`). Under Settings,
Organization, an administrator sets the display name ("<name> via <app>") and an
optional reply-to address, and can reword the subject and text of the built-in
emails; the HTML version is built from that text with values escaped. Each member
chooses email and in-app delivery per notification kind under My account
(`notification_catalog`, `notification_preferences`). Approval emails and approval
reminders follow those choices; invitations always send. Supabase Auth
confirmation mail remains controlled by Supabase Auth.

## Running locally

```bash
# backend (from backend/)
python -m venv ../.venv && ../.venv/Scripts/pip install -r requirements.txt
../.venv/Scripts/python -m uvicorn app.main:app --reload --port 8000

# frontend (from frontend/)
npm install
npm run dev        # http://localhost:5173, proxies /api to port 8000
```

## Tests

```bash
cd backend
../.venv/Scripts/python -m pytest -q
```

pytest reads `backend/.env.test` and refuses to start without it. The test
project must have **Confirm email turned off** (Authentication > Sign In / Providers >
Email), otherwise sign-up tests would send real emails; pytest checks this too.
It must also keep **TOTP (App Authenticator) MFA** enabled (Authentication >
Multi-Factor, on by default): the sign-in policy tests enroll authenticators.

Sign-in policy (MFA, session length) is enforced by the backend on every
organization-scoped request and by RLS through `fn_user_org_ids`. Both use
`fn_session_status`, which reads the access token's `aal` and `amr` claims.

Sign-up email confirmation: the dev project keeps Confirm email on, so new
accounts must click the emailed link before signing in. Until the Phase 4 email
service (AWS SES), these emails use Supabase's built-in sender, which allows
only a few emails per hour.

## CI

`.github/workflows/ci.yml` runs on every push to `main` and every pull request:

1. applies pending migrations to the test project
2. runs the backend test suite against it
3. type-checks and builds the frontend

Runs are serialized because they share the test project. Required repository
secrets (Settings > Secrets and variables > Actions): `TEST_SUPABASE_URL`,
`TEST_SUPABASE_ANON_KEY`, `TEST_SUPABASE_SERVICE_ROLE_KEY`, `TEST_DATABASE_URL`.
