-- ============================================================================
-- Bid Management & Vendor Coordination System
-- Multi-Tenant Database Schema — PostgreSQL / Supabase
-- ============================================================================
-- Version:  4.6 (multi-tenant, hardened; financial arm with enforced controls; budgets and cost codes;
--           feasibility, funding and cash flow, accounting export, FX, closeout, benchmarks;
--           application-layer foundations: sign-in context, backend call layer, file storage,
--           scheduled reminders, billing provider sync, AI review)
-- Date:     October 12, 2026
-- Tables:   76  (67 in v4.5 + user_organization_context, auth_events, audit_log, idempotency_keys,
--                files, reminders, billing_invoices, ai_reviews, ai_review_findings;
--                v4.5 had added: opportunities, feasibility_scenarios, feasibility_reviews,
--                funding_sources, funding_draws, project_cash_entries, accounting_exports,
--                accounting_export_items, exchange_rates, contract_closeout, punch_list_items,
--                project_closeout_documents, lessons_learned)
-- Engine:   PostgreSQL 15+ via Supabase
-- Model:    Shared tables + organization_id on every tenant-owned row,
--           enforced by Row-Level Security, parent-copy triggers, and
--           same-organization link checks.
-- ============================================================================
--
-- TABLE GROUPS:
--   0. Tenancy Core              (4 tables: organizations, memberships, organization_counters, organization_invitations)
--   1. Access Control            (1 table,  global)
--   2. Trade & Vendor Management (6 tables; trades is global; + vendor_bank_accounts)
--   3. Project & Task Management (3 tables)
--   4. Bid Lifecycle             (11 tables)
--   5. Award & Contract          (4 tables: awards, contracts, docusign_envelopes + change_orders)
--   6. Milestone Tracking        (6 tables)
--   7. Communication & Audit     (3 tables)
--   8. System Configuration      (2 tables)
--   9. Financial Arm             (3 tables: invoices, invoice_approvals, payments)
--  10. SaaS Configuration & Billing (6 tables: organization_settings, organization_settings_history,
--                                    plans, subscriptions, billing_events, billing_webhook_inbox)
--  11. Budgets & Cost Control   (5 tables: cost_codes, budgets, budget_lines, budget_adjustments,
--                                contract_budget_allocations)
--  12. Feasibility & Funding    (6 tables: opportunities, feasibility_scenarios, feasibility_reviews,
--                                funding_sources, funding_draws, project_cash_entries)
--  13. Accounting Export & FX   (3 tables: accounting_exports, accounting_export_items, exchange_rates)
--  14. Closeout                 (4 tables: contract_closeout, punch_list_items,
--                                project_closeout_documents, lessons_learned)
--  15. Application Layer        (9 tables: user_organization_context, auth_events, audit_log,
--                                idempotency_keys, files, reminders, billing_invoices,
--                                ai_reviews, ai_review_findings)
--
-- TENANCY RULES:
--   • GLOBAL tables (no organization_id): users, trades, plans, billing_webhook_inbox,
--     user_organization_context and auth_events (user-scoped).
--     plans is readable by clients (without provider price ids); billing_webhook_inbox
--     is backend-only.
--   • ROOT tables (backend supplies organization_id on insert):
--       projects, vendors, bid_templates, contract_signers, holidays,
--       notifications, email_log, organization_invitations,
--       organization_settings, organization_settings_history,
--       subscriptions, billing_events, cost_codes, opportunities, exchange_rates,
--       accounting_exports, audit_log, idempotency_keys, files, reminders,
--       billing_invoices, ai_reviews.
--   • CHILD tables (organization_id is copied from the parent row by
--     trg_00_org_inherit; a mismatching value is rejected): all other tables,
--     including invoices, invoice_approvals, payments, change_orders,
--     vendor_bank_accounts, budgets, budget_lines, budget_adjustments,
--     contract_budget_allocations, feasibility_scenarios, feasibility_reviews,
--     funding_sources, funding_draws, project_cash_entries, accounting_export_items,
--     contract_closeout, punch_list_items, project_closeout_documents, lessons_learned, ai_review_findings.
--   • Cross-links (e.g. invitation -> vendor) are checked by trg_01_org_same_*.
--   • CLIENTS ARE READ-ONLY: the 'authenticated' role can only SELECT (RLS by
--     membership). All writes go through the backend (service_role).
--   • service_role BYPASSES RLS. Defence in depth: every RPC takes an
--     p_organization_id and asserts that each id it receives belongs to it;
--     organization_id on ROOT rows is frozen once written.
--   • MONEY CONTROLS ARE ENFORCED IN THE DATABASE (v4.3): milestone certification
--     caps invoices, the approval chain cannot be skipped, executed contract
--     amounts change only through change orders, and payments / invoices are
--     never hard-deleted. See Section 11.
--
-- CONVENTIONS:
--   • All PKs are UUID (gen_random_uuid)
--   • Timestamps use TIMESTAMPTZ (timezone-aware)
--   • Soft deletes via deleted_at on core entities
--   • Status fields use CHECK constraints (not enums — easier to extend)
--   • ON DELETE RESTRICT on most FKs (audit-safe; we soft-delete, never hard-delete)
--   • ON DELETE CASCADE only on tightly-coupled child rows
--   • ON DELETE SET NULL on optional/advisory FKs
-- ============================================================================


-- ============================================================================
-- EXTENSIONS
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";   -- gen_random_uuid()


-- ============================================================================
-- SECTION 1: REUSABLE HELPER FUNCTIONS
-- ============================================================================

CREATE OR REPLACE FUNCTION fn_set_updated_at()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;


-- ============================================================================
-- SECTION 2: TABLE DEFINITIONS
-- ============================================================================

-- ========================================
-- GROUP 1: ACCESS CONTROL (global)
-- ========================================

-- Users (extends Supabase auth.users). A user is a login identity and may
-- belong to many organizations through memberships.
-- users.role is retained for backward compatibility; memberships.role is the
-- per-organization role used by tenant-aware logic.
CREATE TABLE users (
  id            UUID          PRIMARY KEY,
  email         VARCHAR(255)  NOT NULL UNIQUE,
  full_name     VARCHAR(255)  NOT NULL,
  role          VARCHAR(20)   NOT NULL CHECK (role IN ('admin', 'project_manager')),
  is_active     BOOLEAN       NOT NULL DEFAULT TRUE,
  invited_by    UUID          REFERENCES users(id) ON DELETE SET NULL,
  created_at    TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at    TIMESTAMPTZ
);

COMMENT ON TABLE  users           IS 'Global user identities extending Supabase auth.users. Organization access is granted via memberships.';
COMMENT ON COLUMN users.id        IS 'Matches auth.users.id — set on insert, not auto-generated.';
COMMENT ON COLUMN users.role      IS 'Legacy global role. Per-organization role lives in memberships.role.';
COMMENT ON COLUMN users.invited_by IS 'User who sent the invite. NULL for bootstrap/dashboard-seeded users.';
COMMENT ON COLUMN users.deleted_at IS 'Soft delete. NULL = active record.';


-- ========================================
-- GROUP 0: TENANCY CORE
-- ========================================

CREATE TABLE organizations (
  id          UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  name        VARCHAR(255)  NOT NULL,
  legal_name  VARCHAR(255),
  slug        VARCHAR(63)   NOT NULL UNIQUE
                            CHECK (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  timezone    VARCHAR(64)   NOT NULL DEFAULT 'UTC',
  fiscal_year_start_month SMALLINT NOT NULL DEFAULT 1
                            CHECK (fiscal_year_start_month BETWEEN 1 AND 12),
  locale      VARCHAR(35)  NOT NULL DEFAULT 'en-US',
  status      VARCHAR(20)   NOT NULL DEFAULT 'active'
                            CHECK (status IN ('active', 'suspended')),
  created_at  TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at  TIMESTAMPTZ
);

COMMENT ON TABLE  organizations          IS 'One row per customer company (tenant). Soft-deleted.';
COMMENT ON COLUMN organizations.slug     IS 'URL-safe unique identifier (lowercase letters, digits, hyphens).';
COMMENT ON COLUMN organizations.timezone IS 'IANA timezone (validated by trigger). Defines "today" for business-day, overdue and holiday logic.';
COMMENT ON COLUMN organizations.status   IS 'suspended = members lose access via RLS; data is kept.';


CREATE TABLE memberships (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  user_id          UUID          NOT NULL REFERENCES users(id)         ON DELETE RESTRICT,
  role             VARCHAR(20)   NOT NULL CHECK (role IN ('admin', 'project_manager')),
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  invited_by       UUID          REFERENCES users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  UNIQUE (organization_id, user_id)
);

COMMENT ON TABLE memberships IS 'Which user belongs to which organization, and in what role. A user may belong to several organizations.';


-- Per-organization counters (currently: contract numbering).
CREATE TABLE organization_counters (
  organization_id       UUID         PRIMARY KEY REFERENCES organizations(id) ON DELETE CASCADE,
  next_contract_number  BIGINT       NOT NULL DEFAULT 1 CHECK (next_contract_number >= 1),
  updated_at            TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE organization_counters IS 'Atomic per-organization counters. Written only by SECURITY DEFINER functions, never by clients.';


-- Invitations (ROOT): how people join an organization. The raw token is emailed
-- and never stored; accepting an invitation (backend) creates a membership.
-- token_hash is GLOBALLY unique: the accept-invite page looks it up before the
-- organization is known.
CREATE TABLE organization_invitations (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  email            VARCHAR(255)  NOT NULL,
  role             VARCHAR(20)   NOT NULL CHECK (role IN ('admin', 'project_manager')),
  token_hash       VARCHAR(255)  NOT NULL UNIQUE,
  status           VARCHAR(20)   NOT NULL DEFAULT 'pending'
                                 CHECK (status IN ('pending', 'accepted', 'revoked', 'expired')),
  invited_by       UUID          REFERENCES users(id) ON DELETE SET NULL,
  expires_at       TIMESTAMPTZ   NOT NULL,
  accepted_by      UUID          REFERENCES users(id) ON DELETE SET NULL,
  accepted_at      TIMESTAMPTZ,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

-- One open invitation per email per organization.
CREATE UNIQUE INDEX uq_org_invitations_one_pending
  ON organization_invitations (organization_id, lower(email))
  WHERE status = 'pending';

COMMENT ON TABLE organization_invitations IS 'Pending/closed invitations to join an organization. Written only by the backend. Clients may read non-secret columns, admins only.';
COMMENT ON COLUMN organization_invitations.token_hash IS 'SHA-256 of the emailed token. GLOBALLY unique. Never exposed to clients (column-level privilege).';


-- ========================================
-- GROUP 2: TRADE & VENDOR MANAGEMENT
-- ========================================

-- Trades: controlled lookup, GLOBAL (shared by all organizations)
CREATE TABLE trades (
  id          UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  name        VARCHAR(100)  NOT NULL UNIQUE,
  phase       VARCHAR(20)   NOT NULL CHECK (phase IN ('due_diligence', 'development', 'both')),
  is_active   BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at  TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at  TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  trades       IS 'GLOBAL controlled list of trade/scope categories shared by all organizations.';
COMMENT ON COLUMN trades.phase IS '"both" = appears in Due Diligence and Development phase dropdowns.';


-- Vendors (ROOT): owned by exactly one organization
CREATE TABLE vendors (
  id                         UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id            UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  company_name               VARCHAR(255)  NOT NULL,
  address                    TEXT,
  city                       VARCHAR(100),
  state                      VARCHAR(50),
  zip_code                   VARCHAR(20),
  latitude                   DECIMAL(10,7),
  longitude                  DECIMAL(10,7),
  insurance_expiration_date  DATE,
  insurance_coverage_amount  DECIMAL(15,2) CHECK (insurance_coverage_amount >= 0),
  bonding_capacity           DECIMAL(15,2) CHECK (bonding_capacity >= 0),
  max_active_jobs            INTEGER       CHECK (max_active_jobs >= 0),
  current_active_jobs        INTEGER       NOT NULL DEFAULT 0 CHECK (current_active_jobs >= 0),
  onboarding_status          VARCHAR(20)   NOT NULL DEFAULT 'pending'
                                           CHECK (onboarding_status IN ('pending', 'partial', 'complete')),
  status                     VARCHAR(20)   NOT NULL DEFAULT 'active'
                                           CHECK (status IN ('active', 'inactive', 'suspended')),
  notes                      TEXT,
  created_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at                 TIMESTAMPTZ
);

COMMENT ON TABLE  vendors                    IS 'Vendor companies, private to one organization. Soft-deleted, never hard-deleted.';
COMMENT ON COLUMN vendors.latitude           IS 'Geocoded from address for distance filtering.';
COMMENT ON COLUMN vendors.longitude          IS 'Geocoded from address for distance filtering.';
COMMENT ON COLUMN vendors.current_active_jobs IS 'Maintained by DB triggers on award/contract status changes.';
COMMENT ON COLUMN vendors.onboarding_status  IS 'Managed manually by PM. pending → partial → complete.';


CREATE TABLE vendor_contacts (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  vendor_id        UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  full_name        VARCHAR(255)  NOT NULL,
  email            VARCHAR(255)  NOT NULL,
  phone            VARCHAR(50),
  title            VARCHAR(100),
  is_primary       BOOLEAN       NOT NULL DEFAULT FALSE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE vendor_contacts IS 'Individual contacts within a vendor company. Bid invitations target contacts.';


CREATE TABLE vendor_trades (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  vendor_id        UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  trade_id         UUID          NOT NULL REFERENCES trades(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  UNIQUE (vendor_id, trade_id)
);

COMMENT ON TABLE vendor_trades IS 'Many-to-many: vendors ↔ trades. Powers auto-filtering in bid invitation flow.';


CREATE TABLE vendor_documents (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  vendor_id        UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  document_type    VARCHAR(30)   NOT NULL
                                 CHECK (document_type IN ('w9', 'insurance_certificate', 'master_trade_agreement')),
  file_name        VARCHAR(255)  NOT NULL,
  file_path        TEXT          NOT NULL,
  file_size        BIGINT,
  expiration_date  DATE,
  status           VARCHAR(20)   NOT NULL DEFAULT 'valid'
                                 CHECK (status IN ('valid', 'expired', 'pending_review')),
  uploaded_by      UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  uploaded_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  vendor_documents                 IS 'Three required onboarding docs: W-9, Insurance Certificate, Master Trade Agreement.';
COMMENT ON COLUMN vendor_documents.file_path       IS 'Storage path (vendor-documents bucket). New uploads are prefixed with the organization_id.';
COMMENT ON COLUMN vendor_documents.expiration_date IS 'Applicable to insurance certificates. NULL for non-expiring docs.';


-- ========================================
-- GROUP 3: PROJECT & TASK MANAGEMENT
-- ========================================

-- Projects (ROOT)
CREATE TABLE projects (
  id                  UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id     UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  name                VARCHAR(255)  NOT NULL,
  description         TEXT,
  address             TEXT,
  city                VARCHAR(100),
  state               VARCHAR(50),
  zip_code            VARCHAR(20),
  latitude            DECIMAL(10,7),
  longitude           DECIMAL(10,7),
  budget              DECIMAL(15,2) CHECK (budget >= 0),
  status              VARCHAR(20)   NOT NULL DEFAULT 'planning'
                                    CHECK (status IN ('planning', 'active', 'on_hold', 'completed', 'cancelled')),
  start_date          DATE,
  estimated_end_date  DATE,
  archived_at         TIMESTAMPTZ,
  archived_by         UUID          REFERENCES users(id) ON DELETE SET NULL,
  created_by          UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at          TIMESTAMPTZ
);

COMMENT ON TABLE  projects             IS 'Construction projects. Soft-deleted.';
COMMENT ON COLUMN projects.latitude    IS 'Geocoded from address. Used to calc distance to vendor locations.';
COMMENT ON COLUMN projects.longitude   IS 'Geocoded from address. Used to calc distance to vendor locations.';
COMMENT ON COLUMN projects.archived_at IS 'When project was archived. NULL = not archived. Separate from deleted_at (soft delete).';
COMMENT ON COLUMN projects.archived_by IS 'User who archived the project. NULL when not archived.';


CREATE TABLE project_documents (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
  file_name        VARCHAR(255)  NOT NULL,
  file_path        TEXT          NOT NULL,
  file_type        VARCHAR(255),
  file_size        BIGINT,
  document_kind    VARCHAR(20)   NOT NULL DEFAULT 'reference' CHECK (document_kind IN ('reference', 'scope_of_work')),
  uploaded_by      UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  uploaded_at      TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  project_documents               IS 'Docs uploaded at project level. Shared to vendors via bid_package_documents.';
COMMENT ON COLUMN project_documents.file_path     IS 'Storage path (project-documents bucket). New uploads are prefixed with the organization_id.';
COMMENT ON COLUMN project_documents.document_kind IS 'reference = general project doc, selectable into bid packages. scope_of_work = per-package SoW (referenced by bid_packages.scope_of_work_document_id); filtered OUT of the selectable reference pool.';


CREATE TABLE tasks (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL REFERENCES projects(id) ON DELETE RESTRICT,
  trade_id         UUID          NOT NULL REFERENCES trades(id) ON DELETE RESTRICT,
  name             VARCHAR(255)  NOT NULL,
  description      TEXT,
  phase            VARCHAR(20)   NOT NULL CHECK (phase IN ('due_diligence', 'development')),
  bid_type         VARCHAR(20)   NOT NULL CHECK (bid_type IN ('competitive', 'direct_assign', 'internal')),
  budget_estimate  DECIMAL(15,2) CHECK (budget_estimate >= 0),
  sort_order       INTEGER       NOT NULL DEFAULT 0,
  status           VARCHAR(20)   NOT NULL DEFAULT 'draft'
                                 CHECK (status IN ('draft', 'bidding', 'evaluating', 'awarded',
                                                   'in_progress', 'completed', 'cancelled')),
  created_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at       TIMESTAMPTZ
);

COMMENT ON TABLE  tasks            IS 'Fundamental work unit. 1 task = 1 trade = 1 award = 1 contract. Soft-deleted.';
COMMENT ON COLUMN tasks.phase      IS 'due_diligence or development. Filters the trade dropdown for this task.';
COMMENT ON COLUMN tasks.bid_type   IS 'competitive = full pipeline, direct_assign = PM picks vendor, internal = budget line only.';
COMMENT ON COLUMN tasks.sort_order IS 'Numeric ordering for chronological display and budgeting views.';


-- ========================================
-- GROUP 4: BID LIFECYCLE
-- ========================================

-- Bid templates (ROOT): defines bid format per trade
CREATE TABLE bid_templates (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  trade_id         UUID          REFERENCES trades(id) ON DELETE RESTRICT,
  name             VARCHAR(255)  NOT NULL,
  is_lump_sum      BOOLEAN       NOT NULL DEFAULT TRUE,
  created_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  bid_templates             IS 'Defines bid format per trade: lump sum vs. structured line items. Private to one organization.';
COMMENT ON COLUMN bid_templates.is_lump_sum IS 'TRUE = vendor submits one total. FALSE = vendor fills predefined line items.';


CREATE TABLE bid_template_items (
  id                UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_template_id   UUID          NOT NULL REFERENCES bid_templates(id) ON DELETE CASCADE,
  description       VARCHAR(255)  NOT NULL,
  item_type         VARCHAR(20)   NOT NULL CHECK (item_type IN ('lump_sum', 'unit_price')),
  unit_of_measure   VARCHAR(50),
  sort_order        INTEGER       NOT NULL DEFAULT 0
);

COMMENT ON TABLE bid_template_items IS 'Predefined line item rows for structured bid templates. Vendors fill in qty/prices.';


-- Bid packages: one bidding round per task (supports rebidding)
CREATE TABLE bid_packages (
  id                         UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id            UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  task_id                    UUID          NOT NULL REFERENCES tasks(id) ON DELETE RESTRICT,
  round_number               INTEGER       NOT NULL DEFAULT 1,
  deadline                   TIMESTAMPTZ   NOT NULL,
  instructions               TEXT,
  desired_start_date         DATE,
  scope_of_work_document_id  UUID          REFERENCES project_documents(id) ON DELETE RESTRICT,
  status                     VARCHAR(20)   NOT NULL DEFAULT 'open'
                                           CHECK (status IN ('open', 'closed', 'evaluating', 'cancelled')),
  bid_template_id            UUID          REFERENCES bid_templates(id) ON DELETE RESTRICT,
  created_by                 UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  cancelled_by               UUID          REFERENCES users(id) ON DELETE SET NULL,
  cancelled_at               TIMESTAMPTZ,
  created_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  bid_packages              IS 'A bidding round for a task. Multiple rounds via round_number for rebidding. RULE: must not be created for tasks with bid_type = internal (enforced at application layer).';
COMMENT ON COLUMN bid_packages.round_number IS 'Auto-set by trigger: round 1 = first attempt, round 2 = rebid, etc.';
COMMENT ON COLUMN bid_packages.scope_of_work_document_id IS 'Scope of Work for this round (a project_documents row, document_kind = scope_of_work). Mandatory at the application layer; nullable in-DB only to avoid backfilling pre-feature rows. ON DELETE RESTRICT protects it as a contract record.';
COMMENT ON COLUMN bid_packages.instructions IS 'Optional bid-submission instructions shown to vendors in the bid portal and invitation email. Distinct from tasks.description (scope of work).';
COMMENT ON COLUMN bid_packages.desired_start_date IS 'Target start date for this bidding round. NULL = flexible/none; the timeline scoring dimension is neutralized when NULL.';
COMMENT ON COLUMN bid_packages.cancelled_by IS 'Who voided this round (status = cancelled). NULL for every other status. NOTE: this is the SECOND FK from bid_packages to users, so a bare users(...) PostgREST embed on this table is ambiguous; resolve the name with an explicit lookup.';
COMMENT ON COLUMN bid_packages.cancelled_at IS 'When the round was voided. Paired with cancelled_by.';


CREATE TABLE bid_package_documents (
  id                   UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_package_id       UUID         NOT NULL REFERENCES bid_packages(id) ON DELETE CASCADE,
  project_document_id  UUID         NOT NULL REFERENCES project_documents(id) ON DELETE RESTRICT,
  created_at           TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

  UNIQUE (bid_package_id, project_document_id)
);

COMMENT ON TABLE bid_package_documents IS 'Links project docs to bid packages. PM selects which docs to include with invitations.';


-- Bid invitations: one per vendor per bid package
CREATE TABLE bid_invitations (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_package_id     UUID          NOT NULL REFERENCES bid_packages(id) ON DELETE RESTRICT,
  vendor_id          UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  vendor_contact_id  UUID          NOT NULL REFERENCES vendor_contacts(id) ON DELETE RESTRICT,
  status             VARCHAR(20)   NOT NULL DEFAULT 'sent'
                                   CHECK (status IN ('pending_send', 'sent', 'send_failed',
                                                     'opened', 'submitted', 'declined',
                                                     'expired', 'no_response')),
  sent_at            TIMESTAMPTZ,
  opened_at          TIMESTAMPTZ,
  responded_at       TIMESTAMPTZ,
  created_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  UNIQUE (bid_package_id, vendor_id)
);

COMMENT ON TABLE  bid_invitations        IS 'Individual invitation per vendor per bid package. Tracks delivery and response status.';
COMMENT ON COLUMN bid_invitations.status IS 'pending_send = row created, email not yet sent; sent = email accepted by provider; send_failed = provider rejected (recoverable via resend, which mints a fresh token); opened = vendor viewed the portal; submitted/declined = vendor outcomes. no_response is the single terminal "invited, did not bid" status, written by both the post-deadline transition and a PM closing bidding early. expired is retained in the CHECK for legacy rows only and is no longer written.';


-- Bid submissions: vendor's actual bid response
CREATE TABLE bid_submissions (
  id                        UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id           UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_invitation_id         UUID          NOT NULL REFERENCES bid_invitations(id) ON DELETE RESTRICT,
  vendor_id                 UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  total_amount              DECIMAL(15,2) CHECK (total_amount >= 0),
  status                    VARCHAR(20)   NOT NULL DEFAULT 'draft'
                                          CHECK (status IN ('draft', 'submitted', 'under_review', 'accepted', 'rejected')),
  is_draft                  BOOLEAN       NOT NULL DEFAULT TRUE,
  is_direct_assign          BOOLEAN       NOT NULL DEFAULT FALSE,
  submitted_at              TIMESTAMPTZ,
  vendor_notes              TEXT,
  proposed_start_date       DATE,
  sow_attested_name         VARCHAR(255),
  sow_attested_at           TIMESTAMPTZ,
  supersedes_submission_id  UUID          REFERENCES bid_submissions(id) ON DELETE RESTRICT,
  is_superseded             BOOLEAN       NOT NULL DEFAULT FALSE,
  revision_number           INTEGER       NOT NULL DEFAULT 1 CHECK (revision_number >= 1),
  created_at                TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT chk_bid_submissions_supersedes_not_self
    CHECK (supersedes_submission_id IS NULL OR supersedes_submission_id != id)
);

COMMENT ON TABLE  bid_submissions                  IS 'Vendor bid response. Supports draft state for auto-save and revision chains.';
COMMENT ON COLUMN bid_submissions.is_draft         IS 'TRUE while vendor is editing. Set FALSE on final submission.';
COMMENT ON COLUMN bid_submissions.is_direct_assign IS 'TRUE for synthetic submissions created via direct_assign flow.';
COMMENT ON COLUMN bid_submissions.vendor_id        IS 'Denormalized for query perf. Enforced = bid_invitations.vendor_id by trigger.';
COMMENT ON COLUMN bid_submissions.supersedes_submission_id IS 'Chain pointer to the predecessor submission. NULL = original. RESTRICT delete (audit chain).';
COMMENT ON COLUMN bid_submissions.is_superseded    IS 'TRUE when a newer revision exists. Trigger-maintained by fn_flip_superseded_on_revision_finalize.';
COMMENT ON COLUMN bid_submissions.revision_number  IS 'Human-visible version number. 1 = original. Each revision increments by 1 (enforced by fn_enforce_supersession_chain).';
COMMENT ON COLUMN bid_submissions.proposed_start_date IS 'Vendor''s committed start date. Required on submit when the package has a desired date. proposed <= desired = on time.';
COMMENT ON COLUMN bid_submissions.sow_attested_name IS 'Vendor-typed company name attesting they reviewed the package SoW. Required at submit; re-typed fresh on every revision.';
COMMENT ON COLUMN bid_submissions.sow_attested_at  IS 'Server-stamped UTC attestation timestamp. Set only at finalize (submit), never on draft/autosave.';


CREATE TABLE bid_line_items (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_submission_id  UUID          NOT NULL REFERENCES bid_submissions(id) ON DELETE CASCADE,
  description        VARCHAR(255)  NOT NULL,
  item_type          VARCHAR(20)   NOT NULL CHECK (item_type IN ('lump_sum', 'unit_price')),
  quantity           DECIMAL(12,2) CHECK (quantity >= 0),
  unit_of_measure    VARCHAR(50),
  unit_price         DECIMAL(15,2) CHECK (unit_price >= 0),
  lump_sum_amount    DECIMAL(15,2) CHECK (lump_sum_amount >= 0),
  line_total         DECIMAL(15,2) NOT NULL CHECK (line_total >= 0),
  sort_order         INTEGER       NOT NULL DEFAULT 0
);

COMMENT ON TABLE  bid_line_items            IS 'Pricing rows within a bid. Supports lump sum and unit pricing in the same submission.';
COMMENT ON COLUMN bid_line_items.line_total IS 'qty × unit_price for unit items, or lump_sum_amount for lump sum items.';


CREATE TABLE bid_attachments (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_submission_id  UUID          NOT NULL REFERENCES bid_submissions(id) ON DELETE CASCADE,
  file_name          VARCHAR(255)  NOT NULL,
  file_path          TEXT          NOT NULL,
  file_type          VARCHAR(255),
  file_size          BIGINT,
  uploaded_at        TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  bid_attachments           IS 'Docs vendors upload with bids (updated W-9, signed Scope of Work).';
COMMENT ON COLUMN bid_attachments.file_path IS 'Path in storage (bid-attachments bucket). New uploads are prefixed with the organization_id.';


CREATE TABLE bid_scores (
  id                    UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id       UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_submission_id     UUID          NOT NULL UNIQUE REFERENCES bid_submissions(id) ON DELETE CASCADE,
  price_score           DECIMAL(5,2)  CHECK (price_score       BETWEEN 0 AND 100),
  compliance_score      DECIMAL(5,2)  CHECK (compliance_score  BETWEEN 0 AND 100),
  performance_score     DECIMAL(5,2)  CHECK (performance_score BETWEEN 0 AND 100),
  capacity_score        DECIMAL(5,2)  CHECK (capacity_score    BETWEEN 0 AND 100),
  timeline_score        DECIMAL(5,2)  CHECK (timeline_score    BETWEEN 0 AND 100),
  total_weighted_score  DECIMAL(5,2)  CHECK (total_weighted_score BETWEEN 0 AND 100),
  scoring_metadata      JSONB,
  scored_at             TIMESTAMPTZ,
  scored_by             UUID          REFERENCES users(id) ON DELETE SET NULL
);

COMMENT ON TABLE  bid_scores                  IS 'Weighted scores per bid submission. One score record per submission.';
COMMENT ON COLUMN bid_scores.scored_by        IS 'NULL = system-generated score. Non-NULL = manually adjusted by a user.';
COMMENT ON COLUMN bid_scores.scoring_metadata IS 'JSONB snapshot of scoring breakdown and weights used at time of scoring.';


-- PM-initiated request asking a single vendor to revise a submitted bid.
-- Lifecycle: pending -> submitted | declined | expired | cancelled.
-- One pending request per invitation (partial unique index); terminal rows are history.
CREATE TABLE bid_revision_requests (
  id                      UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id         UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_invitation_id       UUID          NOT NULL REFERENCES bid_invitations(id) ON DELETE RESTRICT,
  original_submission_id  UUID          NOT NULL REFERENCES bid_submissions(id) ON DELETE RESTRICT,
  pm_note                 TEXT          NOT NULL CHECK (length(pm_note) > 0),
  revision_deadline       TIMESTAMPTZ   NOT NULL,
  status                  VARCHAR(20)   NOT NULL DEFAULT 'pending'
                                        CHECK (status IN ('pending', 'submitted', 'declined', 'expired', 'cancelled')),
  decline_reason          TEXT,
  requested_by            UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  requested_at            TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  responded_at            TIMESTAMPTZ,
  created_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  bid_revision_requests IS 'PM-initiated revision request for a single vendor. Independent deadline (may outlive bid_packages.deadline). One pending row per invitation; terminal-state rows kept as audit history.';
COMMENT ON COLUMN bid_revision_requests.original_submission_id IS 'Denormalized pointer to the submission being revised. The successor relationship lives on bid_submissions.supersedes_submission_id.';
COMMENT ON COLUMN bid_revision_requests.revision_deadline      IS 'Per-request deadline, independent of bid_packages.deadline.';
COMMENT ON COLUMN bid_revision_requests.decline_reason         IS 'Optional short note from vendor on decline.';


-- Magic link tokens for vendor bid portal access.
-- token_hash is GLOBALLY unique on purpose: the vendor portal looks a token up
-- BEFORE it knows which organization it belongs to.
CREATE TABLE magic_link_tokens (
  id                       UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id          UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bid_invitation_id        UUID          NOT NULL REFERENCES bid_invitations(id) ON DELETE CASCADE,
  vendor_id                UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  token_hash               VARCHAR(255)  NOT NULL UNIQUE,
  expires_at               TIMESTAMPTZ   NOT NULL,
  used_at                  TIMESTAMPTZ,
  is_used                  BOOLEAN       NOT NULL DEFAULT FALSE,
  ip_address               INET,
  revoked_at               TIMESTAMPTZ,
  revoked_by               UUID          REFERENCES users(id) ON DELETE SET NULL,
  bid_revision_request_id  UUID          REFERENCES bid_revision_requests(id) ON DELETE RESTRICT,
  created_at               TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  magic_link_tokens            IS 'Secure single-use tokens for vendor bid portal auth. Hashed, never stored raw. Organization is derived from the invitation.';
COMMENT ON COLUMN magic_link_tokens.token_hash IS 'SHA-256 hash of the actual token. GLOBALLY unique: looked up before the organization is known. Raw token is emailed, never stored.';
COMMENT ON COLUMN magic_link_tokens.revoked_at IS 'When this token was hard-revoked (e.g., via Resend Bid Link). NULL = live. Validator rejects revoked tokens with 410.';
COMMENT ON COLUMN magic_link_tokens.revoked_by IS 'User who revoked this token. NULL when not revoked or when the user is later deleted.';
COMMENT ON COLUMN magic_link_tokens.bid_revision_request_id IS 'Discriminator. NULL = initial bid invitation token. Non-NULL = revision token.';


-- ========================================
-- GROUP 5: AWARD & CONTRACT
-- ========================================

-- Awards: decision record (one active award per task, partial unique index)
CREATE TABLE awards (
  id                      UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id         UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  task_id                 UUID          NOT NULL REFERENCES tasks(id) ON DELETE RESTRICT,
  bid_submission_id       UUID          NOT NULL REFERENCES bid_submissions(id) ON DELETE RESTRICT,
  vendor_id               UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  awarded_by              UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  awarded_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  award_amount            DECIMAL(15,2) NOT NULL CHECK (award_amount >= 0),
  instructions            TEXT,
  has_override            BOOLEAN       NOT NULL DEFAULT FALSE,
  override_justification  TEXT,
  validation_results      JSONB,
  contract_valid_days     INTEGER       NOT NULL DEFAULT 365 CHECK (contract_valid_days >= 0),
  work_duration_days      INTEGER       CHECK (work_duration_days > 0),
  signer_id               UUID,
  status                  VARCHAR(30)   NOT NULL DEFAULT 'pending_acceptance'
                                        CHECK (status IN ('pending_acceptance', 'accepted',
                                                          'declined_by_vendor', 'cancelled')),
  created_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  awards                       IS 'Award decision. Partial unique on task_id: one active award per task, history preserved. RULE: must not be created for tasks with bid_type = internal (application layer).';
COMMENT ON COLUMN awards.vendor_id             IS 'Denormalized for query perf. Enforced = bid_submissions.vendor_id by trigger.';
COMMENT ON COLUMN awards.has_override          IS 'TRUE if PM overrode validation warnings. override_justification required when TRUE.';
COMMENT ON COLUMN awards.validation_results    IS 'JSONB snapshot of all pre-award validation checks at time of award.';
COMMENT ON COLUMN awards.contract_valid_days   IS 'PM-set contract term length in days. Default 365. Realized onto contracts.valid_until at execution.';
COMMENT ON COLUMN awards.work_duration_days    IS 'PM-set duration of the awarded work in days. Realized onto contracts.end_date at envelope-send as proposed_start + duration.';
COMMENT ON COLUMN awards.signer_id             IS 'Organization signer chosen by the PM at award time. Becomes the first routing order in the e-signature envelope. NULL on awards created before this feature; envelope-send falls back to the organization''s configured default signer.';


-- Contracts: one per accepted award
CREATE TABLE contracts (
  id                UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  award_id          UUID          NOT NULL UNIQUE REFERENCES awards(id) ON DELETE RESTRICT,
  vendor_id         UUID          NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,
  task_id           UUID          NOT NULL REFERENCES tasks(id) ON DELETE RESTRICT,
  contract_number   VARCHAR(50)   NOT NULL,
  start_date        DATE,
  end_date          DATE,
  valid_until       DATE,
  sow_signed_date   DATE,
  contract_amount   DECIMAL(15,2) NOT NULL CHECK (contract_amount >= 0),
  payment_terms     TEXT,
  status            VARCHAR(20)   NOT NULL DEFAULT 'draft'
                                  CHECK (status IN ('draft', 'sent_for_signature', 'executed',
                                                    'active', 'completed', 'terminated')),
  signed_at         TIMESTAMPTZ,
  signer_name       VARCHAR(255),
  signer_email      VARCHAR(255),
  created_at        TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at        TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  -- Contract numbers are unique PER ORGANIZATION, not globally.
  CONSTRAINT uq_contracts_org_contract_number UNIQUE (organization_id, contract_number)
);

COMMENT ON TABLE  contracts                 IS 'Contract record. One per accepted award. RULE: must not be created for tasks with bid_type = internal (application layer).';
COMMENT ON COLUMN contracts.contract_number IS 'Unique within an organization. If omitted on insert, assigned atomically from organization_counters (format CON-0001; adjust fn_assign_contract_number to match your numbering).';
COMMENT ON COLUMN contracts.vendor_id       IS 'Denormalized for query perf. Enforced = awards.vendor_id by trigger.';
COMMENT ON COLUMN contracts.task_id         IS 'Denormalized for query perf. Enforced = awards.task_id by trigger.';
COMMENT ON COLUMN contracts.valid_until     IS 'Realized contract expiry = signed_at + awards.contract_valid_days. NULL until the e-signature completed webhook fires.';
COMMENT ON COLUMN contracts.sow_signed_date IS 'Realized date the awarded vendor attested to the SoW = awarded bid_submissions.sow_attested_at::date. Feeds the contract PDF.';
COMMENT ON COLUMN contracts.signer_name     IS 'Snapshot of the signer name at envelope-send. Frozen: editing the contract_signers row later must not rewrite an executed contract.';
COMMENT ON COLUMN contracts.signer_email    IS 'Snapshot of the signer email at envelope-send. See signer_name.';


-- E-signature envelope tracking. envelope_id is GLOBALLY unique (provider-issued).
CREATE TABLE docusign_envelopes (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id      UUID          NOT NULL REFERENCES contracts(id) ON DELETE RESTRICT,
  envelope_id      VARCHAR(255)  NOT NULL UNIQUE,
  status           VARCHAR(20)   NOT NULL DEFAULT 'sent'
                                 CHECK (status IN ('sent', 'delivered', 'signed',
                                                   'completed', 'declined', 'voided')),
  sent_at          TIMESTAMPTZ,
  completed_at     TIMESTAMPTZ,
  document_url     TEXT,
  webhook_payload  JSONB,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  docusign_envelopes                 IS 'E-signature envelope tracking. Decoupled from contracts.';
COMMENT ON COLUMN docusign_envelopes.webhook_payload IS 'Full provider webhook payload for debugging and audit.';


-- ========================================
-- GROUP 6: MILESTONE TRACKING
-- ========================================

-- Milestones: 2-5 per awarded task
CREATE TABLE milestones (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  task_id            UUID          NOT NULL REFERENCES tasks(id) ON DELETE RESTRICT,
  contract_id        UUID          NOT NULL REFERENCES contracts(id) ON DELETE RESTRICT,
  name               VARCHAR(255)  NOT NULL,
  start_date         DATE          NOT NULL,
  end_date           DATE          NOT NULL,
  baseline_end_date  DATE          NOT NULL,
  actual_start_date  DATE,
  actual_end_date    DATE,
  status             VARCHAR(20)   NOT NULL DEFAULT 'scheduled'
                                   CHECK (status IN ('scheduled','in_progress','delayed','unresponsive','completed','cancelled')),
  cycle_number       INTEGER       NOT NULL DEFAULT 1,
  sort_order         INTEGER       NOT NULL DEFAULT 0,
  notes              TEXT,
  created_by         UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  milestones                   IS 'Work milestones for awarded tasks. Tracked via automated email check-ins. RULE: must not be created for tasks with bid_type = internal (application layer).';
COMMENT ON COLUMN milestones.task_id           IS 'Denormalized for query perf. Enforced = contracts.task_id by trigger.';
COMMENT ON COLUMN milestones.actual_start_date IS 'Set when vendor confirms start. Compared with planned start_date.';
COMMENT ON COLUMN milestones.baseline_end_date IS 'The originally committed finish. Frozen once the plan is live; a reschedule moves end_date but never this. On-time = actual_end_date <= baseline_end_date.';
COMMENT ON COLUMN milestones.cycle_number      IS 'Generation counter. +1 on every reschedule. A check-in token is valid only while milestone_alerts.cycle_number = milestones.cycle_number.';
COMMENT ON COLUMN milestones.start_date        IS 'The committed start. Editable only while status = scheduled and no check-in has been sent (trg_milestones_guard_dates); immutable thereafter.';


-- Milestone alerts: milestone-specific email tracking
-- NOTE: email_log FK added via ALTER TABLE below (table ordering dependency)
CREATE TABLE milestone_alerts (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  milestone_id     UUID          NOT NULL REFERENCES milestones(id) ON DELETE RESTRICT,
  email_log_id     UUID,
  alert_type       VARCHAR(30)   NOT NULL
                                 CHECK (alert_type IN ('starting_soon', 'start_check', 'progress_check',
                                                       'completion_check', 'delay_alert',
                                                       'no_response_alert', 'completion_notification')),
  recipient_type   VARCHAR(20)   NOT NULL CHECK (recipient_type IN ('vendor', 'pm')),
  cycle_number     INTEGER,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  milestone_alerts              IS 'Milestone-specific email tracking. References email_log for delivery details (no duplication).';
COMMENT ON COLUMN milestone_alerts.email_log_id IS 'FK to email_log. Delivery status lives there, milestone context lives here.';
COMMENT ON COLUMN milestone_alerts.cycle_number IS 'Milestone cycle this check-in was sent under. The token is stale when this != milestones.cycle_number.';


-- Milestone responses: vendor yes/no from email links (immutable audit)
CREATE TABLE milestone_responses (
  id                  UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id     UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  milestone_id        UUID          NOT NULL REFERENCES milestones(id) ON DELETE RESTRICT,
  response_type       VARCHAR(30)   NOT NULL
                                    CHECK (response_type IN ('start_confirmation', 'progress_check',
                                                             'completion_confirmation')),
  response_value      VARCHAR(10)   NOT NULL CHECK (response_value IN ('yes', 'no')),
  milestone_alert_id  UUID          NOT NULL REFERENCES milestone_alerts(id) ON DELETE RESTRICT,
  vendor_contact_id   UUID          NOT NULL REFERENCES vendor_contacts(id) ON DELETE RESTRICT,
  responded_at        TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_milestone_responses_alert UNIQUE (milestone_alert_id)
);

COMMENT ON TABLE  milestone_responses                    IS 'Logs every vendor email-link response. Immutable audit record.';
COMMENT ON COLUMN milestone_responses.milestone_alert_id IS 'Which check-in this answers. UNIQUE: one recorded response per alert (first-response-wins, enforced at the DB).';


-- Milestone events: append-only transition ledger (feeds the PM activity timeline)
CREATE TABLE milestone_events (
  id                       UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id          UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  milestone_id             UUID         NOT NULL REFERENCES milestones(id) ON DELETE CASCADE,

  from_status              VARCHAR(20),
  to_status                VARCHAR(20)  NOT NULL,

  trigger_type             VARCHAR(30)  NOT NULL
                           CHECK (trigger_type IN ('creation','vendor_response','pm_action','system_no_response')),

  actor_user_id            UUID REFERENCES users(id)               ON DELETE SET NULL,
  actor_vendor_contact_id  UUID REFERENCES vendor_contacts(id)     ON DELETE SET NULL,
  milestone_response_id    UUID REFERENCES milestone_responses(id) ON DELETE SET NULL,
  milestone_alert_id       UUID REFERENCES milestone_alerts(id)    ON DELETE SET NULL,

  cycle_number             INTEGER,
  working_end_date         DATE,
  note                     TEXT,
  created_at               TIMESTAMPTZ  NOT NULL DEFAULT NOW(),

  CONSTRAINT chk_milestone_events_actor CHECK (
       (trigger_type IN ('creation','pm_action')
          AND actor_user_id IS NOT NULL AND actor_vendor_contact_id IS NULL)
    OR (trigger_type = 'vendor_response'
          AND actor_vendor_contact_id IS NOT NULL AND actor_user_id IS NULL)
    OR (trigger_type = 'system_no_response'
          AND actor_user_id IS NULL AND actor_vendor_contact_id IS NULL)
  )
);

COMMENT ON TABLE  milestone_events                    IS 'Append-only audit ledger. One immutable row per milestone transition, written inside transition_milestone(). UPDATE/DELETE blocked by trg_milestone_events_immutable.';
COMMENT ON COLUMN milestone_events.trigger_type       IS 'Also determines the actor kind: creation/pm_action = user, vendor_response = vendor contact, system_no_response = scheduler.';
COMMENT ON COLUMN milestone_events.milestone_alert_id IS 'WHICH check-in this event relates to. Required even when milestone_response_id is NULL.';
COMMENT ON COLUMN milestone_events.working_end_date   IS 'The plan at event time. The only date snapshotted: reschedule is end-only, and actual dates are write-once.';


-- Vendor magic-link tokens for milestone check-ins.
-- token_hash is GLOBALLY unique: the check-in page looks it up before it knows the organization.
CREATE TABLE milestone_checkin_tokens (
  id                  UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id     UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  milestone_alert_id  UUID          NOT NULL REFERENCES milestone_alerts(id) ON DELETE CASCADE,
  milestone_id        UUID          NOT NULL REFERENCES milestones(id) ON DELETE CASCADE,
  vendor_contact_id   UUID          NOT NULL REFERENCES vendor_contacts(id) ON DELETE RESTRICT,
  cycle_number        INTEGER       NOT NULL,
  token_hash          VARCHAR(255)  NOT NULL UNIQUE,
  expires_at          TIMESTAMPTZ   NOT NULL,
  used_at             TIMESTAMPTZ,
  is_used             BOOLEAN       NOT NULL DEFAULT FALSE,
  ip_address          INET,
  revoked_at          TIMESTAMPTZ,
  created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_milestone_checkin_tokens_alert UNIQUE (milestone_alert_id)
);

COMMENT ON TABLE  milestone_checkin_tokens              IS 'Vendor magic-link tokens for milestone check-ins. One token per milestone_alert. Valid = not used AND not revoked AND before expires_at AND cycle_number = milestones.cycle_number.';
COMMENT ON COLUMN milestone_checkin_tokens.cycle_number IS 'The milestone cycle at mint time. A token is stale the moment milestones.cycle_number moves past it.';
COMMENT ON COLUMN milestone_checkin_tokens.token_hash   IS 'GLOBALLY unique: looked up before the organization is known.';


-- Vendor performance reviews: one PM rating (1-5) per completed contract.
-- Human-set, never inferred. Input to the performance scoring dimension.
CREATE TABLE vendor_performance_reviews (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id      UUID         NOT NULL UNIQUE REFERENCES contracts(id) ON DELETE RESTRICT,
  vendor_id        UUID         NOT NULL REFERENCES vendors(id) ON DELETE RESTRICT,  -- = contracts.vendor_id (trigger-enforced)
  rating           SMALLINT     NOT NULL CHECK (rating BETWEEN 1 AND 5),
  notes            TEXT,
  reviewed_by      UUID         REFERENCES users(id) ON DELETE SET NULL,
  reviewed_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE vendor_performance_reviews IS 'One PM rating (1-5) per completed contract. Human-set, never inferred. Aggregated by v_vendor_performance. Private to one organization.';


-- ========================================
-- GROUP 7: COMMUNICATION & AUDIT
-- ========================================

-- Email log (ROOT): master audit log for ALL system emails.
-- Polymorphic reference_type/reference_id has no real parent, so the backend
-- supplies organization_id.
CREATE TABLE email_log (
  id                   UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  recipient_email      VARCHAR(255)  NOT NULL,
  recipient_type       VARCHAR(20)   NOT NULL CHECK (recipient_type IN ('vendor_contact', 'user')),
  email_type           VARCHAR(30)   NOT NULL
                                     CHECK (email_type IN ('bid_invitation', 'bid_reminder',
                                                           'award_notification', 'decline_notification',
                                                           'milestone_alert', 'general')),
  subject              VARCHAR(500),
  reference_type       VARCHAR(50),
  reference_id         UUID,
  provider_message_id  VARCHAR(255),
  status               VARCHAR(20)   NOT NULL DEFAULT 'queued'
                                     CHECK (status IN ('queued', 'sent', 'delivered', 'bounced', 'failed', 'complained')),
  sent_at              TIMESTAMPTZ,
  opened_at            TIMESTAMPTZ,
  clicked_at           TIMESTAMPTZ,
  error_message        TEXT,
  retry_count          INTEGER       NOT NULL DEFAULT 0,
  created_at           TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  email_log                     IS 'Master audit log for all system emails. Tracks delivery, opens, clicks. ROOT table: organization_id supplied by the backend.';
COMMENT ON COLUMN email_log.reference_type      IS 'Polymorphic: table name (e.g., bid_invitations, milestones).';
COMMENT ON COLUMN email_log.reference_id        IS 'Polymorphic: row ID in the referenced table.';
COMMENT ON COLUMN email_log.provider_message_id IS 'Provider-side message id returned at send time. Join key the delivery webhook uses to correlate async delivery/bounce/complaint events back to this row. NULL until a send succeeds.';


-- Vendor flags: PM manually flags problematic vendors
CREATE TABLE vendor_flags (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  vendor_id        UUID         NOT NULL REFERENCES vendors(id)    ON DELETE RESTRICT,
  flagged_by       UUID         NOT NULL REFERENCES users(id)      ON DELETE RESTRICT,
  reason           VARCHAR(20)  NOT NULL
                                CHECK (reason IN ('missed_deadline', 'poor_quality', 'unresponsive', 'other')),
  notes            TEXT,
  milestone_id     UUID         REFERENCES milestones(id) ON DELETE SET NULL,
  is_resolved      BOOLEAN      NOT NULL DEFAULT FALSE,
  resolved_at      TIMESTAMPTZ,
  resolved_by      UUID         REFERENCES users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  vendor_flags              IS 'PM flags for problematic vendors. Shown as warnings during bid vendor selection.';
COMMENT ON COLUMN vendor_flags.milestone_id IS 'Optional link to the milestone that triggered the flag.';


-- In-app notifications (ROOT). A user may belong to several organizations, so the
-- organization cannot be inferred from the user: the backend supplies it.
CREATE TABLE notifications (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  user_id            UUID          NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  title              VARCHAR(255)  NOT NULL,
  message            TEXT,
  notification_type  VARCHAR(30)   NOT NULL,
  reference_type     VARCHAR(50),
  reference_id       UUID,
  is_read            BOOLEAN       NOT NULL DEFAULT FALSE,
  created_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  notifications                IS 'In-app notifications for dashboard badges and panels. Scoped to one (organization, user) pair.';
COMMENT ON COLUMN notifications.reference_type IS 'Polymorphic: links notification to the relevant entity.';


-- ========================================
-- GROUP 8: SYSTEM CONFIGURATION
-- ========================================

-- Holidays (ROOT): per-organization non-working days for business-day arithmetic.
-- Weekends are NOT stored here (hardcoded in fn_is_business_day).
CREATE TABLE holidays (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE CASCADE,
  holiday_date     DATE          NOT NULL,
  name             VARCHAR(100)  NOT NULL,
  source           VARCHAR(20)   NOT NULL DEFAULT 'manual'
                                 CHECK (source IN ('seeded', 'manual')),
  created_by       UUID          REFERENCES users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_holidays_org_date UNIQUE (organization_id, holiday_date),
  CONSTRAINT chk_holidays_name_not_blank CHECK (btrim(name) <> '')
);

COMMENT ON TABLE  holidays            IS 'Per-organization non-working days. Weekends are NOT stored here (hardcoded in fn_is_business_day). Drives the vendor responsiveness clock and check-in reminder offsets.';
COMMENT ON COLUMN holidays.source     IS '"seeded" = inserted by the annual reseed job. "manual" = added by an admin. The reseed job only ever touches seeded rows.';
COMMENT ON COLUMN holidays.created_by IS 'NULL for seeded rows. SET NULL on user delete: the holiday outlives the admin who added it.';


-- Contract signers (ROOT): roster of people authorized to sign on behalf of the organization.
CREATE TABLE contract_signers (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  full_name        VARCHAR(255)  NOT NULL,
  email            VARCHAR(255)  NOT NULL,
  title            VARCHAR(100),
  user_id          UUID          REFERENCES users(id) ON DELETE SET NULL,
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_contract_signers_org_email UNIQUE (organization_id, email),
  CONSTRAINT chk_contract_signers_full_name_not_blank CHECK (btrim(full_name) <> ''),
  CONSTRAINT chk_contract_signers_email_not_blank     CHECK (btrim(email) <> '')
);

COMMENT ON TABLE  contract_signers           IS 'Admin-managed roster of people authorized to sign contracts on behalf of an organization. The PM selects one per award; that signer becomes the first routing order of the e-signature envelope.';
COMMENT ON COLUMN contract_signers.email     IS 'Address the e-signature provider routes the first signing request to. Need not correspond to any users row.';
COMMENT ON COLUMN contract_signers.title     IS 'Free text, shown in the award dropdown to disambiguate signers.';
COMMENT ON COLUMN contract_signers.user_id   IS 'Optional link to an internal user account. Nullable and unused today.';
COMMENT ON COLUMN contract_signers.is_active IS 'Soft revoke. Inactive signers stay selectable-in-history but are hidden from the award dropdown. No hard delete: awards.signer_id is RESTRICT.';


-- ============================================================================
-- SECTION 3: DEFERRED FOREIGN KEYS
-- ============================================================================

ALTER TABLE milestone_alerts
  ADD CONSTRAINT fk_milestone_alerts_email_log
  FOREIGN KEY (email_log_id) REFERENCES email_log(id) ON DELETE SET NULL;

ALTER TABLE awards
  ADD CONSTRAINT fk_awards_signer
  FOREIGN KEY (signer_id) REFERENCES contract_signers(id) ON DELETE RESTRICT;


-- ============================================================================
-- SECTION 4: PARTIAL UNIQUE INDEXES
-- (one active record per task while preserving full history)
-- ============================================================================

CREATE UNIQUE INDEX idx_awards_one_active_per_task
  ON awards (task_id)
  WHERE status NOT IN ('declined_by_vendor', 'cancelled');

CREATE UNIQUE INDEX idx_contracts_one_active_per_task
  ON contracts (task_id)
  WHERE status NOT IN ('terminated');

CREATE UNIQUE INDEX idx_bid_submissions_current_per_invitation
  ON bid_submissions (bid_invitation_id)
  WHERE is_superseded = FALSE AND is_draft = FALSE;

CREATE UNIQUE INDEX idx_bid_revision_requests_one_pending_per_invitation
  ON bid_revision_requests (bid_invitation_id)
  WHERE status = 'pending';


-- ============================================================================
-- SECTION 5: PERFORMANCE INDEXES
-- ============================================================================
-- PostgreSQL auto-indexes PK and UNIQUE columns.
-- Below: FK columns, common filter/sort columns, composites, and
-- organization_id indexes (organization_id leads the hot-path composites).

-- ---- Group 0: Tenancy ----
CREATE INDEX idx_memberships_user_id          ON memberships (user_id) WHERE is_active = TRUE;
CREATE INDEX idx_organizations_status         ON organizations (status) WHERE deleted_at IS NULL;

-- ---- Group 2: Trade & Vendor ----
CREATE INDEX idx_vendor_contacts_vendor_id    ON vendor_contacts (vendor_id);
CREATE INDEX idx_vendor_trades_trade_id       ON vendor_trades (trade_id);
CREATE INDEX idx_vendor_documents_vendor_id   ON vendor_documents (vendor_id);
CREATE INDEX idx_vendor_documents_type_status ON vendor_documents (vendor_id, document_type, status);
CREATE INDEX idx_vendors_org_status           ON vendors (organization_id, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_vendors_org_onboarding       ON vendors (organization_id, onboarding_status) WHERE deleted_at IS NULL;

-- ---- Group 3: Project & Task ----
CREATE INDEX idx_projects_org_status          ON projects (organization_id, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_projects_created_by          ON projects (created_by);
CREATE INDEX idx_projects_archived            ON projects (organization_id, archived_at) WHERE deleted_at IS NULL;
CREATE INDEX idx_project_documents_project_id ON project_documents (project_id);
CREATE INDEX idx_tasks_project_id             ON tasks (project_id);
CREATE INDEX idx_tasks_trade_id               ON tasks (trade_id);
CREATE INDEX idx_tasks_org_project_status     ON tasks (organization_id, project_id, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_tasks_org_phase              ON tasks (organization_id, phase) WHERE deleted_at IS NULL;

-- ---- Group 4: Bid Lifecycle ----
CREATE INDEX idx_bid_templates_trade_id         ON bid_templates (trade_id);
CREATE INDEX idx_bid_template_items_template_id ON bid_template_items (bid_template_id);
CREATE INDEX idx_bid_packages_task_id           ON bid_packages (task_id);
CREATE INDEX idx_bid_packages_org_task_status   ON bid_packages (organization_id, task_id, status);
CREATE INDEX idx_bid_packages_bid_template_id   ON bid_packages (bid_template_id);
CREATE INDEX idx_bid_packages_sow_document      ON bid_packages (scope_of_work_document_id) WHERE scope_of_work_document_id IS NOT NULL;
CREATE INDEX idx_bid_invitations_bid_package_id ON bid_invitations (bid_package_id);
CREATE INDEX idx_bid_invitations_vendor_id      ON bid_invitations (vendor_id);
CREATE INDEX idx_bid_invitations_org_status     ON bid_invitations (organization_id, bid_package_id, status);
CREATE INDEX idx_magic_link_tokens_invitation_id ON magic_link_tokens (bid_invitation_id);
CREATE INDEX idx_magic_link_tokens_active       ON magic_link_tokens (expires_at, is_used)
                                                WHERE is_used = FALSE AND revoked_at IS NULL;
CREATE INDEX idx_magic_link_tokens_revision_request ON magic_link_tokens (bid_revision_request_id) WHERE bid_revision_request_id IS NOT NULL;
CREATE INDEX idx_bid_submissions_invitation_id  ON bid_submissions (bid_invitation_id);
CREATE INDEX idx_bid_submissions_vendor_id      ON bid_submissions (vendor_id);
CREATE INDEX idx_bid_submissions_status         ON bid_submissions (organization_id, status);
CREATE INDEX idx_bid_line_items_submission_id   ON bid_line_items (bid_submission_id);
CREATE INDEX idx_bid_attachments_submission_id  ON bid_attachments (bid_submission_id);
CREATE INDEX idx_bid_revision_requests_invitation ON bid_revision_requests (bid_invitation_id);
CREATE INDEX idx_bid_revision_requests_status   ON bid_revision_requests (organization_id, status);
CREATE INDEX idx_bid_revision_requests_original_submission ON bid_revision_requests (original_submission_id);

-- ---- Group 5: Award & Contract ----
CREATE INDEX idx_awards_task_id                 ON awards (task_id);
CREATE INDEX idx_awards_vendor_id               ON awards (vendor_id);
CREATE INDEX idx_awards_org_status              ON awards (organization_id, status);
CREATE INDEX idx_awards_signer_id               ON awards (signer_id);
CREATE INDEX idx_contracts_vendor_id            ON contracts (vendor_id);
CREATE INDEX idx_contracts_task_id              ON contracts (task_id);
CREATE INDEX idx_contracts_org_status           ON contracts (organization_id, status);
CREATE INDEX idx_docusign_envelopes_contract_id ON docusign_envelopes (contract_id);

-- ---- Group 6: Milestone Tracking ----
CREATE INDEX idx_milestones_task_id             ON milestones (task_id);
CREATE INDEX idx_milestones_contract_id         ON milestones (contract_id);
CREATE INDEX idx_milestones_org_status_dates    ON milestones (organization_id, status, end_date);
CREATE INDEX idx_milestones_dates               ON milestones (start_date, end_date, status);
CREATE INDEX idx_milestone_responses_milestone_id ON milestone_responses (milestone_id);
CREATE INDEX idx_milestone_alerts_milestone_id  ON milestone_alerts (milestone_id);
CREATE INDEX idx_milestone_alerts_email_log_id  ON milestone_alerts (email_log_id);
CREATE INDEX idx_milestone_events_milestone     ON milestone_events (milestone_id, created_at DESC);
CREATE INDEX idx_milestone_checkin_tokens_milestone ON milestone_checkin_tokens (milestone_id);
CREATE INDEX idx_vpr_vendor_id                  ON vendor_performance_reviews (vendor_id);

-- ---- Group 7: Communication & Audit ----
CREATE INDEX idx_email_log_org_type_status      ON email_log (organization_id, email_type, status);
CREATE INDEX idx_email_log_reference            ON email_log (reference_type, reference_id);
CREATE INDEX idx_email_log_sent_at              ON email_log (sent_at);
-- Newest-first ordering of paginated email-log surfaces. sent_at is NULL until a
-- send succeeds, so created_at is the only column that orders every row.
CREATE INDEX idx_email_log_created_at           ON email_log (created_at DESC);
CREATE INDEX idx_email_log_provider_message_id  ON email_log (provider_message_id);
CREATE INDEX idx_vendor_flags_vendor_id         ON vendor_flags (vendor_id);
CREATE INDEX idx_vendor_flags_unresolved        ON vendor_flags (vendor_id, is_resolved) WHERE is_resolved = FALSE;
CREATE INDEX idx_notifications_user_unread      ON notifications (organization_id, user_id, is_read) WHERE is_read = FALSE;

-- ---- Group 8: System Configuration ----
CREATE INDEX idx_contract_signers_active        ON contract_signers (organization_id, is_active) WHERE is_active = TRUE;
CREATE INDEX idx_contract_signers_user_id       ON contract_signers (user_id) WHERE user_id IS NOT NULL;

-- ---- organization_id lead index on EVERY organization-owned table ----
-- Tables not already covered by an organization_id-leading composite above get a plain one.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'vendor_contacts','vendor_trades','vendor_documents','vendor_flags','vendor_performance_reviews',
    'project_documents','bid_template_items','bid_templates','bid_package_documents',
    'bid_line_items','bid_attachments','bid_scores','magic_link_tokens','docusign_envelopes',
    'milestone_alerts','milestone_responses','milestone_events','milestone_checkin_tokens',
    'holidays','notifications','organization_invitations'
  ] LOOP
    EXECUTE format('CREATE INDEX %I ON %I (organization_id)', 'idx_' || t || '_org', t);
  END LOOP;
END $$;


-- ============================================================================
-- ============================================================================
--
--  SECTION 6: TENANCY FUNCTIONS, TRIGGERS & BUSINESS LOGIC
--
-- ============================================================================
-- ============================================================================


-- ────────────────────────────────────────────────────────────────────────────
-- 6.0  TENANCY SUPPORT
-- ────────────────────────────────────────────────────────────────────────────

-- 6.0a  Validate organization timezone against the IANA list
CREATE OR REPLACE FUNCTION fn_validate_org_timezone()
RETURNS TRIGGER AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = NEW.timezone) THEN
    RAISE EXCEPTION 'Unknown timezone: %', NEW.timezone USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_organizations_validate_timezone
  BEFORE INSERT OR UPDATE OF timezone ON organizations
  FOR EACH ROW EXECUTE FUNCTION fn_validate_org_timezone();


-- 6.0b  Every new organization gets its counter row
CREATE OR REPLACE FUNCTION fn_create_org_counters()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO organization_counters (organization_id) VALUES (NEW.id)
  ON CONFLICT (organization_id) DO NOTHING;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE TRIGGER trg_organizations_create_counters
  AFTER INSERT ON organizations
  FOR EACH ROW EXECUTE FUNCTION fn_create_org_counters();


-- 6.0c  "Today" in an organization's timezone (replaces any hardcoded timezone)
-- A signed-in client only gets its own organizations' timezone; for any other
-- organization the answer is the plain UTC date (no information leaks).
-- Backend/service calls (no auth.uid()) get the real answer.
CREATE OR REPLACE FUNCTION fn_org_today(p_organization_id UUID)
RETURNS DATE AS $$
  SELECT (NOW() AT TIME ZONE COALESCE(
            (SELECT o.timezone
               FROM public.organizations o
              WHERE o.id = p_organization_id
                AND (auth.uid() IS NULL OR EXISTS (
                      SELECT 1
                        FROM public.memberships m
                        JOIN public.users u ON u.id = m.user_id
                       WHERE m.organization_id = o.id
                         AND m.user_id = auth.uid()
                         AND m.is_active = TRUE
                         AND u.is_active = TRUE
                         AND u.deleted_at IS NULL))),
            'UTC'
         ))::date;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

COMMENT ON FUNCTION fn_org_today(UUID) IS 'Current date in the organization''s timezone. Used by overdue, holiday and business-day logic.';


-- 6.0d  Who is the caller? Membership helpers used by RLS policies.
-- SECURITY DEFINER so policies on memberships/organizations cannot recurse.
CREATE OR REPLACE FUNCTION fn_user_org_ids()
RETURNS SETOF UUID AS $$
  SELECT m.organization_id
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id
    JOIN public.users u         ON u.id = m.user_id
   WHERE m.user_id = auth.uid()
     AND u.is_active = TRUE
     AND u.deleted_at IS NULL
     AND m.is_active = TRUE
     AND o.deleted_at IS NULL
     AND o.status = 'active';
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION fn_user_admin_org_ids()
RETURNS SETOF UUID AS $$
  SELECT m.organization_id
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id
    JOIN public.users u         ON u.id = m.user_id
   WHERE m.user_id = auth.uid()
     AND u.is_active = TRUE
     AND u.deleted_at IS NULL
     AND m.role = 'admin'
     AND m.is_active = TRUE
     AND o.deleted_at IS NULL
     AND o.status = 'active';
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

CREATE OR REPLACE FUNCTION fn_coworker_user_ids()
RETURNS SETOF UUID AS $$
  SELECT DISTINCT m2.user_id
    FROM public.memberships m1
    JOIN public.users u1       ON u1.id = m1.user_id
    JOIN public.memberships m2 ON m2.organization_id = m1.organization_id
   WHERE m1.user_id = auth.uid()
     AND u1.is_active = TRUE
     AND u1.deleted_at IS NULL
     AND m1.is_active = TRUE;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public;

REVOKE ALL ON FUNCTION fn_user_org_ids()       FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION fn_user_admin_org_ids() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION fn_coworker_user_ids()  FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION fn_org_today(UUID)      FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fn_user_org_ids()       TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION fn_user_admin_org_ids() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION fn_coworker_user_ids()  TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION fn_org_today(UUID)      TO authenticated, service_role;


-- 6.0e  Parent-copy trigger: a child row takes its organization from its parent.
--   Args: (parent_table, fk_column).
--   • organization_id NULL      -> copied from the parent.
--   • organization_id supplied  -> must equal the parent's, else rejected.
-- SECURITY DEFINER so the parent lookup is not filtered by the caller's RLS;
-- the row's own RLS WITH CHECK still blocks writes into organizations the
-- caller does not belong to.
CREATE OR REPLACE FUNCTION fn_inherit_organization()
RETURNS TRIGGER AS $$
DECLARE
  v_parent_table  TEXT := TG_ARGV[0];
  v_fk_column     TEXT := TG_ARGV[1];
  v_fk_value      UUID;
  v_parent_org    UUID;
BEGIN
  v_fk_value := (to_jsonb(NEW) ->> v_fk_column)::uuid;
  IF v_fk_value IS NULL THEN
    RETURN NEW;  -- the NOT NULL / FK constraint reports this
  END IF;

  EXECUTE format('SELECT organization_id FROM public.%I WHERE id = $1', v_parent_table)
     INTO v_parent_org USING v_fk_value;

  IF v_parent_org IS NULL THEN
    RAISE EXCEPTION 'Referenced record not found'
      USING ERRCODE = 'PT404';
  END IF;

  IF NEW.organization_id IS NULL THEN
    NEW.organization_id := v_parent_org;
  ELSIF NEW.organization_id <> v_parent_org THEN
    RAISE EXCEPTION 'Record does not belong to the same organization as its parent'
      USING ERRCODE = 'PT422';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;


-- 6.0f  Same-organization link check for cross-links that are not the parent.
--   Args: (referenced_table, fk_column). NULL links are ignored.
CREATE OR REPLACE FUNCTION fn_enforce_same_org()
RETURNS TRIGGER AS $$
DECLARE
  v_ref_table  TEXT := TG_ARGV[0];
  v_fk_column  TEXT := TG_ARGV[1];
  v_fk_value   UUID;
  v_ref_org    UUID;
BEGIN
  v_fk_value := (to_jsonb(NEW) ->> v_fk_column)::uuid;
  IF v_fk_value IS NULL THEN
    RETURN NEW;
  END IF;

  EXECUTE format('SELECT organization_id FROM public.%I WHERE id = $1', v_ref_table)
     INTO v_ref_org USING v_fk_value;

  IF v_ref_org IS DISTINCT FROM NEW.organization_id THEN
    RAISE EXCEPTION 'Referenced record is not in this organization'
      USING ERRCODE = 'PT422';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;


-- 6.0g  Install the parent-copy triggers on the 25 CHILD tables.
-- Trigger names sort first (00) so organization_id is resolved before any
-- other BEFORE trigger on the same row looks at it.
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('vendor_contacts',            'vendors',         'vendor_id'),
    ('vendor_trades',              'vendors',         'vendor_id'),
    ('vendor_documents',           'vendors',         'vendor_id'),
    ('vendor_flags',               'vendors',         'vendor_id'),
    ('vendor_performance_reviews', 'contracts',       'contract_id'),
    ('project_documents',          'projects',        'project_id'),
    ('tasks',                      'projects',        'project_id'),
    ('bid_packages',               'tasks',           'task_id'),
    ('bid_template_items',         'bid_templates',   'bid_template_id'),
    ('bid_package_documents',      'bid_packages',    'bid_package_id'),
    ('bid_invitations',            'bid_packages',    'bid_package_id'),
    ('bid_submissions',            'bid_invitations', 'bid_invitation_id'),
    ('bid_line_items',             'bid_submissions', 'bid_submission_id'),
    ('bid_attachments',            'bid_submissions', 'bid_submission_id'),
    ('bid_scores',                 'bid_submissions', 'bid_submission_id'),
    ('bid_revision_requests',      'bid_invitations', 'bid_invitation_id'),
    ('magic_link_tokens',          'bid_invitations', 'bid_invitation_id'),
    ('awards',                     'tasks',           'task_id'),
    ('contracts',                  'awards',          'award_id'),
    ('docusign_envelopes',         'contracts',       'contract_id'),
    ('milestones',                 'contracts',       'contract_id'),
    ('milestone_alerts',           'milestones',      'milestone_id'),
    ('milestone_responses',        'milestones',      'milestone_id'),
    ('milestone_events',           'milestones',      'milestone_id'),
    ('milestone_checkin_tokens',   'milestones',      'milestone_id')
  ) AS t(child, parent, fk)
  LOOP
    EXECUTE format(
      'CREATE TRIGGER trg_00_org_inherit
         BEFORE INSERT OR UPDATE OF organization_id, %I ON %I
         FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization(%L, %L)',
      r.fk, r.child, r.parent, r.fk);
  END LOOP;
END $$;


-- 6.0h  Install the same-organization link checks.
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('bid_packages',               'bid_templates',         'bid_template_id'),
    ('bid_packages',               'project_documents',     'scope_of_work_document_id'),
    ('bid_package_documents',      'project_documents',     'project_document_id'),
    ('bid_invitations',            'vendors',               'vendor_id'),
    ('bid_invitations',            'vendor_contacts',       'vendor_contact_id'),
    ('bid_submissions',            'vendors',               'vendor_id'),
    ('bid_submissions',            'bid_submissions',       'supersedes_submission_id'),
    ('bid_revision_requests',      'bid_submissions',       'original_submission_id'),
    ('magic_link_tokens',          'vendors',               'vendor_id'),
    ('magic_link_tokens',          'bid_revision_requests', 'bid_revision_request_id'),
    ('awards',                     'bid_submissions',       'bid_submission_id'),
    ('awards',                     'vendors',               'vendor_id'),
    ('awards',                     'contract_signers',      'signer_id'),
    ('contracts',                  'vendors',               'vendor_id'),
    ('contracts',                  'tasks',                 'task_id'),
    ('milestones',                 'tasks',                 'task_id'),
    ('milestone_alerts',           'email_log',             'email_log_id'),
    ('milestone_responses',        'milestone_alerts',      'milestone_alert_id'),
    ('milestone_responses',        'vendor_contacts',       'vendor_contact_id'),
    ('milestone_checkin_tokens',   'milestone_alerts',      'milestone_alert_id'),
    ('milestone_checkin_tokens',   'vendor_contacts',       'vendor_contact_id'),
    ('milestone_events',           'milestone_responses',   'milestone_response_id'),
    ('milestone_events',           'milestone_alerts',      'milestone_alert_id'),
    ('milestone_events',           'vendor_contacts',       'actor_vendor_contact_id'),
    ('vendor_flags',               'milestones',            'milestone_id'),
    ('vendor_performance_reviews', 'vendors',               'vendor_id')
  ) AS t(child, ref, fk)
  LOOP
    EXECUTE format(
      'CREATE TRIGGER %I
         BEFORE INSERT OR UPDATE OF organization_id, %I ON %I
         FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org(%L, %L)',
      'trg_01_org_same_' || r.fk, r.fk, r.child, r.ref, r.fk);
  END LOOP;
END $$;


-- 6.0i  Per-organization contract numbering.
-- If contract_number is omitted on insert, assign the next number for the
-- contract's organization, atomically (the upsert row-locks the counter, so
-- concurrent inserts can never receive the same number). The number is
-- consumed in the same transaction as the insert: a rollback gives it back.
-- Format is CON-0001; change the lpad/prefix here to match your numbering.
CREATE OR REPLACE FUNCTION fn_assign_contract_number()
RETURNS TRIGGER AS $$
DECLARE
  v_n BIGINT;
BEGIN
  IF NEW.contract_number IS NOT NULL AND btrim(NEW.contract_number) <> '' THEN
    RETURN NEW;
  END IF;

  INSERT INTO organization_counters (organization_id, next_contract_number)
  VALUES (NEW.organization_id, 2)
  ON CONFLICT (organization_id) DO UPDATE
     SET next_contract_number = organization_counters.next_contract_number + 1,
         updated_at           = NOW()
  RETURNING next_contract_number - 1 INTO v_n;

  NEW.contract_number := 'CON-' || lpad(v_n::text, 4, '0');
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

-- Runs after trg_00_org_inherit (alphabetical), so organization_id is already set.
CREATE TRIGGER trg_02_contracts_assign_number
  BEFORE INSERT ON contracts
  FOR EACH ROW EXECUTE FUNCTION fn_assign_contract_number();



-- 6.0j  Defence in depth for service_role RPCs (F4)
-- ----------------------------------------------------------------------------
-- service_role bypasses RLS, so the RPCs below do not rely on the backend alone:
-- every RPC takes p_organization_id and calls this assertion for each id it was
-- handed. A record that does not exist OR belongs to another organization gives
-- the same generic 404, so nothing is disclosed. NULL ids are ignored (optional
-- arguments); a NULL organization is rejected.
CREATE OR REPLACE FUNCTION fn_assert_in_org(
  p_table            TEXT,
  p_id               UUID,
  p_organization_id  UUID
)
RETURNS VOID AS $$
DECLARE
  v_ok BOOLEAN;
BEGIN
  IF p_organization_id IS NULL THEN
    RAISE EXCEPTION 'An organization is required' USING ERRCODE = 'PT422';
  END IF;
  IF p_id IS NULL THEN
    RETURN;
  END IF;

  EXECUTE format(
    'SELECT EXISTS (SELECT 1 FROM public.%I WHERE id = $1 AND organization_id = $2)', p_table)
    INTO v_ok USING p_id, p_organization_id;

  IF NOT v_ok THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_assert_in_org(TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_assert_in_org(TEXT, UUID, UUID) TO service_role;


-- 6.0k  organization_id is IMMUTABLE once written (F3)
-- ----------------------------------------------------------------------------
-- Without this, anyone able to UPDATE a ROOT row could re-home it (and, through
-- the foreign keys, everything beneath it) into another organization.
-- Moving data between organizations, if ever needed, is a deliberate migration:
-- disable this trigger inside that migration only.
CREATE OR REPLACE FUNCTION fn_freeze_organization_id()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id THEN
    RAISE EXCEPTION 'A record cannot be moved to another organization'
      USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    -- ROOT tables
    'projects','vendors','bid_templates','contract_signers','holidays',
    'notifications','email_log','organization_invitations',
    -- membership rows
    'memberships',
    -- CHILD tables
    'vendor_contacts','vendor_trades','vendor_documents','vendor_flags','vendor_performance_reviews',
    'project_documents','tasks','bid_packages','bid_template_items','bid_package_documents',
    'bid_invitations','bid_submissions','bid_line_items','bid_attachments','bid_scores',
    'bid_revision_requests','magic_link_tokens','awards','contracts','docusign_envelopes',
    'milestones','milestone_alerts','milestone_responses','milestone_events','milestone_checkin_tokens'
  ] LOOP
    EXECUTE format(
      'CREATE TRIGGER trg_00_org_freeze
         BEFORE UPDATE OF organization_id ON %I
         FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id()', t);
  END LOOP;
END $$;


-- 6.0l  User references must be members of the row's organization (F5)
-- ----------------------------------------------------------------------------
-- created_by / uploaded_by / awarded_by ... point at the GLOBAL users table, so a
-- foreign key alone cannot stop a row in organization A from naming a user who
-- only belongs to organization B. Checked on INSERT, and on UPDATE only when the
-- column actually changes (so history is never re-validated).
CREATE OR REPLACE FUNCTION fn_enforce_member()
RETURNS TRIGGER AS $$
DECLARE
  v_col   TEXT := TG_ARGV[0];
  v_user  UUID;
BEGIN
  v_user := (to_jsonb(NEW) ->> v_col)::uuid;
  IF v_user IS NULL THEN
    RETURN NEW;
  END IF;
  IF TG_OP = 'UPDATE' AND v_user IS NOT DISTINCT FROM (to_jsonb(OLD) ->> v_col)::uuid THEN
    RETURN NEW;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.memberships m
     WHERE m.organization_id = NEW.organization_id
       AND m.user_id = v_user
       AND m.is_active = TRUE
  ) THEN
    RAISE EXCEPTION 'User is not an active member of this organization'
      USING ERRCODE = 'PT422';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('projects',                   'created_by'),
    ('projects',                   'archived_by'),
    ('project_documents',          'uploaded_by'),
    ('tasks',                      'created_by'),
    ('vendor_documents',           'uploaded_by'),
    ('vendor_flags',               'flagged_by'),
    ('vendor_flags',               'resolved_by'),
    ('vendor_performance_reviews', 'reviewed_by'),
    ('bid_templates',              'created_by'),
    ('bid_packages',               'created_by'),
    ('bid_packages',               'cancelled_by'),
    ('bid_scores',                 'scored_by'),
    ('bid_revision_requests',      'requested_by'),
    ('magic_link_tokens',          'revoked_by'),
    ('awards',                     'awarded_by'),
    ('milestones',                 'created_by'),
    ('milestone_events',           'actor_user_id'),
    ('contract_signers',           'user_id'),
    ('holidays',                   'created_by'),
    ('notifications',              'user_id'),
    ('organization_invitations',   'invited_by')
  ) AS t(tbl, col)
  LOOP
    EXECUTE format(
      'CREATE TRIGGER %I
         BEFORE INSERT OR UPDATE OF %I ON %I
         FOR EACH ROW EXECUTE FUNCTION fn_enforce_member(%L)',
      'trg_03_org_member_' || r.col, r.col, r.tbl, r.col);
  END LOOP;
END $$;


-- 6.0m  Polymorphic references must stay inside the organization (F6)
-- ----------------------------------------------------------------------------
-- email_log and notifications point at "any table" through reference_type +
-- reference_id, which no foreign key can protect. For the known table names the
-- referenced row must exist in the SAME organization; unknown types are not checked.
CREATE OR REPLACE FUNCTION fn_check_polymorphic_reference()
RETURNS TRIGGER AS $$
DECLARE
  v_org UUID;
BEGIN
  IF NEW.reference_type IS NULL OR NEW.reference_id IS NULL THEN
    RETURN NEW;
  END IF;
  IF NEW.reference_type NOT IN (
       'projects','tasks','vendors','bid_packages','bid_invitations',
       'bid_revision_requests','bid_submissions','awards','contracts',
       'milestones','milestone_alerts'
     ) THEN
    RETURN NEW;
  END IF;

  EXECUTE format('SELECT organization_id FROM public.%I WHERE id = $1', NEW.reference_type)
     INTO v_org USING NEW.reference_id;

  IF v_org IS DISTINCT FROM NEW.organization_id THEN
    RAISE EXCEPTION 'Referenced record is not in this organization'
      USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_01_org_polymorphic_ref
  BEFORE INSERT OR UPDATE OF organization_id, reference_type, reference_id ON email_log
  FOR EACH ROW EXECUTE FUNCTION fn_check_polymorphic_reference();

CREATE TRIGGER trg_01_org_polymorphic_ref
  BEFORE INSERT OR UPDATE OF organization_id, reference_type, reference_id ON notifications
  FOR EACH ROW EXECUTE FUNCTION fn_check_polymorphic_reference();


-- 6.0n  Last-admin guard (F9)
-- ----------------------------------------------------------------------------
-- An organization must always keep at least one active admin, or nobody can
-- manage it. Blocks demoting, deactivating or deleting the final admin. The other
-- admins' rows are locked while checking, so two admins cannot remove each other
-- at the same instant.
CREATE OR REPLACE FUNCTION fn_guard_last_admin()
RETURNS TRIGGER AS $$
BEGIN
  IF OLD.role = 'admin' AND OLD.is_active = TRUE
     AND (TG_OP = 'DELETE' OR NEW.role <> 'admin' OR NEW.is_active = FALSE) THEN

    PERFORM 1
       FROM public.memberships m
      WHERE m.organization_id = OLD.organization_id
        AND m.role = 'admin'
        AND m.is_active = TRUE
        AND m.id <> OLD.id
        FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'An organization must keep at least one active admin'
        USING ERRCODE = 'PT409';
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_memberships_last_admin
  BEFORE UPDATE OF role, is_active OR DELETE ON memberships
  FOR EACH ROW EXECUTE FUNCTION fn_guard_last_admin();


-- 6.0o  Atomic organization bootstrap (F9)
-- ----------------------------------------------------------------------------
-- Creates the organization AND its first admin membership in one transaction, so an
-- organization can never exist without someone able to manage it. The counter row
-- is created by trg_organizations_create_counters. Backend (service_role) only.
CREATE OR REPLACE FUNCTION fn_create_organization(
  p_name           TEXT,
  p_slug           TEXT,
  p_timezone       TEXT,
  p_admin_user_id  UUID
)
RETURNS SETOF organizations AS $$
DECLARE
  v_org organizations;
BEGIN
  IF p_admin_user_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM users
        WHERE id = p_admin_user_id AND is_active = TRUE AND deleted_at IS NULL
     ) THEN
    RAISE EXCEPTION 'A valid, active first admin user is required' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO organizations (name, slug, timezone)
  VALUES (p_name, lower(p_slug), COALESCE(p_timezone, 'UTC'))
  RETURNING * INTO v_org;

  INSERT INTO memberships (organization_id, user_id, role)
  VALUES (v_org.id, p_admin_user_id, 'admin');

  RETURN NEXT v_org;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_create_organization(TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_create_organization(TEXT, TEXT, TEXT, UUID) TO service_role;


-- ────────────────────────────────────────────────────────────────────────────
-- 6.1  AUTO-UPDATE updated_at TIMESTAMPS
-- ────────────────────────────────────────────────────────────────────────────

CREATE TRIGGER trg_organizations_updated_at
  BEFORE UPDATE ON organizations FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_memberships_updated_at
  BEFORE UPDATE ON memberships FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_users_updated_at
  BEFORE UPDATE ON users FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_trades_updated_at
  BEFORE UPDATE ON trades FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_vendors_updated_at
  BEFORE UPDATE ON vendors FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_vendor_contacts_updated_at
  BEFORE UPDATE ON vendor_contacts FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_vendor_documents_updated_at
  BEFORE UPDATE ON vendor_documents FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_projects_updated_at
  BEFORE UPDATE ON projects FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_tasks_updated_at
  BEFORE UPDATE ON tasks FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_bid_templates_updated_at
  BEFORE UPDATE ON bid_templates FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_bid_packages_updated_at
  BEFORE UPDATE ON bid_packages FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_bid_invitations_updated_at
  BEFORE UPDATE ON bid_invitations FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_bid_submissions_updated_at
  BEFORE UPDATE ON bid_submissions FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_awards_updated_at
  BEFORE UPDATE ON awards FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_contracts_updated_at
  BEFORE UPDATE ON contracts FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_docusign_envelopes_updated_at
  BEFORE UPDATE ON docusign_envelopes FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_milestones_updated_at
  BEFORE UPDATE ON milestones FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_bid_revision_requests_updated_at
  BEFORE UPDATE ON bid_revision_requests FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_contract_signers_updated_at
  BEFORE UPDATE ON contract_signers FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_vpr_updated_at
  BEFORE UPDATE ON vendor_performance_reviews FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_holidays_updated_at
  BEFORE UPDATE ON holidays FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_organization_invitations_updated_at
  BEFORE UPDATE ON organization_invitations FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.2  BID PACKAGE ROUND NUMBER AUTO-INCREMENT
-- ────────────────────────────────────────────────────────────────────────────
-- round_number = (current max round for that task) + 1.

CREATE OR REPLACE FUNCTION fn_set_bid_package_round_number()
RETURNS TRIGGER AS $$
BEGIN
  SELECT COALESCE(MAX(round_number), 0) + 1
    INTO NEW.round_number
    FROM bid_packages
   WHERE task_id = NEW.task_id;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bid_packages_round_number
  BEFORE INSERT ON bid_packages
  FOR EACH ROW EXECUTE FUNCTION fn_set_bid_package_round_number();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.3  SYNC BID INVITATION STATUS ON SUBMISSION
-- ────────────────────────────────────────────────────────────────────────────
-- When a submission is created with or transitions to 'submitted', update the
-- parent invitation. responded_at uses COALESCE so revisions do not overwrite
-- the original response timestamp.

CREATE OR REPLACE FUNCTION fn_sync_bid_invitation_on_submission()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status = 'submitted' AND (OLD IS NULL OR OLD.status IS DISTINCT FROM 'submitted') THEN
    UPDATE bid_invitations
       SET status       = 'submitted',
           responded_at = COALESCE(responded_at, NOW())
     WHERE id = NEW.bid_invitation_id;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bid_submissions_sync_invitation
  AFTER INSERT OR UPDATE ON bid_submissions
  FOR EACH ROW EXECUTE FUNCTION fn_sync_bid_invitation_on_submission();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.4  VENDOR ONBOARDING STATUS SYNC (DISABLED)
-- ────────────────────────────────────────────────────────────────────────────
-- DECISION: onboarding status is managed manually by the PM, not auto-synced
-- from documents (the PM may need to verify details beyond document presence).
-- The original trigger is intentionally not installed.


-- ────────────────────────────────────────────────────────────────────────────
-- 6.4a  DENORMALIZED FIELD CONSISTENCY: bid_submissions.vendor_id
-- ────────────────────────────────────────────────────────────────────────────
-- BACKEND CONTRACT: the vendor never inserts into bid_submissions directly.
-- The API must resolve vendor_id from the bid_invitation record; never trust a
-- client-supplied vendor_id.

CREATE OR REPLACE FUNCTION fn_enforce_submission_vendor_consistency()
RETURNS TRIGGER AS $$
DECLARE
  v_invitation_vendor_id UUID;
BEGIN
  SELECT vendor_id INTO v_invitation_vendor_id
    FROM bid_invitations
   WHERE id = NEW.bid_invitation_id;

  IF NEW.vendor_id IS DISTINCT FROM v_invitation_vendor_id THEN
    RAISE EXCEPTION 'bid_submissions.vendor_id (%) does not match bid_invitations.vendor_id (%) for invitation %',
      NEW.vendor_id, v_invitation_vendor_id, NEW.bid_invitation_id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bid_submissions_enforce_vendor
  BEFORE INSERT OR UPDATE OF vendor_id ON bid_submissions
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_submission_vendor_consistency();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.4b  DENORMALIZED FIELD CONSISTENCY: awards.vendor_id & awards.task_id
-- ────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION fn_enforce_award_consistency()
RETURNS TRIGGER AS $$
DECLARE
  v_submission_vendor_id UUID;
  v_chain_task_id        UUID;
BEGIN
  SELECT vendor_id INTO v_submission_vendor_id
    FROM bid_submissions
   WHERE id = NEW.bid_submission_id;

  IF NEW.vendor_id IS DISTINCT FROM v_submission_vendor_id THEN
    RAISE EXCEPTION 'awards.vendor_id (%) does not match bid_submissions.vendor_id (%) for submission %',
      NEW.vendor_id, v_submission_vendor_id, NEW.bid_submission_id;
  END IF;

  -- bid_submission -> bid_invitation -> bid_package -> task
  SELECT bp.task_id INTO v_chain_task_id
    FROM bid_submissions bs
    JOIN bid_invitations bi ON bi.id = bs.bid_invitation_id
    JOIN bid_packages    bp ON bp.id = bi.bid_package_id
   WHERE bs.id = NEW.bid_submission_id;

  IF NEW.task_id IS DISTINCT FROM v_chain_task_id THEN
    RAISE EXCEPTION 'awards.task_id (%) does not match bid chain task_id (%) for submission %',
      NEW.task_id, v_chain_task_id, NEW.bid_submission_id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_awards_enforce_consistency
  BEFORE INSERT OR UPDATE OF vendor_id, task_id ON awards
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_award_consistency();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.4c  DENORMALIZED FIELD CONSISTENCY: contracts.vendor_id & contracts.task_id
-- ────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION fn_enforce_contract_consistency()
RETURNS TRIGGER AS $$
DECLARE
  v_award_vendor_id UUID;
  v_award_task_id   UUID;
BEGIN
  SELECT vendor_id, task_id
    INTO v_award_vendor_id, v_award_task_id
    FROM awards
   WHERE id = NEW.award_id;

  IF NEW.vendor_id IS DISTINCT FROM v_award_vendor_id THEN
    RAISE EXCEPTION 'contracts.vendor_id (%) does not match awards.vendor_id (%) for award %',
      NEW.vendor_id, v_award_vendor_id, NEW.award_id;
  END IF;

  IF NEW.task_id IS DISTINCT FROM v_award_task_id THEN
    RAISE EXCEPTION 'contracts.task_id (%) does not match awards.task_id (%) for award %',
      NEW.task_id, v_award_task_id, NEW.award_id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_contracts_enforce_consistency
  BEFORE INSERT OR UPDATE OF vendor_id, task_id ON contracts
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_contract_consistency();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.4d  DENORMALIZED FIELD CONSISTENCY: milestones.task_id
-- ────────────────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION fn_enforce_milestone_task_consistency()
RETURNS TRIGGER AS $$
DECLARE
  v_contract_task_id UUID;
BEGIN
  SELECT task_id INTO v_contract_task_id
    FROM contracts
   WHERE id = NEW.contract_id;

  IF NEW.task_id IS DISTINCT FROM v_contract_task_id THEN
    RAISE EXCEPTION 'milestones.task_id (%) does not match contracts.task_id (%) for contract %',
      NEW.task_id, v_contract_task_id, NEW.contract_id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_milestones_enforce_task
  BEFORE INSERT OR UPDATE OF task_id ON milestones
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_milestone_task_consistency();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.5  VENDOR CAPACITY MANAGEMENT
-- ────────────────────────────────────────────────────────────────────────────
--   A) Award accepted                              -> +1
--      Award revoked after acceptance              -> -1 (unless a contract already
--                                                     completed/terminated: no double-decrement)
--   B) Contract completed/terminated               -> -1
-- GREATEST(..., 0) is a safety net against negatives.

CREATE OR REPLACE FUNCTION fn_manage_vendor_capacity_on_award()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status = 'accepted' AND OLD.status IS DISTINCT FROM 'accepted' THEN
    UPDATE vendors
       SET current_active_jobs = current_active_jobs + 1
     WHERE id = NEW.vendor_id;
  END IF;

  IF OLD.status = 'accepted' AND NEW.status IN ('cancelled', 'declined_by_vendor') THEN
    IF NOT EXISTS (
      SELECT 1 FROM contracts
       WHERE award_id = NEW.id
         AND status IN ('completed', 'terminated')
    ) THEN
      UPDATE vendors
         SET current_active_jobs = GREATEST(current_active_jobs - 1, 0)
       WHERE id = NEW.vendor_id;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_awards_manage_vendor_capacity
  AFTER UPDATE ON awards
  FOR EACH ROW EXECUTE FUNCTION fn_manage_vendor_capacity_on_award();


CREATE OR REPLACE FUNCTION fn_manage_vendor_capacity_on_contract()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status IN ('completed', 'terminated')
     AND OLD.status NOT IN ('completed', 'terminated') THEN
    UPDATE vendors
       SET current_active_jobs = GREATEST(current_active_jobs - 1, 0)
     WHERE id = NEW.vendor_id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_contracts_manage_vendor_capacity
  AFTER UPDATE ON contracts
  FOR EACH ROW EXECUTE FUNCTION fn_manage_vendor_capacity_on_contract();


-- 6.5c  Vendor performance review: vendor_id must match the contract's vendor
CREATE OR REPLACE FUNCTION fn_enforce_review_vendor_consistency()
RETURNS TRIGGER AS $$
DECLARE v_contract_vendor UUID;
BEGIN
  SELECT vendor_id INTO v_contract_vendor FROM contracts WHERE id = NEW.contract_id;
  IF v_contract_vendor IS NULL THEN
    RAISE EXCEPTION 'Contract % not found', NEW.contract_id USING ERRCODE = 'PT404';
  END IF;
  IF NEW.vendor_id <> v_contract_vendor THEN
    RAISE EXCEPTION 'vendor_id (%) does not match contract vendor (%)',
      NEW.vendor_id, v_contract_vendor USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_vpr_vendor_consistency
  BEFORE INSERT OR UPDATE OF vendor_id, contract_id ON vendor_performance_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_review_vendor_consistency();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.6  SUPERSESSION CHAIN VALIDATOR
-- ────────────────────────────────────────────────────────────────────────────
-- A submission with a non-NULL supersedes_submission_id must form a well-shaped
-- chain: predecessor exists, same invitation, predecessor finalized (not a draft),
-- and revision_number = predecessor.revision_number + 1.

CREATE OR REPLACE FUNCTION fn_enforce_supersession_chain()
RETURNS TRIGGER AS $$
DECLARE
  v_predecessor RECORD;
BEGIN
  IF NEW.supersedes_submission_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT bid_invitation_id, is_draft, revision_number
    INTO v_predecessor
    FROM bid_submissions
   WHERE id = NEW.supersedes_submission_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Supersedes_submission_id (%) references a non-existent submission', NEW.supersedes_submission_id;
  END IF;

  IF v_predecessor.bid_invitation_id != NEW.bid_invitation_id THEN
    RAISE EXCEPTION 'Supersession must stay within the same bid_invitation. predecessor=%, new=%',
      v_predecessor.bid_invitation_id, NEW.bid_invitation_id;
  END IF;

  IF v_predecessor.is_draft = TRUE THEN
    RAISE EXCEPTION 'Cannot supersede a draft submission (predecessor id = %)', NEW.supersedes_submission_id;
  END IF;

  IF NEW.revision_number != v_predecessor.revision_number + 1 THEN
    RAISE EXCEPTION 'revision_number must equal predecessor.revision_number + 1. Got: %, expected: %',
      NEW.revision_number, v_predecessor.revision_number + 1;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bid_submissions_enforce_supersession
  BEFORE INSERT OR UPDATE OF supersedes_submission_id, revision_number
  ON bid_submissions
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_supersession_chain();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.7  PREDECESSOR-FLIP ON REVISION FINALIZE
-- ────────────────────────────────────────────────────────────────────────────
-- When a revision draft finalizes (is_draft TRUE -> FALSE), flip the
-- predecessor's is_superseded to TRUE.
--
-- Load-bearing: BEFORE UPDATE OF is_draft. The inner UPDATE on the predecessor
-- completes (including its index update) inside the BEFORE trigger, so by the time
-- the partial unique index is checked for the outer UPDATE, the predecessor no
-- longer matches the predicate. Recursion terminates because the column filter
-- OF is_draft keeps this from re-firing on the predecessor's is_superseded update.

CREATE OR REPLACE FUNCTION fn_flip_superseded_on_revision_finalize()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.supersedes_submission_id IS NOT NULL
     AND OLD.is_draft = TRUE
     AND NEW.is_draft = FALSE
     AND NEW.is_superseded = FALSE THEN

    UPDATE bid_submissions
       SET is_superseded = TRUE
     WHERE id = NEW.supersedes_submission_id
       AND is_superseded = FALSE;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bid_submissions_flip_superseded
  BEFORE UPDATE OF is_draft ON bid_submissions
  FOR EACH ROW EXECUTE FUNCTION fn_flip_superseded_on_revision_finalize();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.8  AUTO-CLOSE REVISION REQUEST ON FINALIZE
-- ────────────────────────────────────────────────────────────────────────────
-- AFTER UPDATE only (the body dereferences OLD). Revisions are created as drafts
-- and finalized via UPDATE, so UPDATE-only is sufficient.

CREATE OR REPLACE FUNCTION fn_close_revision_request_on_finalize()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.supersedes_submission_id IS NOT NULL
     AND OLD.is_draft = TRUE
     AND NEW.is_draft = FALSE
     AND NEW.status = 'submitted' THEN

    UPDATE bid_revision_requests
       SET status = 'submitted',
           responded_at = NOW()
     WHERE original_submission_id = NEW.supersedes_submission_id
       AND status = 'pending';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_bid_submissions_close_revision_request
  AFTER UPDATE ON bid_submissions
  FOR EACH ROW EXECUTE FUNCTION fn_close_revision_request_on_finalize();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.9  SUPABASE AUTH -> USER PROFILE CREATION
-- ────────────────────────────────────────────────────────────────────────────
-- Creates a public.users profile when someone signs up via Supabase Auth.
-- It creates the IDENTITY only. Organization access is granted separately by
-- the invite flow, which inserts a membership.
-- SECURITY: signup metadata is CLIENT-CONTROLLED, so it is never trusted for
-- privileges. Only full_name (display text) is read from it. The profile role is
-- always the least-privileged one; the real role lives in memberships and is set
-- by the backend.

CREATE OR REPLACE FUNCTION fn_handle_new_auth_user()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.users (id, email, full_name, role)
  VALUES (
    NEW.id,
    NEW.email,
    left(COALESCE(NULLIF(btrim(NEW.raw_user_meta_data ->> 'full_name'), ''), split_part(NEW.email, '@', 1)), 255),
    'project_manager'
  );
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = '';

-- This trigger is on auth.users (Supabase-managed schema). Run AFTER the public schema is deployed.
CREATE TRIGGER trg_on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION fn_handle_new_auth_user();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.10  MILESTONE_EVENTS IMMUTABILITY
-- ────────────────────────────────────────────────────────────────────────────
-- The ledger IS the audit trail. Not even a service_role bug may rewrite it.

CREATE OR REPLACE FUNCTION fn_block_milestone_event_mutation()
RETURNS TRIGGER AS $$
BEGIN
  RAISE EXCEPTION 'milestone_events is append-only (attempted % on event %)',
    TG_OP, COALESCE(OLD.id, NEW.id)
    USING ERRCODE = 'PT403';
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_milestone_events_immutable
  BEFORE UPDATE OR DELETE ON milestone_events
  FOR EACH ROW EXECUTE FUNCTION fn_block_milestone_event_mutation();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.11  MILESTONE DATE GUARD (closes the backdoor-reschedule hole)
-- ────────────────────────────────────────────────────────────────────────────
-- Without this, a plain UPDATE on end_date would move the date WITHOUT bumping
-- cycle_number and WITHOUT writing a ledger event, leaving every outstanding
-- check-in token valid against a plan that no longer exists.
--
-- Live = status has left 'scheduled', OR any check-in email has been sent.
-- transition_milestone() sets a transaction-local flag (app.milestone_transition)
-- to identify itself as the legitimate writer; every other writer is blocked.

CREATE OR REPLACE FUNCTION fn_guard_milestone_dates()
RETURNS TRIGGER AS $$
DECLARE
  v_is_authoritative BOOLEAN;
  v_alerts_sent      BOOLEAN;
BEGIN
  IF NEW.start_date IS NOT DISTINCT FROM OLD.start_date
     AND NEW.end_date IS NOT DISTINCT FROM OLD.end_date THEN
    RETURN NEW;
  END IF;

  v_is_authoritative := COALESCE(
    current_setting('app.milestone_transition', TRUE) = 'on', FALSE
  );
  IF v_is_authoritative THEN
    RETURN NEW;
  END IF;

  SELECT EXISTS (SELECT 1 FROM milestone_alerts WHERE milestone_id = OLD.id)
    INTO v_alerts_sent;

  IF OLD.status <> 'scheduled' OR v_alerts_sent THEN
    RAISE EXCEPTION
      'Dates are locked once the milestone is live (status=%, check-ins sent=%). Use reschedule.',
      OLD.status, v_alerts_sent
      USING ERRCODE = 'PT409';
  END IF;

  -- Still scheduled and never announced: a plan CORRECTION, not a slip.
  NEW.baseline_end_date := NEW.end_date;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_milestones_guard_dates
  BEFORE UPDATE OF start_date, end_date ON milestones
  FOR EACH ROW EXECUTE FUNCTION fn_guard_milestone_dates();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.12  HOLIDAY CALENDAR GUARDRAILS (per organization)
-- ────────────────────────────────────────────────────────────────────────────
-- Three limits, each evaluated WITHIN the holiday's own organization. None exist
-- because an admin would act maliciously; they exist because a bad bulk import or a
-- date-range UI bug would silently stop every vendor from ever being flagged.
--   1. Past dates frozen      - protects the integrity of milestone_events
--   2. Max 25 holidays / year - generous headroom over any national calendar
--   3. Max 14 consecutive     - permits a shutdown week, blocks a shutdown month
-- "Today" is the organization's own date (fn_org_today).

CREATE OR REPLACE FUNCTION fn_holidays_guardrails()
RETURNS TRIGGER AS $$
DECLARE
  v_org        UUID;
  v_today      DATE;
  v_date       DATE;
  v_year_count INTEGER;
  v_run_start  DATE;
  v_run_end    DATE;
  v_run_len    INTEGER;
BEGIN
  v_org   := COALESCE(NEW.organization_id, OLD.organization_id);
  v_today := fn_org_today(v_org);
  v_date  := COALESCE(NEW.holiday_date, OLD.holiday_date);

  IF v_date < v_today THEN
    RAISE EXCEPTION 'Cannot % a holiday on % (past dates are frozen; it may already have affected a responsiveness decision)',
      lower(TG_OP), v_date USING ERRCODE = 'PT422';
  END IF;

  IF TG_OP = 'UPDATE' AND OLD.holiday_date < v_today THEN
    RAISE EXCEPTION 'Cannot modify the holiday on % (past dates are frozen)',
      OLD.holiday_date USING ERRCODE = 'PT422';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;

  SELECT COUNT(*) INTO v_year_count
    FROM holidays
   WHERE organization_id = v_org
     AND EXTRACT(YEAR FROM holiday_date) = EXTRACT(YEAR FROM NEW.holiday_date)
     AND id <> NEW.id;

  IF v_year_count >= 25 THEN
    RAISE EXCEPTION 'Year % already has % holidays (max 25). Remove one before adding another.',
      EXTRACT(YEAR FROM NEW.holiday_date), v_year_count USING ERRCODE = 'PT422';
  END IF;

  -- Contiguous-run cap. Walk out from the new date across holidays AND weekends
  -- alike, since a Fri-to-Mon block is a 4-day closure in practice.
  v_run_start := NEW.holiday_date;
  LOOP
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM holidays
       WHERE organization_id = v_org AND holiday_date = v_run_start - 1 AND id <> NEW.id
    ) AND EXTRACT(DOW FROM v_run_start - 1) NOT IN (0, 6);
    v_run_start := v_run_start - 1;
  END LOOP;

  v_run_end := NEW.holiday_date;
  LOOP
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM holidays
       WHERE organization_id = v_org AND holiday_date = v_run_end + 1 AND id <> NEW.id
    ) AND EXTRACT(DOW FROM v_run_end + 1) NOT IN (0, 6);
    v_run_end := v_run_end + 1;
  END LOOP;

  v_run_len := (v_run_end - v_run_start) + 1;
  IF v_run_len > 14 THEN
    RAISE EXCEPTION 'This would create a % day closure from % to % (max 14 consecutive non-working days)',
      v_run_len, v_run_start, v_run_end USING ERRCODE = 'PT422';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_holidays_guardrails
  BEFORE INSERT OR UPDATE OR DELETE ON holidays
  FOR EACH ROW EXECUTE FUNCTION fn_holidays_guardrails();


-- ────────────────────────────────────────────────────────────────────────────
-- 6.13  BUSINESS-DAY ARITHMETIC (per organization; single source of calendar truth)
-- ────────────────────────────────────────────────────────────────────────────
-- Every consumer (responsiveness sweep, reminder offsets) calls these with the
-- organization whose calendar applies. No weekend/holiday-skipping date math
-- should exist anywhere else. STABLE, not IMMUTABLE: they read a changing table.
-- Read-only helpers: granted to authenticated as well as service_role.

CREATE OR REPLACE FUNCTION fn_is_business_day(p_organization_id UUID, p_date DATE)
RETURNS BOOLEAN AS $$
  SELECT p_date IS NOT NULL
     AND EXTRACT(DOW FROM p_date) NOT IN (0, 6)
     AND NOT EXISTS (
           SELECT 1 FROM holidays
            WHERE organization_id = p_organization_id AND holiday_date = p_date
         );
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION fn_is_business_day(UUID, DATE) IS 'TRUE when the date is neither a weekend nor one of the organization''s holidays. Weekends are hardcoded by design.';

CREATE OR REPLACE FUNCTION fn_add_business_days(p_organization_id UUID, p_start DATE, p_days INTEGER)
RETURNS DATE AS $$
DECLARE
  v_cursor    DATE    := p_start;
  v_remaining INTEGER := p_days;
  v_guard     INTEGER := 0;
BEGIN
  IF p_start IS NULL OR p_days IS NULL THEN
    RETURN NULL;
  END IF;
  IF p_days < 0 THEN
    RAISE EXCEPTION 'fn_add_business_days does not support negative offsets (got %)', p_days
      USING ERRCODE = 'PT422';
  END IF;

  WHILE v_remaining > 0 LOOP
    v_cursor := v_cursor + 1;
    IF fn_is_business_day(p_organization_id, v_cursor) THEN
      v_remaining := v_remaining - 1;
    END IF;
    v_guard := v_guard + 1;
    IF v_guard > (p_days * 7) + 400 THEN
      RAISE EXCEPTION 'fn_add_business_days runaway from % (+% days). Check holidays for an implausible block.',
        p_start, p_days;
    END IF;
  END LOOP;

  RETURN v_cursor;
END;
$$ LANGUAGE plpgsql STABLE;

COMMENT ON FUNCTION fn_add_business_days(UUID, DATE, INTEGER) IS 'Advance a date by N business days in the organization''s calendar. Inverse of fn_business_days_between.';

CREATE OR REPLACE FUNCTION fn_business_days_between(p_organization_id UUID, p_from DATE, p_to DATE)
RETURNS INTEGER AS $$
  SELECT CASE
    WHEN p_from IS NULL OR p_to IS NULL THEN NULL
    WHEN p_to <= p_from THEN 0
    ELSE (
      SELECT COUNT(*)::INTEGER
        FROM generate_series(p_from + 1, p_to, INTERVAL '1 day') AS d(day)
       WHERE fn_is_business_day(p_organization_id, d.day::DATE)
    )
  END;
$$ LANGUAGE sql STABLE;

COMMENT ON FUNCTION fn_business_days_between(UUID, DATE, DATE) IS 'Business days elapsed in (p_from, p_to] in the organization''s calendar. Exact inverse of fn_add_business_days. Returns 0 when p_to <= p_from.';

REVOKE ALL ON FUNCTION fn_is_business_day(UUID, DATE)              FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION fn_add_business_days(UUID, DATE, INTEGER)   FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION fn_business_days_between(UUID, DATE, DATE)  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fn_is_business_day(UUID, DATE)              TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION fn_add_business_days(UUID, DATE, INTEGER)   TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION fn_business_days_between(UUID, DATE, DATE)  TO authenticated, service_role;


-- ============================================================================
-- SECTION 7: APPLICATION RPC FUNCTIONS (callable via PostgREST /rpc)
-- ============================================================================
-- Invoked directly by the backend through db.rpc(). Each runs in a single
-- implicit transaction, which is how the app gets multi-statement atomicity that
-- PostgREST otherwise can't express.
--
-- TENANCY MODEL: these are granted to service_role only, and service_role BYPASSES
-- RLS. So every RPC takes p_organization_id as its FIRST argument and asserts
-- (fn_assert_in_org) that each record id it receives belongs to that organization
-- before touching anything; a foreign or missing id gives a generic 404. New rows
-- still take their organization from the parent chain (trg_00_org_inherit), and
-- the same-organization triggers remain as the second line of defence.
-- The backend passes the ACTIVE organization it has already authorized.
--
-- PRIVILEGE RULE (Supabase): GRANT alone is NOT sufficient. Supabase's default
-- privileges already grant EXECUTE on public functions to anon and authenticated,
-- so every write RPC needs BOTH:
--   REVOKE ALL   ON FUNCTION <fn>(<args>) FROM PUBLIC, anon, authenticated;
--   GRANT EXECUTE ON FUNCTION <fn>(<args>) TO service_role;
-- ----------------------------------------------------------------------------

-- 7.1  fn_create_award: atomic award write
-- ----------------------------------------------------------------------------
-- Inserts the award at 'pending_acceptance' AND flips the task to 'awarded' in ONE
-- transaction, so a partial failure can never leave a dangling award with an
-- un-flipped task. The pre-award validation gate (block / warn / override) runs in
-- the backend BEFORE this is called. A second active award on the same task raises
-- 23505 from idx_awards_one_active_per_task and rolls everything back.

CREATE OR REPLACE FUNCTION fn_create_award(
  p_organization_id        UUID,
  p_task_id                UUID,
  p_bid_submission_id      UUID,
  p_vendor_id              UUID,
  p_awarded_by             UUID,
  p_award_amount           NUMERIC,
  p_has_override           BOOLEAN,
  p_override_justification TEXT,
  p_instructions           TEXT,
  p_contract_valid_days    INTEGER,
  p_work_duration_days     INTEGER,
  p_validation_results     JSONB,
  p_signer_id              UUID
)
RETURNS SETOF awards AS $$
DECLARE
  v_award awards;
BEGIN
  PERFORM fn_assert_in_org('tasks',            p_task_id,           p_organization_id);
  PERFORM fn_assert_in_org('bid_submissions',  p_bid_submission_id, p_organization_id);
  PERFORM fn_assert_in_org('vendors',          p_vendor_id,         p_organization_id);
  PERFORM fn_assert_in_org('contract_signers', p_signer_id,         p_organization_id);

  INSERT INTO awards (
    task_id, bid_submission_id, vendor_id, awarded_by, award_amount,
    instructions, contract_valid_days, work_duration_days,
    has_override, override_justification, validation_results, status,
    signer_id
  ) VALUES (
    p_task_id, p_bid_submission_id, p_vendor_id, p_awarded_by, p_award_amount,
    p_instructions, COALESCE(p_contract_valid_days, 365), p_work_duration_days,
    p_has_override, p_override_justification, p_validation_results,
    'pending_acceptance',
    p_signer_id
  )
  RETURNING * INTO v_award;

  UPDATE tasks SET status = 'awarded' WHERE id = p_task_id;

  RETURN NEXT v_award;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_create_award(
  UUID, UUID, UUID, UUID, UUID, NUMERIC, BOOLEAN, TEXT, TEXT, INTEGER, INTEGER, JSONB, UUID
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION fn_create_award(
  UUID, UUID, UUID, UUID, UUID, NUMERIC, BOOLEAN, TEXT, TEXT, INTEGER, INTEGER, JSONB, UUID
) TO service_role;


-- 7.2  fn_create_bid_package_with_invitations: atomic bid-package write
-- ----------------------------------------------------------------------------
-- Creates the bid_packages row, its bid_package_documents, one bid_invitations row
-- per vendor (status 'pending_send', sent_at NULL), and one magic_link_tokens row
-- per invitation, then flips a draft task to 'bidding', all in ONE transaction.
-- Either the whole package exists or none of it does.
--
-- Validation (task/vendor/contact/document checks) runs in the backend BEFORE this
-- call; this function is the write only. Token HASHES are generated in the backend
-- and passed in via p_vendors; raw tokens never touch the DB. Emails are sent AFTER
-- this returns; the service then reconciles each invitation to 'sent' or 'send_failed'.
--
-- p_vendors is a JSONB array: {"vendor_id": uuid, "vendor_contact_id": uuid, "token_hash": text}
-- Every token shares the package deadline as its expires_at.
-- Returns JSONB: {bid_package_id, round_number, invitations:[{vendor_id, invitation_id}]}

CREATE OR REPLACE FUNCTION fn_create_bid_package_with_invitations(
  p_organization_id            UUID,
  p_task_id                    UUID,
  p_deadline                   TIMESTAMPTZ,
  p_bid_template_id            UUID,
  p_created_by                 UUID,
  p_instructions               TEXT,
  p_desired_start_date         DATE,
  p_scope_of_work_document_id  UUID,
  p_project_document_ids       UUID[],
  p_vendors                    JSONB
)
RETURNS JSONB AS $$
DECLARE
  v_bid_package   bid_packages;
  v_doc_id        UUID;
  v_vendor        JSONB;
  v_invitation_id UUID;
  v_invitations   JSONB := '[]'::jsonb;
BEGIN
  -- 0. Every id must belong to the organization
  PERFORM fn_assert_in_org('tasks',             p_task_id,                   p_organization_id);
  PERFORM fn_assert_in_org('bid_templates',     p_bid_template_id,           p_organization_id);
  PERFORM fn_assert_in_org('project_documents', p_scope_of_work_document_id, p_organization_id);
  IF p_project_document_ids IS NOT NULL THEN
    FOREACH v_doc_id IN ARRAY p_project_document_ids LOOP
      PERFORM fn_assert_in_org('project_documents', v_doc_id, p_organization_id);
    END LOOP;
  END IF;
  FOR v_vendor IN SELECT * FROM jsonb_array_elements(p_vendors) LOOP
    PERFORM fn_assert_in_org('vendors',         (v_vendor->>'vendor_id')::uuid,         p_organization_id);
    PERFORM fn_assert_in_org('vendor_contacts', (v_vendor->>'vendor_contact_id')::uuid, p_organization_id);
  END LOOP;

  -- 1. Bid package (round_number auto-set by trg_bid_packages_round_number)
  INSERT INTO bid_packages (
    task_id, deadline, bid_template_id, created_by,
    instructions, desired_start_date, scope_of_work_document_id, status
  ) VALUES (
    p_task_id, p_deadline, p_bid_template_id, p_created_by,
    p_instructions, p_desired_start_date, p_scope_of_work_document_id, 'open'
  )
  RETURNING * INTO v_bid_package;

  -- 2. Bid package documents
  IF p_project_document_ids IS NOT NULL THEN
    FOREACH v_doc_id IN ARRAY p_project_document_ids LOOP
      INSERT INTO bid_package_documents (bid_package_id, project_document_id)
      VALUES (v_bid_package.id, v_doc_id);
    END LOOP;
  END IF;

  -- 3. One invitation (not yet emailed) + one magic link token per vendor
  FOR v_vendor IN SELECT * FROM jsonb_array_elements(p_vendors) LOOP
    INSERT INTO bid_invitations (
      bid_package_id, vendor_id, vendor_contact_id, status, sent_at
    ) VALUES (
      v_bid_package.id,
      (v_vendor->>'vendor_id')::uuid,
      (v_vendor->>'vendor_contact_id')::uuid,
      'pending_send',
      NULL
    )
    RETURNING id INTO v_invitation_id;

    INSERT INTO magic_link_tokens (
      bid_invitation_id, vendor_id, token_hash, expires_at, is_used
    ) VALUES (
      v_invitation_id,
      (v_vendor->>'vendor_id')::uuid,
      v_vendor->>'token_hash',
      p_deadline,
      FALSE
    );

    v_invitations := v_invitations || jsonb_build_object(
      'vendor_id',     v_vendor->>'vendor_id',
      'invitation_id', v_invitation_id
    );
  END LOOP;

  -- 4. Move the task into 'bidding' only when it is still a draft
  UPDATE tasks SET status = 'bidding'
   WHERE id = p_task_id AND status = 'draft';

  RETURN jsonb_build_object(
    'bid_package_id', v_bid_package.id,
    'round_number',   v_bid_package.round_number,
    'invitations',    v_invitations
  );
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_create_bid_package_with_invitations(
  UUID, UUID, TIMESTAMPTZ, UUID, UUID, TEXT, DATE, UUID, UUID[], JSONB
) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION fn_create_bid_package_with_invitations(
  UUID, UUID, TIMESTAMPTZ, UUID, UUID, TEXT, DATE, UUID, UUID[], JSONB
) TO service_role;


-- 7.2b  fn_cancel_bid_package: atomic round void + parent-task reconciliation
-- ----------------------------------------------------------------------------
-- Flips the package to 'cancelled' and, when that was the task's LAST live round,
-- returns the task to 'draft', in ONE transaction. 'draft' is the target because
-- fn_create_bid_package_with_invitations advances the task only WHERE status =
-- 'draft'; any other resting value makes a later rebid a silent no-op.
--
-- The task's ALLOWED_TRANSITIONS map in the backend gates the PATCH endpoint only;
-- nothing on the cancel path reads it, and this bypass is deliberate.
--
-- The revision cancel, token revoke and bid_invitations convergence stay in the
-- backend ahead of this call. The status guard mirrors the backend's exactly
-- (open | evaluating); the PT codes are a concurrency backstop.

CREATE OR REPLACE FUNCTION fn_cancel_bid_package(
  p_organization_id UUID,
  p_bid_package_id UUID,
  p_cancelled_by   UUID
)
RETURNS SETOF bid_packages AS $$
DECLARE
  v_package   bid_packages;
  v_live_left INTEGER;
BEGIN
  PERFORM fn_assert_in_org('bid_packages', p_bid_package_id, p_organization_id);

  SELECT * INTO v_package
    FROM bid_packages
   WHERE id = p_bid_package_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Bid package % not found', p_bid_package_id
      USING ERRCODE = 'PT404';
  END IF;

  IF v_package.status NOT IN ('open', 'evaluating') THEN
    RAISE EXCEPTION
      'Cannot cancel: the package is ''%''. Only open or evaluating packages can be cancelled.',
      v_package.status
      USING ERRCODE = 'PT409';
  END IF;

  UPDATE bid_packages
     SET status       = 'cancelled',
         cancelled_by = p_cancelled_by,
         cancelled_at = NOW(),
         updated_at   = NOW()
   WHERE id = p_bid_package_id
   RETURNING * INTO v_package;

  -- Siblings only: the row above is already 'cancelled'.
  SELECT count(*) INTO v_live_left
    FROM bid_packages
   WHERE task_id = v_package.task_id
     AND status <> 'cancelled';

  -- The status = 'bidding' predicate is load-bearing: never stomp 'awarded',
  -- 'in_progress', or a value a PM set by hand.
  IF v_live_left = 0 THEN
    UPDATE tasks
       SET status     = 'draft',
           updated_at = NOW()
     WHERE id = v_package.task_id
       AND status = 'bidding';
  END IF;

  RETURN NEXT v_package;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_cancel_bid_package(UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION fn_cancel_bid_package(UUID, UUID, UUID) TO service_role;


-- 7.3  fn_create_milestone: atomic create + creation event
-- ----------------------------------------------------------------------------
-- Freezes the baseline and writes the opening ledger entry in one transaction, so a
-- milestone can never exist without its creation event. Contract resolution and
-- date validation run in the backend BEFORE this call. The consistency trigger
-- still fires inside this transaction and backstops task_id/contract_id.

CREATE OR REPLACE FUNCTION fn_create_milestone(
  p_organization_id UUID,
  p_task_id     UUID,
  p_contract_id UUID,
  p_name        TEXT,
  p_start_date  DATE,
  p_end_date    DATE,
  p_notes       TEXT,
  p_sort_order  INTEGER,
  p_created_by  UUID
)
RETURNS SETOF milestones AS $$
DECLARE
  v_milestone milestones;
BEGIN
  PERFORM fn_assert_in_org('tasks',     p_task_id,     p_organization_id);
  PERFORM fn_assert_in_org('contracts', p_contract_id, p_organization_id);

  INSERT INTO milestones (
    task_id, contract_id, name,
    start_date, end_date, baseline_end_date,
    status, cycle_number, sort_order, notes, created_by
  ) VALUES (
    p_task_id, p_contract_id, p_name,
    p_start_date, p_end_date,
    p_end_date,                        -- baseline frozen = the original committed finish
    'scheduled', 1, COALESCE(p_sort_order, 0), p_notes, p_created_by
  )
  RETURNING * INTO v_milestone;

  INSERT INTO milestone_events (
    milestone_id, from_status, to_status, trigger_type,
    actor_user_id, cycle_number, working_end_date, note
  ) VALUES (
    v_milestone.id, NULL, 'scheduled', 'creation',
    p_created_by, 1, p_end_date, 'Milestone created'
  );

  RETURN NEXT v_milestone;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL   ON FUNCTION fn_create_milestone(UUID, UUID, UUID, TEXT, DATE, DATE, TEXT, INTEGER, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_create_milestone(UUID, UUID, UUID, TEXT, DATE, DATE, TEXT, INTEGER, UUID) TO service_role;


-- 7.4  transition_milestone: THE single authoritative writer
-- ----------------------------------------------------------------------------
-- Every status change, from any actor (PM dashboard, vendor click handler, daily
-- scheduler), goes through here. Nothing else writes milestones.status.
--
--   1. FOR UPDATE row lock  -> concurrent clicks / job races serialize; first wins.
--   2. Legality check       -> any pair outside the transition table raises PT409.
--                              Callers decide what that means:
--                                PM action    -> 409 Conflict
--                                vendor click -> resolve to the "already recorded" page
--                                scheduler    -> log and skip
--   3. Apply status, actual dates, and on reschedule the new end date + a cycle
--      bump, which staleness-kills every outstanding token at a stroke.
--   4. Write exactly ONE immutable milestone_events row.
--
-- PostgREST convention: SQLSTATE 'PT<nnn>' sets the HTTP status directly, so
-- PT404/PT409/PT422 surface as real 404/409/422 rather than opaque 500s.

CREATE OR REPLACE FUNCTION transition_milestone(
  p_organization_id         UUID,
  p_milestone_id            UUID,
  p_action                  TEXT,
  p_actor_user_id           UUID DEFAULT NULL,   -- required for pm_* actions
  p_actor_vendor_contact_id UUID DEFAULT NULL,   -- required for vendor_* actions
  p_milestone_response_id   UUID DEFAULT NULL,
  p_milestone_alert_id      UUID DEFAULT NULL,
  p_actual_start_date       DATE DEFAULT NULL,
  p_actual_end_date         DATE DEFAULT NULL,
  p_new_end_date            DATE DEFAULT NULL,   -- required for pm_reschedule
  p_note                    TEXT DEFAULT NULL
)
RETURNS SETOF milestones AS $$
DECLARE
  v_cur          milestones;
  v_result       milestones;
  v_target       TEXT;
  v_trigger_type TEXT;
  v_is_resched   BOOLEAN := (p_action = 'pm_reschedule');
  v_new_cycle    INTEGER;
  v_eff_start    DATE;
BEGIN
  PERFORM fn_assert_in_org('milestones', p_milestone_id, p_organization_id);

  -- 0. Known action?
  IF p_action NOT IN (
       'pm_mark_started','pm_mark_completed','pm_reschedule','pm_cancel',
       'vendor_start_yes','vendor_start_no',
       'vendor_progress_yes','vendor_progress_no',
       'vendor_completion_yes','vendor_completion_no',
       'system_no_response'
     ) THEN
    RAISE EXCEPTION 'Unknown milestone action: %', p_action USING ERRCODE = 'PT422';
  END IF;

  -- 1. Lock the row.
  SELECT * INTO v_cur FROM milestones WHERE id = p_milestone_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone % not found', p_milestone_id USING ERRCODE = 'PT404';
  END IF;

  -- 2. THE TRANSITION TABLE. (current_status, action) -> target_status.
  --    Anything not listed is impossible. completed/cancelled are terminal.
  v_target := CASE
    -- PM actions -------------------------------------------------------------
    WHEN p_action = 'pm_mark_started'
         AND v_cur.status = 'scheduled'                                         THEN 'in_progress'
    -- scheduled included deliberately: recording already-finished work without
    -- inventing a start date. actual_start_date simply stays NULL.
    WHEN p_action = 'pm_mark_completed'
         AND v_cur.status IN ('scheduled','in_progress','delayed','unresponsive') THEN 'completed'
    WHEN p_action = 'pm_reschedule'
         AND v_cur.status IN ('in_progress','delayed','unresponsive')            THEN 'in_progress'
    WHEN p_action = 'pm_cancel'
         AND v_cur.status IN ('scheduled','in_progress','delayed','unresponsive') THEN 'cancelled'

    -- Vendor responses (unresponsive included = a late reply resolving silence)
    WHEN p_action = 'vendor_start_yes'
         AND v_cur.status IN ('scheduled','unresponsive')                        THEN 'in_progress'
    WHEN p_action = 'vendor_start_no'
         AND v_cur.status IN ('scheduled','unresponsive')                        THEN 'delayed'
    WHEN p_action = 'vendor_progress_yes'
         AND v_cur.status IN ('in_progress','unresponsive')                      THEN 'in_progress'
    WHEN p_action = 'vendor_progress_no'
         AND v_cur.status IN ('in_progress','unresponsive')                      THEN 'delayed'
    WHEN p_action = 'vendor_completion_yes'
         AND v_cur.status IN ('in_progress','unresponsive')                      THEN 'completed'
    WHEN p_action = 'vendor_completion_no'
         AND v_cur.status IN ('in_progress','unresponsive')                      THEN 'delayed'

    -- Scheduler --------------------------------------------------------------
    WHEN p_action = 'system_no_response'
         AND v_cur.status IN ('scheduled','in_progress')                         THEN 'unresponsive'

    ELSE NULL
  END;

  IF v_target IS NULL THEN
    RAISE EXCEPTION 'Action "%" is not allowed on a milestone in status "%" (milestone %)',
      p_action, v_cur.status, p_milestone_id
      USING ERRCODE = 'PT409';
  END IF;

  -- 3. trigger_type and actor are implied by the action; no caller may disagree.
  v_trigger_type := CASE
    WHEN p_action LIKE 'pm\_%'     THEN 'pm_action'
    WHEN p_action LIKE 'vendor\_%' THEN 'vendor_response'
    ELSE 'system_no_response'
  END;

  IF v_trigger_type = 'pm_action' AND p_actor_user_id IS NULL THEN
    RAISE EXCEPTION 'p_actor_user_id is required for action %', p_action USING ERRCODE = 'PT422';
  END IF;
  IF v_trigger_type = 'vendor_response' AND p_actor_vendor_contact_id IS NULL THEN
    RAISE EXCEPTION 'p_actor_vendor_contact_id is required for action %', p_action USING ERRCODE = 'PT422';
  END IF;

  -- 4. Action-specific date guards.
  IF v_is_resched THEN
    IF p_new_end_date IS NULL THEN
      RAISE EXCEPTION 'p_new_end_date is required for pm_reschedule' USING ERRCODE = 'PT422';
    END IF;
    IF p_new_end_date < v_cur.start_date THEN
      RAISE EXCEPTION 'New end date (%) precedes start date (%)',
        p_new_end_date, v_cur.start_date USING ERRCODE = 'PT422';
    END IF;
  ELSIF p_new_end_date IS NOT NULL THEN
    RAISE EXCEPTION 'p_new_end_date is only valid for pm_reschedule (got action %)', p_action
      USING ERRCODE = 'PT422';
  END IF;

  v_eff_start := COALESCE(p_actual_start_date, v_cur.actual_start_date);
  IF p_actual_end_date IS NOT NULL
     AND v_eff_start IS NOT NULL
     AND p_actual_end_date < v_eff_start THEN
    RAISE EXCEPTION 'actual_end_date (%) precedes actual_start_date (%)',
      p_actual_end_date, v_eff_start USING ERRCODE = 'PT422';
  END IF;

  -- 5. Apply. Only a reschedule bumps the cycle.
  v_new_cycle := v_cur.cycle_number + (CASE WHEN v_is_resched THEN 1 ELSE 0 END);

  -- Identify this txn as the authoritative date writer for trg_milestones_guard_dates.
  PERFORM set_config('app.milestone_transition', 'on', TRUE);

  UPDATE milestones
     SET status            = v_target,
         cycle_number      = v_new_cycle,
         end_date          = COALESCE(p_new_end_date,      end_date),
         actual_start_date = COALESCE(p_actual_start_date, actual_start_date),
         actual_end_date   = COALESCE(p_actual_end_date,   actual_end_date)
   WHERE id = p_milestone_id
   RETURNING * INTO v_result;
  -- baseline_end_date is deliberately untouched: a reschedule moves the working
  -- plan, the original commitment stands, and that gap IS the drift.

  PERFORM set_config('app.milestone_transition', 'off', TRUE);

  -- 6. One immutable ledger row.
  INSERT INTO milestone_events (
    milestone_id, from_status, to_status, trigger_type,
    actor_user_id, actor_vendor_contact_id,
    milestone_response_id, milestone_alert_id,
    cycle_number, working_end_date, note
  ) VALUES (
    p_milestone_id, v_cur.status, v_target, v_trigger_type,
    p_actor_user_id, p_actor_vendor_contact_id,
    p_milestone_response_id, p_milestone_alert_id,
    v_new_cycle, v_result.end_date, p_note
  );

  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION transition_milestone(UUID, UUID, TEXT, UUID, UUID, UUID, UUID, DATE, DATE, DATE, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION transition_milestone(UUID, UUID, TEXT, UUID, UUID, UUID, UUID, DATE, DATE, DATE, TEXT) TO service_role;


-- 7.5  fn_record_milestone_response: atomic vendor check-in recorder
-- ----------------------------------------------------------------------------
-- Records a milestone_responses row, runs transition_milestone(), and spends the
-- token in ONE transaction. The response INSERT runs first, so
-- UNIQUE(milestone_alert_id) is the first-response-wins gate; a transition PT409
-- (illegal action / milestone moved terminal) propagates and rolls the response
-- INSERT back, so there is never an orphan response without an event. Vendor
-- identity (p_vendor_contact_id) comes from the vendor token only.
-- p_today is the organization-timezone "today", computed by the backend
-- (see fn_org_today).

CREATE OR REPLACE FUNCTION fn_record_milestone_response(
  p_organization_id     UUID,
  p_milestone_alert_id  UUID,
  p_response_value      TEXT,            -- 'yes' | 'no'
  p_vendor_contact_id   UUID,
  p_today               DATE
)
RETURNS TABLE (
  outcome           TEXT,               -- 'recorded' | 'already_answered'
  recorded_value    TEXT,
  recorded_at       TIMESTAMPTZ,
  milestone_status  TEXT
) AS $$
DECLARE
  v_alert        milestone_alerts;
  v_ms           milestones;
  v_action       TEXT;
  v_resp_type    TEXT;
  v_resp_id      UUID;
  v_existing     milestone_responses;
  v_status       TEXT;
  v_actual_start DATE;
  v_actual_end   DATE;
BEGIN
  PERFORM fn_assert_in_org('milestone_alerts', p_milestone_alert_id, p_organization_id);
  PERFORM fn_assert_in_org('vendor_contacts',  p_vendor_contact_id,  p_organization_id);

  IF p_response_value NOT IN ('yes', 'no') THEN
    RAISE EXCEPTION 'Invalid response value: %', p_response_value USING ERRCODE = 'PT422';
  END IF;

  -- Lock the alert; concurrent clicks serialize here and at the response UNIQUE.
  SELECT * INTO v_alert FROM milestone_alerts WHERE id = p_milestone_alert_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone alert % not found', p_milestone_alert_id USING ERRCODE = 'PT404';
  END IF;

  SELECT * INTO v_ms FROM milestones WHERE id = v_alert.milestone_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Milestone % not found', v_alert.milestone_id USING ERRCODE = 'PT404';
  END IF;

  -- Cycle staleness: a reschedule bumped the cycle and stranded this link.
  IF v_alert.cycle_number IS DISTINCT FROM v_ms.cycle_number THEN
    RAISE EXCEPTION 'Check-in is stale (alert cycle % <> milestone cycle %)',
      v_alert.cycle_number, v_ms.cycle_number USING ERRCODE = 'PT409';
  END IF;

  -- Derive action + response_type from the alert kind x value.
  v_action := CASE v_alert.alert_type
    WHEN 'start_check'      THEN 'vendor_start_'      || p_response_value
    WHEN 'progress_check'   THEN 'vendor_progress_'   || p_response_value
    WHEN 'completion_check' THEN 'vendor_completion_' || p_response_value
    ELSE NULL
  END;
  IF v_action IS NULL THEN
    RAISE EXCEPTION 'Alert type % is not a vendor check-in', v_alert.alert_type USING ERRCODE = 'PT422';
  END IF;
  v_resp_type := CASE v_alert.alert_type
    WHEN 'start_check'      THEN 'start_confirmation'
    WHEN 'progress_check'   THEN 'progress_check'
    WHEN 'completion_check' THEN 'completion_confirmation'
  END;

  -- Actual dates set only on affirmative start / completion (never on 'no').
  v_actual_start := CASE WHEN v_action = 'vendor_start_yes'      THEN p_today ELSE NULL END;
  v_actual_end   := CASE WHEN v_action = 'vendor_completion_yes' THEN p_today ELSE NULL END;

  -- Record the answer. UNIQUE(milestone_alert_id) = first-response-wins.
  BEGIN
    INSERT INTO milestone_responses (
      milestone_id, response_type, response_value, milestone_alert_id, vendor_contact_id
    ) VALUES (
      v_alert.milestone_id, v_resp_type, p_response_value, p_milestone_alert_id, p_vendor_contact_id
    )
    RETURNING id INTO v_resp_id;
  EXCEPTION WHEN unique_violation THEN
    SELECT * INTO v_existing
      FROM milestone_responses WHERE milestone_alert_id = p_milestone_alert_id;
    SELECT status INTO v_status FROM milestones WHERE id = v_alert.milestone_id;
    outcome          := 'already_answered';
    recorded_value   := v_existing.response_value;
    recorded_at      := v_existing.responded_at;
    milestone_status := v_status;
    RETURN NEXT;
    RETURN;
  END;

  -- Authoritative state change (owns legality + ledger). A PT409 rolls back the
  -- response INSERT above.
  PERFORM transition_milestone(
    p_organization_id         => p_organization_id,
    p_milestone_id            => v_alert.milestone_id,
    p_action                  => v_action,
    p_actor_user_id           => NULL,
    p_actor_vendor_contact_id => p_vendor_contact_id,
    p_milestone_response_id   => v_resp_id,
    p_milestone_alert_id      => p_milestone_alert_id,
    p_actual_start_date       => v_actual_start,
    p_actual_end_date         => v_actual_end,
    p_new_end_date            => NULL,
    p_note                    => 'Vendor answered ' || p_response_value || ' via check-in link'
  );

  UPDATE milestone_checkin_tokens
     SET is_used = TRUE, used_at = NOW()
   WHERE milestone_alert_id = p_milestone_alert_id;

  SELECT status INTO v_status FROM milestones WHERE id = v_alert.milestone_id;
  SELECT mr.responded_at INTO recorded_at
    FROM milestone_responses mr WHERE mr.id = v_resp_id;
  outcome          := 'recorded';
  recorded_value   := p_response_value;
  milestone_status := v_status;
  RETURN NEXT;
  RETURN;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_record_milestone_response(UUID, UUID, TEXT, UUID, DATE) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_record_milestone_response(UUID, UUID, TEXT, UUID, DATE) TO service_role;


-- 7.6  fn_mark_contract_complete: gated cross-row transition
-- ----------------------------------------------------------------------------
-- Only when every milestone on the contract is done. Row-locked and re-checked
-- inside the lock to close the TOCTOU window (a milestone reopening, or a new one
-- inserted, between check and write).

CREATE OR REPLACE FUNCTION fn_mark_contract_complete(
  p_organization_id UUID,
  p_contract_id     UUID
)
RETURNS SETOF contracts AS $$
DECLARE
  v_cur     contracts;
  v_open    INTEGER;
  v_result  contracts;
BEGIN
  PERFORM fn_assert_in_org('contracts', p_contract_id, p_organization_id);

  SELECT * INTO v_cur FROM contracts WHERE id = p_contract_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract % not found', p_contract_id USING ERRCODE = 'PT404';
  END IF;

  IF v_cur.status = 'completed' THEN
    RAISE EXCEPTION 'Contract is already complete' USING ERRCODE = 'PT409';
  END IF;
  IF v_cur.status = 'terminated' THEN
    RAISE EXCEPTION 'A terminated contract cannot be completed' USING ERRCODE = 'PT409';
  END IF;

  SELECT COUNT(*) INTO v_open
    FROM milestones
   WHERE contract_id = p_contract_id
     AND status NOT IN ('completed','cancelled');

  IF v_open > 0 THEN
    RAISE EXCEPTION 'Contract has % milestone(s) still open; complete or cancel them first', v_open
      USING ERRCODE = 'PT409';
  END IF;

  UPDATE contracts SET status = 'completed'
   WHERE id = p_contract_id
   RETURNING * INTO v_result;

  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL   ON FUNCTION fn_mark_contract_complete(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_mark_contract_complete(UUID, UUID) TO service_role;


-- 7.7  fn_create_holiday_range: insert a multi-day shutdown atomically
-- ----------------------------------------------------------------------------
-- CHANGED FROM THE SINGLE-TENANT VERSION: takes p_organization_id as its first
-- argument, because holidays are per organization.
--
-- The obvious implementation, one multi-row INSERT, is quietly wrong. A multi-row
-- INSERT is ONE SQL command, and Postgres does not increment the command counter
-- between its rows, so a BEFORE ... FOR EACH ROW trigger cannot see the siblings
-- inserted alongside it. fn_holidays_guardrails would evaluate every row against
-- the pre-batch state: the 25/year cap would count as if none of the batch
-- existed, and the 14-consecutive walk would never see the run the batch itself
-- creates. Looping row-by-row fixes it: each INSERT is its own command, so row N's
-- trigger sees rows 1..N-1. One implicit transaction, so any rejection rolls the
-- whole range back; there is no partial import to clean up.

CREATE OR REPLACE FUNCTION fn_create_holiday_range(
  p_organization_id UUID,
  p_start           DATE,
  p_end             DATE,
  p_name            TEXT,
  p_created_by      UUID
)
RETURNS SETOF holidays AS $$
DECLARE
  v_cursor DATE    := p_start;
  v_row    holidays;
  v_count  INTEGER := 0;
BEGIN
  IF p_organization_id IS NULL THEN
    RAISE EXCEPTION 'A holiday range needs an organization.' USING ERRCODE = 'PT422';
  END IF;

  IF p_start IS NULL OR p_end IS NULL THEN
    RAISE EXCEPTION 'A holiday range needs both a start and an end date.'
      USING ERRCODE = 'PT422';
  END IF;

  IF p_end < p_start THEN
    RAISE EXCEPTION 'The end date (%) cannot be before the start date (%).', p_end, p_start
      USING ERRCODE = 'PT422';
  END IF;

  -- Sanity ceiling only. The 14-consecutive guardrail is the real limit; this
  -- exists so a fat-fingered decade-long range fails immediately.
  IF (p_end - p_start) > 30 THEN
    RAISE EXCEPTION 'A holiday range cannot span more than 31 days (got % days).',
      (p_end - p_start) + 1 USING ERRCODE = 'PT422';
  END IF;

  IF btrim(COALESCE(p_name, '')) = '' THEN
    RAISE EXCEPTION 'A holiday needs a name.' USING ERRCODE = 'PT422';
  END IF;

  WHILE v_cursor <= p_end LOOP
    -- Weekends are skipped SILENTLY rather than rejected: they are already
    -- non-working days, and storing them would inflate the contiguous-run count
    -- against its own cap.
    IF EXTRACT(DOW FROM v_cursor) NOT IN (0, 6) THEN

      -- Named up front so the admin gets the offending DATE rather than a raw
      -- index error.
      IF EXISTS (
        SELECT 1 FROM holidays
         WHERE organization_id = p_organization_id AND holiday_date = v_cursor
      ) THEN
        RAISE EXCEPTION '% is already marked as a holiday. Remove it first, or pick a range that does not include it.',
          v_cursor USING ERRCODE = 'PT409';
      END IF;

      -- One statement per row: the guardrail trigger fires here and sees every
      -- row inserted above it.
      INSERT INTO holidays (organization_id, holiday_date, name, source, created_by)
      VALUES (p_organization_id, v_cursor, btrim(p_name), 'manual', p_created_by)
      RETURNING * INTO v_row;

      RETURN NEXT v_row;
      v_count := v_count + 1;
    END IF;

    v_cursor := v_cursor + 1;
  END LOOP;

  IF v_count = 0 THEN
    RAISE EXCEPTION 'That range contains only weekends, which are already non-working days.'
      USING ERRCODE = 'PT422';
  END IF;

  RETURN;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION fn_create_holiday_range(UUID, DATE, DATE, TEXT, UUID) IS
  'Insert every weekday in [p_start, p_end] as one manual holiday for the organization, atomically. Loops row-by-row so the BEFORE-ROW guardrail trigger sees earlier rows of the same call. Weekends are skipped silently. Any guardrail rejection rolls the entire range back.';

REVOKE ALL   ON FUNCTION fn_create_holiday_range(UUID, DATE, DATE, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_create_holiday_range(UUID, DATE, DATE, TEXT, UUID) TO service_role;


-- ============================================================================
-- SECTION 8: VIEWS (read surfaces)
-- ============================================================================
-- All views use security_invoker = true, so the CALLER's RLS applies (a view
-- without it silently bypasses RLS; requires PG15+, which Supabase runs). Each
-- view exposes organization_id so the backend can filter explicitly when it
-- reads them with the service role.
-- ============================================================================

-- v_milestone_overview: one denormalized read surface for every cross-project
-- milestone view (dashboard attention card, /milestones list, project timeline).
-- "Today" and the paused-since day count use the ORGANIZATION's timezone.
CREATE OR REPLACE VIEW v_milestone_overview
WITH (security_invoker = true) AS
SELECT
    m.organization_id,
    m.id                    AS milestone_id,
    m.name                  AS milestone_name,
    m.status,
    m.cycle_number,
    m.sort_order,

    -- Dates: working plan, frozen commitment, and what actually happened.
    m.start_date,
    m.end_date,
    m.baseline_end_date,
    m.actual_start_date,
    m.actual_end_date,

    -- Drift: the end date moved from what the vendor originally committed to.
    (m.end_date IS DISTINCT FROM m.baseline_end_date)          AS end_date_moved,

    -- Late by the honest measure: against the BASELINE, never the rescheduled end.
    CASE
      WHEN m.actual_end_date IS NOT NULL
        THEN GREATEST(0, m.actual_end_date - m.baseline_end_date)
    END                                                        AS days_late,

    -- Live and past its committed finish, but not yet done.
    (m.status IN ('scheduled','in_progress','delayed','unresponsive')
       AND m.end_date < fn_org_today(m.organization_id))       AS is_overdue,

    -- HOW LONG HAS THIS BEEN STUCK ON A HUMAN.
    -- delayed/unresponsive PAUSE the check-in cycle: the system stops chasing the
    -- vendor and waits for a PM. A milestone paused three weeks ago that nobody
    -- touched is a fire; one paused yesterday is fine.
    p.paused_since,
    CASE
      WHEN m.status IN ('delayed','unresponsive') AND p.paused_since IS NOT NULL
        THEN fn_org_today(m.organization_id)
             - (p.paused_since AT TIME ZONE o.timezone)::date
    END                                                        AS days_paused,

    -- Context needed to render a row AND to build the detail link, which requires
    -- all three of project_id / task_id / milestone_id.
    t.id                    AS task_id,
    t.name                  AS task_name,
    pr.id                   AS project_id,
    pr.name                 AS project_name,

    c.id                    AS contract_id,
    v.id                    AS vendor_id,
    v.company_name          AS vendor_company_name,

    m.created_by,
    u.full_name             AS created_by_name,

    m.notes,
    m.created_at,
    m.updated_at

FROM milestones m
JOIN organizations o ON o.id  = m.organization_id
JOIN tasks     t  ON t.id  = m.task_id
JOIN projects  pr ON pr.id = t.project_id
JOIN contracts c  ON c.id  = m.contract_id
JOIN vendors   v  ON v.id  = c.vendor_id
LEFT JOIN users u ON u.id  = m.created_by

-- The most recent transition INTO a paused state. LATERAL keeps this one indexed
-- lookup per milestone instead of a scan.
LEFT JOIN LATERAL (
    SELECT e.created_at AS paused_since
      FROM milestone_events e
     WHERE e.milestone_id = m.id
       AND e.to_status IN ('delayed','unresponsive')
     ORDER BY e.created_at DESC
     LIMIT 1
) p ON TRUE

WHERE t.deleted_at  IS NULL
  AND pr.deleted_at IS NULL
  AND v.deleted_at  IS NULL;

COMMENT ON VIEW v_milestone_overview IS
  'Cross-project milestone read surface: milestone + task + project + vendor + creator, plus days_paused (how long a delayed/unresponsive milestone has been stalled awaiting a PM), is_overdue, and baseline drift, computed in the organization''s timezone. Serves the dashboard attention card, the /milestones list, and the project timeline tab. security_invoker = true so caller RLS applies.';

REVOKE ALL ON v_milestone_overview FROM PUBLIC, anon;
GRANT SELECT ON v_milestone_overview TO authenticated, service_role;


-- v_vendor_performance: per-vendor flat average rating and 0-100 performance_score
-- (avg/5*100, so a poorly-rated vendor floors at 20, not 0). Flat mean is
-- deliberate: predictable and human-reproducible. Vendors with no reviews are
-- ABSENT -> the scorer uses a neutral fallback (a new vendor is not penalised for
-- having no history).
CREATE OR REPLACE VIEW v_vendor_performance
WITH (security_invoker = true) AS
SELECT
    organization_id,
    vendor_id,
    COUNT(*)                                  AS review_count,
    ROUND(AVG(rating)::numeric, 2)            AS avg_rating,
    ROUND(AVG(rating)::numeric / 5 * 100, 2)  AS performance_score   -- 0-100
FROM vendor_performance_reviews
GROUP BY organization_id, vendor_id;

COMMENT ON VIEW v_vendor_performance IS
  'Per-vendor flat average rating and 0-100 performance_score (avg_rating/5*100). Feeds the performance scoring dimension. Vendors with no reviews are absent -> scorer uses the neutral fallback. security_invoker = true.';

REVOKE ALL ON v_vendor_performance FROM PUBLIC, anon;
GRANT SELECT ON v_vendor_performance TO authenticated, service_role;


-- v_vendor_email_log: attributes every outbound email to the vendor that got it.
--
-- WHY A VIEW: email_log has no vendor_id. It is polymorphic (reference_type +
-- reference_id), and five different flows each pin reference_id to a different
-- table. Resolving that in application code meant fetching every invitation id for
-- a vendor, running one unbounded query per reference_type with a giant IN (...),
-- then deduping and sorting in memory. That shape cannot be paginated and silently
-- truncated at the API's row ceiling. Here the union, the attribution, and the
-- ordering all happen in Postgres.
--
-- WHY TOP-LEVEL UNION ALL, NOT A LATERAL OVER email_log: qualifiers push down into
-- UNION ALL branches, so `WHERE vendor_id = X` filters bid_invitations on its
-- indexed vendor_id and probes email_log through idx_email_log_reference.
--
-- NO DEDUPE NEEDED: a row carries exactly one (reference_type, reference_id) pair,
-- so it can satisfy exactly one branch.
--
-- recipient_type = 'vendor_contact' on every branch: milestone emails go to BOTH
-- vendors (check-ins) and PMs (no-response alerts); only the former is
-- correspondence with the vendor.
--
-- bid_invitation_id / bid_package_id are NULL on the award and milestone branches.
--
-- NOT COVERED: decline notifications (email_type 'decline_notification') pin
-- reference_id to the BID PACKAGE, not the invitation, so nothing but the recipient
-- address identifies the vendor. They are absent here rather than attributed by a
-- fragile email match.
--
-- organization_id is taken from email_log itself (a ROOT table).

CREATE OR REPLACE VIEW v_vendor_email_log
WITH (security_invoker = true) AS

-- 1. Straight off the invitation: the initial invite and every reminder.
SELECT
    el.id, el.organization_id, el.recipient_email, el.recipient_type, el.email_type, el.subject,
    el.status, el.sent_at, el.opened_at, el.clicked_at, el.error_message,
    el.retry_count, el.created_at, el.reference_type, el.reference_id,
    bi.vendor_id,
    bi.id             AS bid_invitation_id,
    bi.bid_package_id
  FROM bid_invitations bi
  JOIN email_log el
    ON el.reference_type = 'bid_invitations'
   AND el.reference_id   = bi.id
 WHERE el.recipient_type = 'vendor_contact'

UNION ALL

-- 2. Revision requests -> the invitation they were raised against.
SELECT
    el.id, el.organization_id, el.recipient_email, el.recipient_type, el.email_type, el.subject,
    el.status, el.sent_at, el.opened_at, el.clicked_at, el.error_message,
    el.retry_count, el.created_at, el.reference_type, el.reference_id,
    bi.vendor_id, bi.id, bi.bid_package_id
  FROM bid_revision_requests rr
  JOIN bid_invitations bi ON bi.id = rr.bid_invitation_id
  JOIN email_log el
    ON el.reference_type = 'bid_revision_requests'
   AND el.reference_id   = rr.id
 WHERE el.recipient_type = 'vendor_contact'

UNION ALL

-- 3. Submission and revision receipts -> the invitation they were filed under.
SELECT
    el.id, el.organization_id, el.recipient_email, el.recipient_type, el.email_type, el.subject,
    el.status, el.sent_at, el.opened_at, el.clicked_at, el.error_message,
    el.retry_count, el.created_at, el.reference_type, el.reference_id,
    bi.vendor_id, bi.id, bi.bid_package_id
  FROM bid_submissions bs
  JOIN bid_invitations bi ON bi.id = bs.bid_invitation_id
  JOIN email_log el
    ON el.reference_type = 'bid_submissions'
   AND el.reference_id   = bs.id
 WHERE el.recipient_type = 'vendor_contact'

UNION ALL

-- 4. Award notifications. The award names the vendor directly.
SELECT
    el.id, el.organization_id, el.recipient_email, el.recipient_type, el.email_type, el.subject,
    el.status, el.sent_at, el.opened_at, el.clicked_at, el.error_message,
    el.retry_count, el.created_at, el.reference_type, el.reference_id,
    a.vendor_id, NULL::uuid, NULL::uuid
  FROM awards a
  JOIN email_log el
    ON el.reference_type = 'awards'
   AND el.reference_id   = a.id
 WHERE el.recipient_type = 'vendor_contact'

UNION ALL

-- 5. Milestone check-ins -> the vendor holding the contract.
SELECT
    el.id, el.organization_id, el.recipient_email, el.recipient_type, el.email_type, el.subject,
    el.status, el.sent_at, el.opened_at, el.clicked_at, el.error_message,
    el.retry_count, el.created_at, el.reference_type, el.reference_id,
    c.vendor_id, NULL::uuid, NULL::uuid
  FROM milestones m
  JOIN contracts c ON c.id = m.contract_id
  JOIN email_log el
    ON el.reference_type = 'milestones'
   AND el.reference_id   = m.id
 WHERE el.recipient_type = 'vendor_contact';

COMMENT ON VIEW v_vendor_email_log IS
  'Every outbound email attributed to the vendor that received it, resolving email_log''s polymorphic reference across five flows: bid_invitations, bid_revision_requests, bid_submissions, awards, and milestones. Carries bid_invitation_id / bid_package_id for the three invitation-linked flows (NULL on award and milestone rows). Vendor-directed only (recipient_type = vendor_contact). Order by created_at DESC, id DESC: the id tiebreaker keeps offset pagination stable when a bulk send gives many rows the same created_at. security_invoker = true so caller RLS applies.';

REVOKE ALL ON v_vendor_email_log FROM PUBLIC, anon;
GRANT SELECT ON v_vendor_email_log TO authenticated, service_role;


-- ============================================================================
-- SECTION 9: ROW-LEVEL SECURITY
-- ============================================================================
-- Rule for every organization-owned table: a row is READABLE only by a signed-in,
-- active user with an ACTIVE membership in the row's organization (and only while
-- the organization is active). Clients have NO write access at all: every write goes
-- through the backend (service_role), so business rules, validation and the RPCs
-- cannot be bypassed from the browser. (notifications: a user may mark their own
-- as read, nothing else.)
--
-- service_role has BYPASSRLS: the backend must scope every query and write to the
-- caller's organization itself. Vendors are not database users at all: they reach
-- the system only through the backend, which derives the organization from the
-- invitation behind their magic link.
--
-- FORCE ROW LEVEL SECURITY is intentionally NOT used: the SECURITY DEFINER trigger
-- functions are owned by a role with BYPASSRLS (Supabase `postgres`) and must keep
-- reading parent rows and writing organization_counters.
-- ============================================================================

-- 9.1  Organization-owned tables: SELECT only
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    -- vendors
    'vendors','vendor_contacts','vendor_trades','vendor_documents','vendor_flags',
    'vendor_performance_reviews',
    -- projects & tasks
    'projects','project_documents','tasks',
    -- bid lifecycle
    'bid_templates','bid_template_items','bid_packages','bid_package_documents',
    'bid_invitations','bid_submissions','bid_line_items','bid_attachments',
    'bid_scores','bid_revision_requests','magic_link_tokens',
    -- award & contract
    'awards','contracts','docusign_envelopes',
    -- milestones
    'milestones','milestone_alerts','milestone_responses','milestone_events',
    'milestone_checkin_tokens',
    -- communication & configuration
    'email_log','holidays','contract_signers'
  ] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format(
      'CREATE POLICY org_read ON %I
         FOR SELECT TO authenticated
         USING (organization_id IN (SELECT fn_user_org_ids()))', t);
  END LOOP;
END $$;

-- notifications are personal: a user reads, and may mark as read, only their own.
ALTER TABLE notifications ENABLE ROW LEVEL SECURITY;
CREATE POLICY notif_read_own ON notifications
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT fn_user_org_ids()) AND user_id = auth.uid());
CREATE POLICY notif_mark_read ON notifications
  FOR UPDATE TO authenticated
  USING      (organization_id IN (SELECT fn_user_org_ids()) AND user_id = auth.uid())
  WITH CHECK (organization_id IN (SELECT fn_user_org_ids()) AND user_id = auth.uid());

-- invitations are visible to the organization's admins only.
ALTER TABLE organization_invitations ENABLE ROW LEVEL SECURITY;
CREATE POLICY invitations_admin_read ON organization_invitations
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT fn_user_admin_org_ids()));


-- 9.1b  Privileges: strip every client write, and hide secrets
-- RLS decides WHICH rows; these grants decide WHAT a client may do at all.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON ALL TABLES IN SCHEMA public FROM authenticated;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLES FROM authenticated;

-- The one permitted client write: marking one's own notifications as read.
GRANT UPDATE (is_read) ON notifications TO authenticated;

-- Token hashes (and vendor IPs) are never readable by clients. Column-level SELECT
-- replaces the table-level grant, so `select *` on these tables is intentionally denied.
REVOKE SELECT ON magic_link_tokens, milestone_checkin_tokens, organization_invitations FROM authenticated;
GRANT SELECT (id, organization_id, bid_invitation_id, vendor_id, expires_at, used_at,
              is_used, revoked_at, revoked_by, bid_revision_request_id, created_at)
  ON magic_link_tokens TO authenticated;
GRANT SELECT (id, organization_id, milestone_alert_id, milestone_id, vendor_contact_id,
              cycle_number, expires_at, used_at, is_used, revoked_at, created_at)
  ON milestone_checkin_tokens TO authenticated;
GRANT SELECT (id, organization_id, email, role, status, invited_by, expires_at,
              accepted_by, accepted_at, created_at, updated_at)
  ON organization_invitations TO authenticated;


-- 9.2  Tenancy tables
ALTER TABLE organizations ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_member_read ON organizations
  FOR SELECT TO authenticated
  USING (id IN (SELECT fn_user_org_ids()));

ALTER TABLE memberships ENABLE ROW LEVEL SECURITY;
CREATE POLICY membership_read ON memberships
  FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR organization_id IN (SELECT fn_user_admin_org_ids()));

-- No client policies on organization_counters: written only by SECURITY DEFINER functions.
ALTER TABLE organization_counters ENABLE ROW LEVEL SECURITY;


-- 9.3  Global tables
ALTER TABLE users ENABLE ROW LEVEL SECURITY;
CREATE POLICY user_read_self_and_coworkers ON users
  FOR SELECT TO authenticated
  USING (id = auth.uid() OR id IN (SELECT fn_coworker_user_ids()));

ALTER TABLE trades ENABLE ROW LEVEL SECURITY;
CREATE POLICY trades_read_all ON trades
  FOR SELECT TO authenticated
  USING (TRUE);

-- Writes to memberships, organizations, users and trades go through the backend
-- (service_role): there are deliberately no INSERT/UPDATE/DELETE policies for
-- authenticated on them. If your frontend currently writes to users or trades
-- directly, add targeted policies here before cutover.


-- 9.4  Anonymous access: none. Vendors never use the anon role directly.
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM anon;
REVOKE ALL ON organization_counters FROM authenticated;


-- ============================================================================
-- SECTION 10: v4.2 ADDITIONS (financial arm, organization settings, billing)
-- (v4.2 content; Section 11 below hardens it.)
-- ============================================================================

-- ============================================================================
-- 1. ORGANIZATION SETTINGS  (one row per organization)
-- ============================================================================
CREATE TABLE organization_settings (
  organization_id         UUID          PRIMARY KEY REFERENCES organizations(id) ON DELETE CASCADE,
  currency                CHAR(3)       NOT NULL DEFAULT 'USD' CHECK (currency ~ '^[A-Z]{3}$'),
  default_tax_rate        NUMERIC(5,2)  NOT NULL DEFAULT 0  CHECK (default_tax_rate        BETWEEN 0 AND 100),
  default_retention_rate  NUMERIC(5,2)  NOT NULL DEFAULT 10 CHECK (default_retention_rate  BETWEEN 0 AND 100),
  payment_terms_days      INTEGER       NOT NULL DEFAULT 30 CHECK (payment_terms_days BETWEEN 0 AND 365),
  approval_tiers          JSONB         NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(approval_tiers) = 'array'),
  reminder_days_before    INTEGER[]     NOT NULL DEFAULT '{5,2,1}',
  scoring_weights         JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(scoring_weights) = 'object'),
  updated_by              UUID          REFERENCES users(id) ON DELETE SET NULL,
  created_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  organization_settings                IS 'Per-organization configuration. One row per organization, created by trigger. Written only by the backend.';
COMMENT ON COLUMN organization_settings.currency       IS 'ISO 4217 code. One currency per organization; all DECIMAL(15,2) money columns are in this currency.';
COMMENT ON COLUMN organization_settings.approval_tiers IS 'Amount-based approval ladder, e.g. [{"up_to":50000,"approver_role":"project_manager"},{"up_to":null,"approver_role":"admin"}]. Empty array = no tiering. Interpreted by the backend.';
COMMENT ON COLUMN organization_settings.reminder_days_before IS 'Days before a bid deadline on which reminder emails are sent. Used by the reminder job.';
COMMENT ON COLUMN organization_settings.scoring_weights IS 'Bid scoring weights, e.g. {"price":35,"technical":20,...}. Empty object = application defaults.';

CREATE OR REPLACE FUNCTION fn_create_org_settings()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO organization_settings (organization_id) VALUES (NEW.id)
  ON CONFLICT (organization_id) DO NOTHING;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public;

CREATE TRIGGER trg_organizations_create_settings
  AFTER INSERT ON organizations
  FOR EACH ROW EXECUTE FUNCTION fn_create_org_settings();

-- Existing organizations get their settings row now.
INSERT INTO organization_settings (organization_id)
SELECT id FROM organizations
ON CONFLICT (organization_id) DO NOTHING;


-- ============================================================================
-- 2. INVOICES  (CHILD of contracts)
-- ============================================================================
CREATE TABLE invoices (
  id                        UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id           UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id               UUID          NOT NULL REFERENCES contracts(id)     ON DELETE RESTRICT,
  milestone_id              UUID          REFERENCES milestones(id)             ON DELETE RESTRICT,
  vendor_id                 UUID          NOT NULL REFERENCES vendors(id)       ON DELETE RESTRICT,
  submitted_by_contact_id   UUID          REFERENCES vendor_contacts(id)        ON DELETE SET NULL,
  invoice_type              VARCHAR(20)   NOT NULL DEFAULT 'progress'
                                          CHECK (invoice_type IN ('progress', 'final', 'retention_release')),
  invoice_number            VARCHAR(100)  NOT NULL CHECK (btrim(invoice_number) <> ''),
  invoice_date              DATE          NOT NULL,
  due_date                  DATE,
  gross_amount              DECIMAL(15,2) NOT NULL CHECK (gross_amount >= 0),
  retention_amount          DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (retention_amount >= 0),
  tax_amount                DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  payable_amount            DECIMAL(15,2) NOT NULL CHECK (payable_amount >= 0),
  approved_payable_amount   DECIMAL(15,2) CHECK (approved_payable_amount >= 0),
  status                    VARCHAR(25)   NOT NULL DEFAULT 'submitted'
                                          CHECK (status IN ('submitted', 'pm_approved', 'cost_approved',
                                                            'approved_for_payment', 'partially_paid', 'paid',
                                                            'rejected', 'revision_requested', 'on_hold', 'cancelled')),
  invoice_file_path         TEXT,
  lien_waiver_path          TEXT,
  bank_account_masked       VARCHAR(50),
  notes                     TEXT,
  submitted_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  paid_at                   TIMESTAMPTZ,
  created_at                TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at                TIMESTAMPTZ,

  CONSTRAINT chk_invoices_payable
    CHECK (payable_amount = gross_amount - retention_amount + tax_amount),
  CONSTRAINT chk_invoices_milestone_required
    CHECK (invoice_type = 'retention_release' OR milestone_id IS NOT NULL),
  CONSTRAINT chk_invoices_release_no_retention
    CHECK (invoice_type <> 'retention_release' OR retention_amount = 0),
  CONSTRAINT chk_invoices_approved_within_payable
    CHECK (approved_payable_amount IS NULL OR approved_payable_amount <= payable_amount),
  CONSTRAINT chk_invoices_approved_amount_set
    CHECK (status NOT IN ('approved_for_payment', 'partially_paid', 'paid')
           OR approved_payable_amount IS NOT NULL)
);

COMMENT ON TABLE  invoices                         IS 'Vendor invoice against a contract. Created by the backend when a vendor submits a payment application for a certified milestone. CHILD of contracts.';
COMMENT ON COLUMN invoices.invoice_type            IS 'progress = milestone work; final = last milestone; retention_release = release of withheld retention (no milestone, gross_amount = amount released).';
COMMENT ON COLUMN invoices.gross_amount            IS 'Certified work amount before retention and tax.';
COMMENT ON COLUMN invoices.payable_amount          IS 'As invoiced: gross - retention + tax (enforced).';
COMMENT ON COLUMN invoices.approved_payable_amount IS 'Amount finance approved to pay; may be lower than payable_amount (partial approval). Required once the invoice is approved_for_payment.';
COMMENT ON COLUMN invoices.vendor_id               IS 'Denormalized for query perf. Enforced = contracts.vendor_id by trigger.';
COMMENT ON COLUMN invoices.bank_account_masked     IS 'Masked reference only (e.g. last four digits). Full bank details never live on the invoice.';
COMMENT ON COLUMN invoices.paid_at                 IS 'Set by trigger when confirmed payments cover approved_payable_amount.';

-- A vendor cannot invoice the same number twice (rejected / cancelled ones are ignored).
CREATE UNIQUE INDEX uq_invoices_vendor_number
  ON invoices (organization_id, vendor_id, lower(invoice_number))
  WHERE status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL;

CREATE INDEX idx_invoices_org_status    ON invoices (organization_id, status) WHERE deleted_at IS NULL;
CREATE INDEX idx_invoices_contract_id   ON invoices (contract_id);
CREATE INDEX idx_invoices_milestone_id  ON invoices (milestone_id) WHERE milestone_id IS NOT NULL;
CREATE INDEX idx_invoices_vendor_id     ON invoices (vendor_id);
CREATE INDEX idx_invoices_payment_queue ON invoices (organization_id, due_date)
  WHERE status IN ('approved_for_payment', 'partially_paid') AND deleted_at IS NULL;


-- ============================================================================
-- 3. INVOICE APPROVALS  (CHILD of invoices, append-only)
-- ============================================================================
CREATE TABLE invoice_approvals (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  invoice_id       UUID          NOT NULL REFERENCES invoices(id)      ON DELETE RESTRICT,
  stage            VARCHAR(20)   NOT NULL CHECK (stage IN ('pm', 'cost_control', 'finance')),
  decision         VARCHAR(25)   NOT NULL
                                 CHECK (decision IN ('approved', 'partial_approved', 'amount_adjusted',
                                                     'rejected', 'revision_requested',
                                                     'clarification_requested', 'on_hold')),
  approved_amount  DECIMAL(15,2) CHECK (approved_amount >= 0),
  notes            TEXT,
  decided_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  decided_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT chk_invoice_approvals_amount
    CHECK (decision NOT IN ('partial_approved', 'amount_adjusted') OR approved_amount IS NOT NULL),
  CONSTRAINT chk_invoice_approvals_reason
    CHECK (decision NOT IN ('rejected', 'revision_requested') OR btrim(COALESCE(notes, '')) <> '')
);

COMMENT ON TABLE  invoice_approvals        IS 'Approval history for an invoice: one row per decision at each stage. Append-only (audit trail shown to finance).';
COMMENT ON COLUMN invoice_approvals.notes  IS 'Required for rejected / revision_requested: the reason is sent to the vendor.';

CREATE INDEX idx_invoice_approvals_invoice ON invoice_approvals (invoice_id, decided_at);
CREATE INDEX idx_invoice_approvals_org     ON invoice_approvals (organization_id);

CREATE OR REPLACE FUNCTION fn_invoice_approvals_append_only()
RETURNS TRIGGER AS $$
BEGIN
  RAISE EXCEPTION 'invoice_approvals is append-only' USING ERRCODE = 'PT409';
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_invoice_approvals_append_only
  BEFORE UPDATE OR DELETE ON invoice_approvals
  FOR EACH ROW EXECUTE FUNCTION fn_invoice_approvals_append_only();


-- ============================================================================
-- 4. PAYMENTS  (CHILD of invoices)
-- ============================================================================
CREATE TABLE payments (
  id                     UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id        UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  invoice_id             UUID          NOT NULL REFERENCES invoices(id)      ON DELETE RESTRICT,
  payment_date           DATE          NOT NULL,
  amount_paid            DECIMAL(15,2) NOT NULL CHECK (amount_paid > 0),
  payment_method         VARCHAR(20)   NOT NULL
                                       CHECK (payment_method IN ('bank_transfer', 'wire', 'ach', 'cheque', 'card', 'cash', 'other')),
  bank_account_used      VARCHAR(100),
  transaction_reference  VARCHAR(255)  NOT NULL CHECK (btrim(transaction_reference) <> ''),
  payment_proof_path     TEXT,
  notes                  TEXT,
  status                 VARCHAR(12)   NOT NULL DEFAULT 'confirmed' CHECK (status IN ('confirmed', 'reversed')),
  reversed_at            TIMESTAMPTZ,
  reversal_reason        TEXT,
  recorded_by            UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at             TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at             TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT chk_payments_reversal
    CHECK (status <> 'reversed' OR (reversed_at IS NOT NULL AND btrim(COALESCE(reversal_reason, '')) <> ''))
);

COMMENT ON TABLE  payments                       IS 'Payment made outside the platform and recorded by finance. transaction_reference and payment_date are required; proof is optional. Core fields are immutable: reverse and re-record instead.';
COMMENT ON COLUMN payments.transaction_reference IS 'Bank reference. Unique per invoice among confirmed payments (duplicate-payment guard).';

CREATE UNIQUE INDEX uq_payments_invoice_reference
  ON payments (invoice_id, lower(transaction_reference))
  WHERE status = 'confirmed';

CREATE INDEX idx_payments_invoice_id ON payments (invoice_id);
CREATE INDEX idx_payments_org_date   ON payments (organization_id, payment_date DESC);


-- ============================================================================
-- 5. PLANS  (GLOBAL)  and  SUBSCRIPTIONS / BILLING EVENTS  (ROOT)
-- ============================================================================
CREATE TABLE plans (
  id                   UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  code                 VARCHAR(30)   NOT NULL UNIQUE CHECK (code ~ '^[a-z0-9_]+$'),
  name                 VARCHAR(100)  NOT NULL,
  price_monthly_cents  INTEGER       CHECK (price_monthly_cents >= 0),
  price_yearly_cents   INTEGER       CHECK (price_yearly_cents  >= 0),
  currency             CHAR(3)       NOT NULL DEFAULT 'USD' CHECK (currency ~ '^[A-Z]{3}$'),
  limits               JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(limits)   = 'object'),
  features             JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(features) = 'object'),
  provider_price_ids   JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(provider_price_ids) = 'object'),
  is_active            BOOLEAN       NOT NULL DEFAULT TRUE,
  sort_order           INTEGER       NOT NULL DEFAULT 0,
  created_at           TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at           TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);

COMMENT ON TABLE  plans          IS 'Subscription plans. GLOBAL (no organization_id), like trades. Edited by the platform operator only.';
COMMENT ON COLUMN plans.limits   IS 'Usage caps: max_members, max_active_projects, max_vendors. A missing or null key means unlimited.';
COMMENT ON COLUMN plans.features IS 'Feature flags, e.g. {"esignature":true,"automated_reminders":true,"ai_review":false,"sso":false}.';
COMMENT ON COLUMN plans.price_monthly_cents IS 'NULL = not set / custom pricing. Set prices before enabling self-serve billing.';
COMMENT ON COLUMN plans.provider_price_ids  IS 'Billing-provider price ids, e.g. {"stripe_monthly":"price_..."}.';

-- PLACEHOLDER limits and flags: confirm with product before launch.
INSERT INTO plans (code, name, limits, features, sort_order) VALUES
  ('core',       'Core',
     '{"max_members":5,"max_active_projects":10,"max_vendors":100}',
     '{"esignature":true,"automated_reminders":false,"ai_review":false,"sso":false}', 1),
  ('pro',        'Pro',
     '{"max_members":25,"max_active_projects":100,"max_vendors":1000}',
     '{"esignature":true,"automated_reminders":true,"ai_review":true,"sso":false}', 2),
  ('enterprise', 'Enterprise',
     '{}',
     '{"esignature":true,"automated_reminders":true,"ai_review":true,"sso":true}', 3);


CREATE TABLE subscriptions (
  id                         UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id            UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  plan_id                    UUID          NOT NULL REFERENCES plans(id)         ON DELETE RESTRICT,
  status                     VARCHAR(20)   NOT NULL DEFAULT 'trialing'
                                           CHECK (status IN ('trialing', 'active', 'past_due', 'paused', 'canceled')),
  billing_interval           VARCHAR(10)   NOT NULL DEFAULT 'monthly'
                                           CHECK (billing_interval IN ('monthly', 'yearly', 'custom')),
  billing_provider           VARCHAR(20)   NOT NULL DEFAULT 'manual'
                                           CHECK (billing_provider IN ('manual', 'stripe', 'paddle')),
  provider_customer_id       VARCHAR(255),
  provider_subscription_id   VARCHAR(255),
  trial_ends_at              TIMESTAMPTZ,
  current_period_start       TIMESTAMPTZ,
  current_period_end         TIMESTAMPTZ,
  cancel_at_period_end       BOOLEAN       NOT NULL DEFAULT FALSE,
  canceled_at                TIMESTAMPTZ,
  created_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT chk_subscriptions_period
    CHECK (current_period_start IS NULL OR current_period_end IS NULL OR current_period_end > current_period_start)
);

COMMENT ON TABLE  subscriptions IS 'Commercial subscription of an organization (ROOT). At most one LIVE subscription per organization; history is kept as canceled rows. Written only by the backend / billing webhooks.';
COMMENT ON COLUMN subscriptions.provider_subscription_id IS 'Provider-issued id. GLOBALLY unique per provider: a webhook looks it up before the organization is known.';

CREATE UNIQUE INDEX uq_subscriptions_one_live
  ON subscriptions (organization_id)
  WHERE status IN ('trialing', 'active', 'past_due', 'paused');

CREATE UNIQUE INDEX uq_subscriptions_provider_sub
  ON subscriptions (billing_provider, provider_subscription_id)
  WHERE provider_subscription_id IS NOT NULL;

CREATE INDEX idx_subscriptions_org     ON subscriptions (organization_id);
CREATE INDEX idx_subscriptions_plan_id ON subscriptions (plan_id);


CREATE TABLE billing_events (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  subscription_id    UUID          REFERENCES subscriptions(id)          ON DELETE SET NULL,
  billing_provider   VARCHAR(20)   NOT NULL CHECK (billing_provider IN ('stripe', 'paddle')),
  provider_event_id  VARCHAR(255)  NOT NULL,
  event_type         VARCHAR(100)  NOT NULL,
  payload            JSONB,
  processed_at       TIMESTAMPTZ,
  created_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_billing_events_provider_event UNIQUE (billing_provider, provider_event_id)
);

COMMENT ON TABLE billing_events IS 'Billing-provider webhook log (ROOT). The unique provider event id makes webhook handling idempotent. Backend only; no client access.';

CREATE INDEX idx_billing_events_org ON billing_events (organization_id, created_at DESC);


-- ============================================================================
-- 6. TENANCY TRIGGERS FOR THE NEW TABLES  (same pattern as Section 6 of v4.1)
-- ============================================================================

-- 6a. Parent-copy: organization_id comes from the parent row.
CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, contract_id ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('contracts', 'contract_id');
CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, invoice_id ON invoice_approvals
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('invoices', 'invoice_id');
CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, invoice_id ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('invoices', 'invoice_id');

-- 6b. Same-organization links.
CREATE TRIGGER trg_01_org_same_vendor_id
  BEFORE INSERT OR UPDATE OF organization_id, vendor_id ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('vendors', 'vendor_id');
CREATE TRIGGER trg_01_org_same_milestone_id
  BEFORE INSERT OR UPDATE OF organization_id, milestone_id ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('milestones', 'milestone_id');
CREATE TRIGGER trg_01_org_same_submitted_by_contact_id
  BEFORE INSERT OR UPDATE OF organization_id, submitted_by_contact_id ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('vendor_contacts', 'submitted_by_contact_id');
CREATE TRIGGER trg_01_org_same_subscription_id
  BEFORE INSERT OR UPDATE OF organization_id, subscription_id ON billing_events
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('subscriptions', 'subscription_id');

-- 6c. organization_id is frozen once written.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['organization_settings','invoices','invoice_approvals','payments',
                           'subscriptions','billing_events'] LOOP
    EXECUTE format(
      'CREATE TRIGGER trg_00_org_freeze
         BEFORE UPDATE OF organization_id ON %I
         FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id()', t);
  END LOOP;
END $$;

-- 6d. User references must be active members of the row's organization.
CREATE TRIGGER trg_03_org_member_updated_by
  BEFORE INSERT OR UPDATE OF updated_by ON organization_settings
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('updated_by');
CREATE TRIGGER trg_03_org_member_decided_by
  BEFORE INSERT OR UPDATE OF decided_by ON invoice_approvals
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('decided_by');
CREATE TRIGGER trg_03_org_member_recorded_by
  BEFORE INSERT OR UPDATE OF recorded_by ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('recorded_by');

-- 6e. updated_at.
CREATE TRIGGER trg_organization_settings_updated_at
  BEFORE UPDATE ON organization_settings FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_invoices_updated_at
  BEFORE UPDATE ON invoices FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_payments_updated_at
  BEFORE UPDATE ON payments FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_plans_updated_at
  BEFORE UPDATE ON plans FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_subscriptions_updated_at
  BEFORE UPDATE ON subscriptions FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();


-- ============================================================================
-- 7. FINANCIAL BUSINESS RULES
-- ============================================================================

-- 7a. Invoice integrity.
--  * vendor must be the contract's vendor; milestone must belong to the contract
--  * new invoices only on executed / active / completed contracts
--  * progress + final invoices may not exceed the contract amount
--  * retention released may not exceed retention withheld
-- The contract row is locked so two concurrent invoices cannot both pass the cap.
-- Status-only changes (e.g. the paid-status sync) take no lock: they cannot change the totals.
CREATE OR REPLACE FUNCTION fn_invoice_integrity()
RETURNS TRIGGER AS $$
DECLARE
  v_c            RECORD;
  v_ms_contract  UUID;
  v_counted      NUMERIC;
  v_withheld     NUMERIC;
  v_released     NUMERIC;
  v_old_counts   BOOLEAN;
  v_new_counts   BOOLEAN;
BEGIN
  v_new_counts := NEW.status NOT IN ('rejected', 'cancelled') AND NEW.deleted_at IS NULL;

  IF TG_OP = 'UPDATE' THEN
    v_old_counts := OLD.status NOT IN ('rejected', 'cancelled') AND OLD.deleted_at IS NULL;
    IF v_old_counts = v_new_counts
       AND OLD.contract_id       = NEW.contract_id
       AND OLD.vendor_id         = NEW.vendor_id
       AND OLD.invoice_type      = NEW.invoice_type
       AND OLD.gross_amount      = NEW.gross_amount
       AND OLD.retention_amount  = NEW.retention_amount
       AND OLD.milestone_id IS NOT DISTINCT FROM NEW.milestone_id THEN
      RETURN NEW;
    END IF;
  END IF;

  SELECT id, vendor_id, status, contract_amount
    INTO v_c
    FROM public.contracts
   WHERE id = NEW.contract_id
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;

  IF v_c.vendor_id IS DISTINCT FROM NEW.vendor_id THEN
    RAISE EXCEPTION 'Invoice vendor must match the contract vendor' USING ERRCODE = 'PT422';
  END IF;

  IF NEW.milestone_id IS NOT NULL THEN
    SELECT contract_id INTO v_ms_contract FROM public.milestones WHERE id = NEW.milestone_id;
    IF v_ms_contract IS DISTINCT FROM NEW.contract_id THEN
      RAISE EXCEPTION 'Milestone does not belong to this contract' USING ERRCODE = 'PT422';
    END IF;
  END IF;

  IF TG_OP = 'INSERT' AND v_c.status NOT IN ('executed', 'active', 'completed') THEN
    RAISE EXCEPTION 'Contract is not open for invoicing (status: %)', v_c.status USING ERRCODE = 'PT422';
  END IF;

  IF NOT v_new_counts THEN
    RETURN NEW;
  END IF;

  IF NEW.invoice_type IN ('progress', 'final') THEN
    SELECT COALESCE(SUM(gross_amount), 0) INTO v_counted
      FROM public.invoices
     WHERE contract_id = NEW.contract_id
       AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL
       AND id <> NEW.id;
    IF v_counted + NEW.gross_amount > v_c.contract_amount THEN
      RAISE EXCEPTION 'Invoices would exceed the contract amount (% of %)',
        v_counted + NEW.gross_amount, v_c.contract_amount USING ERRCODE = 'PT422';
    END IF;
  ELSE
    SELECT COALESCE(SUM(retention_amount), 0) INTO v_withheld
      FROM public.invoices
     WHERE contract_id = NEW.contract_id
       AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL;
    SELECT COALESCE(SUM(gross_amount), 0) INTO v_released
      FROM public.invoices
     WHERE contract_id = NEW.contract_id
       AND invoice_type = 'retention_release'
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL
       AND id <> NEW.id;
    IF v_released + NEW.gross_amount > v_withheld THEN
      RAISE EXCEPTION 'Retention release would exceed retention withheld (% of %)',
        v_released + NEW.gross_amount, v_withheld USING ERRCODE = 'PT422';
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_invoices_integrity
  BEFORE INSERT OR UPDATE ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_invoice_integrity();


-- 7b. Payment integrity.
--  * only approved invoices can be paid
--  * confirmed payments may not exceed the approved payable amount
--  * core fields are immutable (reverse and re-record instead)
CREATE OR REPLACE FUNCTION fn_payment_integrity()
RETURNS TRIGGER AS $$
DECLARE
  v_inv   RECORD;
  v_paid  NUMERIC;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.invoice_id            IS DISTINCT FROM OLD.invoice_id
       OR NEW.amount_paid        IS DISTINCT FROM OLD.amount_paid
       OR NEW.payment_date       IS DISTINCT FROM OLD.payment_date
       OR NEW.transaction_reference IS DISTINCT FROM OLD.transaction_reference THEN
      RAISE EXCEPTION 'Payments cannot be edited: reverse it and record a new one'
        USING ERRCODE = 'PT409';
    END IF;
    IF OLD.status = 'reversed' AND NEW.status = 'confirmed' THEN
      RAISE EXCEPTION 'A reversed payment cannot be re-confirmed: record a new one'
        USING ERRCODE = 'PT409';
    END IF;
  END IF;

  IF NEW.status <> 'confirmed' THEN
    RETURN NEW;
  END IF;

  SELECT id, status, payable_amount, approved_payable_amount
    INTO v_inv
    FROM public.invoices
   WHERE id = NEW.invoice_id
     FOR UPDATE;

  IF TG_OP = 'INSERT' AND v_inv.status NOT IN ('approved_for_payment', 'partially_paid') THEN
    RAISE EXCEPTION 'Invoice is not approved for payment (status: %)', v_inv.status
      USING ERRCODE = 'PT422';
  END IF;

  SELECT COALESCE(SUM(amount_paid), 0) INTO v_paid
    FROM public.payments
   WHERE invoice_id = NEW.invoice_id
     AND status = 'confirmed'
     AND id <> NEW.id;

  IF v_paid + NEW.amount_paid > COALESCE(v_inv.approved_payable_amount, v_inv.payable_amount) THEN
    RAISE EXCEPTION 'Payments would exceed the approved payable amount (% of %)',
      v_paid + NEW.amount_paid, COALESCE(v_inv.approved_payable_amount, v_inv.payable_amount)
      USING ERRCODE = 'PT422';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_payments_integrity
  BEFORE INSERT OR UPDATE ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_payment_integrity();


-- 7c. Keep invoices.status / paid_at in step with confirmed payments, so the
-- financial roll-up (paid cost, outstanding payable) can never drift.
CREATE OR REPLACE FUNCTION fn_sync_invoice_payment_status()
RETURNS TRIGGER AS $$
DECLARE
  v_inv     RECORD;
  v_total   NUMERIC;
  v_target  TEXT;
BEGIN
  SELECT id, status, payable_amount, approved_payable_amount
    INTO v_inv
    FROM public.invoices
   WHERE id = NEW.invoice_id;

  IF v_inv.status NOT IN ('approved_for_payment', 'partially_paid', 'paid') THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(SUM(amount_paid), 0) INTO v_total
    FROM public.payments
   WHERE invoice_id = NEW.invoice_id AND status = 'confirmed';

  v_target := CASE
    WHEN v_total >= COALESCE(v_inv.approved_payable_amount, v_inv.payable_amount) THEN 'paid'
    WHEN v_total > 0                                                               THEN 'partially_paid'
    ELSE 'approved_for_payment'
  END;

  IF v_target IS DISTINCT FROM v_inv.status THEN
    UPDATE public.invoices
       SET status  = v_target,
           paid_at = CASE WHEN v_target = 'paid' THEN NOW() ELSE NULL END
     WHERE id = NEW.invoice_id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_03_payments_sync_invoice
  AFTER INSERT OR UPDATE OF status, amount_paid ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_sync_invoice_payment_status();


-- ============================================================================
-- 8. VIEWS
-- ============================================================================

-- Contract-level financial position, using the product's four numbers:
-- committed (contract), approved (finance-approved), paid (confirmed payments),
-- plus retention held and outstanding payable.
--   remaining_contract_value = contract_amount - approved_cost
--   outstanding_payable      = approved_payable - paid_cost
CREATE OR REPLACE VIEW v_contract_financials
WITH (security_invoker = true) AS
SELECT
    c.organization_id,
    c.id                                         AS contract_id,
    c.contract_number,
    c.vendor_id,
    c.task_id,
    t.project_id,
    c.status                                     AS contract_status,
    c.contract_amount                            AS committed_cost,
    COALESCE(i.invoiced_gross, 0)                AS invoiced_amount,
    COALESCE(i.approved_gross, 0)                AS approved_cost,
    COALESCE(i.approved_payable, 0)              AS approved_payable,
    COALESCE(p.paid, 0)                          AS paid_cost,
    COALESCE(i.approved_payable, 0) - COALESCE(p.paid, 0)           AS outstanding_payable,
    COALESCE(i.retention_withheld, 0) - COALESCE(i.retention_released, 0) AS retention_held,
    c.contract_amount - COALESCE(i.approved_gross, 0)               AS remaining_contract_value
FROM contracts c
JOIN tasks t ON t.id = c.task_id
LEFT JOIN LATERAL (
    SELECT
      SUM(gross_amount) FILTER (WHERE invoice_type IN ('progress','final'))               AS invoiced_gross,
      SUM(gross_amount) FILTER (WHERE invoice_type IN ('progress','final')
                                  AND status IN ('approved_for_payment','partially_paid','paid')) AS approved_gross,
      SUM(approved_payable_amount) FILTER (WHERE status IN ('approved_for_payment','partially_paid','paid')) AS approved_payable,
      SUM(retention_amount) FILTER (WHERE invoice_type IN ('progress','final')
                                      AND status IN ('approved_for_payment','partially_paid','paid')) AS retention_withheld,
      SUM(gross_amount) FILTER (WHERE invoice_type = 'retention_release'
                                  AND status IN ('approved_for_payment','partially_paid','paid')) AS retention_released
      FROM invoices
     WHERE contract_id = c.id
       AND deleted_at IS NULL
       AND status NOT IN ('rejected','cancelled')
) i ON TRUE
LEFT JOIN LATERAL (
    SELECT SUM(py.amount_paid) AS paid
      FROM payments py
      JOIN invoices inv ON inv.id = py.invoice_id
     WHERE inv.contract_id = c.id
       AND py.status = 'confirmed'
) p ON TRUE
WHERE c.status IN ('executed', 'active', 'completed', 'terminated');

COMMENT ON VIEW v_contract_financials IS 'Per-contract financial position (committed / approved / paid / retention / outstanding). Filter by organization_id.';


-- Plan, limits and current usage per organization. is_entitled is the single
-- yes/no the backend checks before serving a tenant.
CREATE OR REPLACE VIEW v_organization_entitlements
WITH (security_invoker = true) AS
SELECT
    o.id                         AS organization_id,
    o.status                     AS organization_status,
    s.id                         AS subscription_id,
    p.code                       AS plan_code,
    p.name                       AS plan_name,
    s.status                     AS subscription_status,
    s.trial_ends_at,
    s.current_period_end,
    COALESCE(p.limits,   '{}'::jsonb) AS limits,
    COALESCE(p.features, '{}'::jsonb) AS features,
    (SELECT COUNT(*) FROM memberships m
      WHERE m.organization_id = o.id AND m.is_active = TRUE)                       AS active_members,
    (SELECT COUNT(*) FROM projects pr
      WHERE pr.organization_id = o.id AND pr.deleted_at IS NULL AND pr.archived_at IS NULL) AS active_projects,
    (SELECT COUNT(*) FROM vendors v
      WHERE v.organization_id = o.id AND v.deleted_at IS NULL)                     AS vendors,
    (o.status = 'active'
     AND s.id IS NOT NULL
     AND (s.status IN ('active', 'past_due')
          OR (s.status = 'trialing' AND (s.trial_ends_at IS NULL OR s.trial_ends_at > NOW()))))
                                 AS is_entitled
FROM organizations o
LEFT JOIN subscriptions s
       ON s.organization_id = o.id
      AND s.status IN ('trialing', 'active', 'past_due', 'paused')
LEFT JOIN plans p ON p.id = s.plan_id
WHERE o.deleted_at IS NULL;

COMMENT ON VIEW v_organization_entitlements IS 'Plan, limits, usage and is_entitled per organization. Read by the backend (service_role); under RLS a signed-in client sees it only where it can also read subscriptions (admins).';


-- "Is there room for one more?" for a plan-limited resource.
-- p_resource: 'members' | 'active_projects' | 'vendors'. No entitlement -> FALSE.
-- A missing / null limit means unlimited -> TRUE.
CREATE OR REPLACE FUNCTION fn_org_has_room(p_organization_id UUID, p_resource TEXT)
RETURNS BOOLEAN AS $$
DECLARE
  e        RECORD;
  v_limit  NUMERIC;
  v_used   BIGINT;
BEGIN
  IF p_resource NOT IN ('members', 'active_projects', 'vendors') THEN
    RAISE EXCEPTION 'Unknown resource: %', p_resource USING ERRCODE = 'PT422';
  END IF;

  SELECT * INTO e FROM public.v_organization_entitlements WHERE organization_id = p_organization_id;
  IF NOT FOUND OR e.is_entitled IS NOT TRUE THEN
    RETURN FALSE;
  END IF;

  v_limit := NULLIF(e.limits ->> ('max_' || p_resource), '')::numeric;
  IF v_limit IS NULL THEN
    RETURN TRUE;
  END IF;

  v_used := CASE p_resource
              WHEN 'members'         THEN e.active_members
              WHEN 'active_projects' THEN e.active_projects
              ELSE e.vendors
            END;
  RETURN v_used < v_limit;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_org_has_room(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_org_has_room(UUID, TEXT) TO service_role;


-- ============================================================================
-- 9. ROW-LEVEL SECURITY AND PRIVILEGES  (same rules as Section 9 of v4.1)
-- ============================================================================

-- Readable by any active member of the owning organization.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['organization_settings','invoices','invoice_approvals','payments'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format(
      'CREATE POLICY org_read ON %I
         FOR SELECT TO authenticated
         USING (organization_id IN (SELECT fn_user_org_ids()))', t);
  END LOOP;
END $$;

-- Billing is visible to organization admins only.
ALTER TABLE subscriptions ENABLE ROW LEVEL SECURITY;
CREATE POLICY subscriptions_admin_read ON subscriptions
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT fn_user_admin_org_ids()));

-- Plans are public reference data for signed-in users (GLOBAL, like trades).
ALTER TABLE plans ENABLE ROW LEVEL SECURITY;
CREATE POLICY plans_read_all ON plans
  FOR SELECT TO authenticated
  USING (TRUE);

-- No client policies at all: backend only.
ALTER TABLE billing_events ENABLE ROW LEVEL SECURITY;

-- Explicit grants (Supabase's default privileges normally provide these; stated
-- here so the migration does not depend on them).
GRANT SELECT ON organization_settings, invoices, invoice_approvals, payments, plans,
                v_contract_financials, v_organization_entitlements TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE
  ON organization_settings, invoices, invoice_approvals, payments,
     plans, subscriptions, billing_events TO service_role;
GRANT SELECT ON v_contract_financials, v_organization_entitlements TO service_role;

-- Clients never write; anon has nothing.
REVOKE INSERT, UPDATE, DELETE, TRUNCATE
  ON organization_settings, invoices, invoice_approvals, payments,
     plans, subscriptions, billing_events
  FROM authenticated;
REVOKE ALL ON billing_events FROM authenticated;
REVOKE ALL ON organization_settings, invoices, invoice_approvals, payments,
              plans, subscriptions, billing_events,
              v_contract_financials, v_organization_entitlements
  FROM anon;

-- Provider identifiers are not exposed to clients (column-level SELECT).
REVOKE SELECT ON subscriptions FROM authenticated;
GRANT SELECT (id, organization_id, plan_id, status, billing_interval, billing_provider,
              trial_ends_at, current_period_start, current_period_end,
              cancel_at_period_end, canceled_at, created_at, updated_at)
  ON subscriptions TO authenticated;

-- ============================================================================
-- SECTION 11: v4.3 HARDENING  (fixes from the v4.2 review)
-- ============================================================================
-- Money controls move from "the backend should" to "the database enforces":
--   11.1  Settings: validated JSON, change history, four new control switches
--   11.2  vendor_bank_accounts (bank verification, bank-change detection)
--   11.3  contracts: currency, terms snapshot at execution, amount guard
--   11.4  milestones: certification (overbilling control) + fn_certify_milestone
--   11.5  Approver stages and approval-tier lookup
--   11.6  invoices: approved split, status guard, delete guards, new integrity rules
--   11.7  invoice approvals: stage order, authorisation, atomic fn_decide_invoice
--   11.8  payments: currency, sync-function flag
--   11.9  change_orders (+ create / decide RPCs)
--   11.10 Views: corrected approved cost and retention, change orders, currency
--   11.11 Subscriptions: automatic trial, webhook inbox, plan column privileges
--   11.12 Plan-limit enforcement (members, invitations, projects, vendors)
--   11.13 RLS and privileges for the new objects
--
-- Session flags used by the triggers (transaction-local, set by the functions
-- below, never by clients):
--   app.invoice_transition      'on' only inside fn_invoice_approval_apply and
--                               fn_sync_invoice_payment_status
--   app.contract_amount_change  'on' only inside fn_decide_change_order
--   app.change_order_apply      'on' only inside fn_decide_change_order
--   app.invoice_import          'on' lets a one-off data import load historical
--                               invoices (skips the new-invoice and
--                               certification/terms rules). Never set in normal use.
-- New error code: PT402 = plan limit reached.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 11.1  SETTINGS: validation, history, control switches
-- ----------------------------------------------------------------------------

ALTER TABLE organization_settings
  ADD COLUMN require_milestone_certification BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN enforce_invoice_terms           BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN invoice_distinct_approvers      BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN require_verified_bank_account   BOOLEAN NOT NULL DEFAULT FALSE;

COMMENT ON COLUMN organization_settings.require_milestone_certification IS 'TRUE = a progress/final invoice needs a certified milestone and cannot exceed the certified amount.';
COMMENT ON COLUMN organization_settings.enforce_invoice_terms           IS 'TRUE = invoice retention must equal the contract retention rate and tax may not exceed the contract tax rate.';
COMMENT ON COLUMN organization_settings.invoice_distinct_approvers      IS 'TRUE = one person cannot approve more than one stage of the same invoice.';
COMMENT ON COLUMN organization_settings.require_verified_bank_account   IS 'TRUE = finance can approve an invoice for payment only against a verified vendor bank account.';

CREATE OR REPLACE FUNCTION fn_valid_approval_tiers(p JSONB)
RETURNS BOOLEAN AS $$
DECLARE
  r           RECORD;
  v_prev      NUMERIC := 0;
  v_open_seen BOOLEAN := FALSE;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'array' THEN RETURN FALSE; END IF;
  FOR r IN SELECT value AS e FROM jsonb_array_elements(p) LOOP
    IF jsonb_typeof(r.e) <> 'object' THEN RETURN FALSE; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_object_keys(r.e) k WHERE k NOT IN ('up_to', 'approver_role')) THEN
      RETURN FALSE;
    END IF;
    IF (r.e ->> 'approver_role') IS NULL
       OR (r.e ->> 'approver_role') NOT IN ('project_manager', 'admin') THEN
      RETURN FALSE;
    END IF;
    IF v_open_seen THEN RETURN FALSE; END IF;            -- nothing after the open-ended tier
    IF NOT (r.e ? 'up_to') OR jsonb_typeof(r.e -> 'up_to') = 'null' THEN
      v_open_seen := TRUE;
    ELSIF jsonb_typeof(r.e -> 'up_to') <> 'number' THEN
      RETURN FALSE;
    ELSE
      IF (r.e ->> 'up_to')::numeric <= v_prev THEN RETURN FALSE; END IF;   -- strictly ascending
      v_prev := (r.e ->> 'up_to')::numeric;
    END IF;
  END LOOP;
  RETURN TRUE;
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION fn_valid_scoring_weights(p JSONB)
RETURNS BOOLEAN AS $$
DECLARE
  r      RECORD;
  v_sum  NUMERIC := 0;
BEGIN
  IF p IS NULL OR jsonb_typeof(p) <> 'object' THEN RETURN FALSE; END IF;
  FOR r IN SELECT key, value FROM jsonb_each(p) LOOP
    IF jsonb_typeof(r.value) <> 'number' THEN RETURN FALSE; END IF;
    IF (r.value #>> '{}')::numeric < 0 OR (r.value #>> '{}')::numeric > 100 THEN RETURN FALSE; END IF;
    v_sum := v_sum + (r.value #>> '{}')::numeric;
  END LOOP;
  RETURN p = '{}'::jsonb OR v_sum = 100;                 -- empty = application defaults
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE FUNCTION fn_valid_reminder_days(p INTEGER[])
RETURNS BOOLEAN AS $$
  SELECT p IS NOT NULL
     AND COALESCE(array_length(p, 1), 0) <= 10
     AND NOT EXISTS (SELECT 1 FROM unnest(p) d WHERE d IS NULL OR d < 0 OR d > 365)
     AND (SELECT COUNT(DISTINCT d) = COUNT(*) FROM unnest(p) d);
$$ LANGUAGE sql IMMUTABLE;

ALTER TABLE organization_settings
  ADD CONSTRAINT chk_org_settings_tiers     CHECK (fn_valid_approval_tiers(approval_tiers)),
  ADD CONSTRAINT chk_org_settings_weights   CHECK (fn_valid_scoring_weights(scoring_weights)),
  ADD CONSTRAINT chk_org_settings_reminders CHECK (fn_valid_reminder_days(reminder_days_before));

COMMENT ON COLUMN organization_settings.approval_tiers IS 'Amount-based approval ladder, e.g. [{"up_to":50000,"approver_role":"project_manager"},{"up_to":null,"approver_role":"admin"}]. Validated (ascending up_to, open-ended tier last, role in project_manager|admin). ENFORCED at finance approval and change-order approval through fn_tier_required_role.';
COMMENT ON COLUMN organization_settings.scoring_weights IS 'Bid scoring weights as numbers 0-100 that sum to 100. Empty object = application defaults.';

-- Append-only guard (generic).
CREATE OR REPLACE FUNCTION fn_append_only()
RETURNS TRIGGER AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = 'PT409';
END;
$$ LANGUAGE plpgsql;

CREATE TABLE organization_settings_history (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  changed_by       UUID         REFERENCES users(id) ON DELETE SET NULL,
  changed_at       TIMESTAMPTZ  NOT NULL DEFAULT clock_timestamp(),
  old_values       JSONB        NOT NULL,
  new_values       JSONB        NOT NULL
);
COMMENT ON TABLE organization_settings_history IS 'Audit trail of every change to organization_settings. Written by trigger; append-only; readable by organization admins only.';
CREATE INDEX idx_org_settings_history ON organization_settings_history (organization_id, changed_at DESC);

CREATE TRIGGER trg_org_settings_history_append_only
  BEFORE UPDATE OR DELETE ON organization_settings_history
  FOR EACH ROW EXECUTE FUNCTION fn_append_only();
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON organization_settings_history
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();

CREATE OR REPLACE FUNCTION fn_log_settings_change()
RETURNS TRIGGER AS $$
DECLARE
  v_old JSONB := to_jsonb(OLD) - 'updated_at' - 'updated_by' - 'created_at';
  v_new JSONB := to_jsonb(NEW) - 'updated_at' - 'updated_by' - 'created_at';
BEGIN
  IF v_old IS DISTINCT FROM v_new THEN
    INSERT INTO organization_settings_history (organization_id, changed_by, old_values, new_values)
    VALUES (NEW.organization_id, NEW.updated_by, v_old, v_new);
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_04_org_settings_history
  AFTER UPDATE ON organization_settings
  FOR EACH ROW EXECUTE FUNCTION fn_log_settings_change();


-- ----------------------------------------------------------------------------
-- 11.2  VENDOR BANK ACCOUNTS  (CHILD of vendors)
-- ----------------------------------------------------------------------------
-- Only the last four characters and a vault reference are stored. The full
-- account number lives in the secrets store, never in this table.

CREATE TABLE vendor_bank_accounts (
  id                   UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id      UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  vendor_id            UUID          NOT NULL REFERENCES vendors(id)       ON DELETE RESTRICT,
  holder_name          VARCHAR(200)  NOT NULL CHECK (btrim(holder_name) <> ''),
  bank_name            VARCHAR(200)  NOT NULL CHECK (btrim(bank_name) <> ''),
  account_last4        VARCHAR(4)    NOT NULL CHECK (account_last4 ~ '^[0-9A-Za-z]{4}$'),
  secret_ref           TEXT,
  status               VARCHAR(12)   NOT NULL DEFAULT 'unverified'
                                     CHECK (status IN ('unverified', 'verified', 'superseded', 'rejected')),
  verified_by          UUID          REFERENCES users(id) ON DELETE SET NULL,
  verified_at          TIMESTAMPTZ,
  verification_method  VARCHAR(30),
  created_at           TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at           TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_vba_verified
    CHECK (status <> 'verified' OR (verified_by IS NOT NULL AND verified_at IS NOT NULL))
);
COMMENT ON TABLE  vendor_bank_accounts            IS 'Vendor bank accounts with verification status. CHILD of vendors. At most one verified account per vendor; verifying a new one supersedes the old one.';
COMMENT ON COLUMN vendor_bank_accounts.secret_ref IS 'Reference to the full account number in the secrets store. Hidden from clients by column privileges.';

CREATE UNIQUE INDEX uq_vba_one_verified ON vendor_bank_accounts (vendor_id) WHERE status = 'verified';
CREATE INDEX idx_vba_vendor ON vendor_bank_accounts (vendor_id);
CREATE INDEX idx_vba_org    ON vendor_bank_accounts (organization_id);

CREATE OR REPLACE FUNCTION fn_vba_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.holder_name IS DISTINCT FROM OLD.holder_name
       OR NEW.bank_name IS DISTINCT FROM OLD.bank_name
       OR NEW.account_last4 IS DISTINCT FROM OLD.account_last4
       OR NEW.vendor_id IS DISTINCT FROM OLD.vendor_id THEN
      RAISE EXCEPTION 'Bank details cannot be edited: add a new account and verify it'
        USING ERRCODE = 'PT409';
    END IF;
    IF OLD.status IN ('superseded', 'rejected') AND NEW.status IS DISTINCT FROM OLD.status THEN
      RAISE EXCEPTION 'A % bank account cannot change status', OLD.status USING ERRCODE = 'PT409';
    END IF;
  END IF;
  IF NEW.status = 'verified' THEN
    UPDATE public.vendor_bank_accounts
       SET status = 'superseded'
     WHERE vendor_id = NEW.vendor_id AND status = 'verified' AND id <> NEW.id;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, vendor_id ON vendor_bank_accounts
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('vendors', 'vendor_id');
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON vendor_bank_accounts
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_vba_rules
  BEFORE INSERT OR UPDATE ON vendor_bank_accounts
  FOR EACH ROW EXECUTE FUNCTION fn_vba_rules();
CREATE TRIGGER trg_03_org_member_verified_by
  BEFORE INSERT OR UPDATE OF verified_by ON vendor_bank_accounts
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('verified_by');
CREATE TRIGGER trg_vba_updated_at
  BEFORE UPDATE ON vendor_bank_accounts FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();


-- ----------------------------------------------------------------------------
-- 11.3  CONTRACTS: currency, terms snapshot, amount guard
-- ----------------------------------------------------------------------------

ALTER TABLE contracts
  ADD COLUMN currency                 CHAR(3)       CHECK (currency ~ '^[A-Z]{3}$'),
  ADD COLUMN original_contract_amount DECIMAL(15,2) CHECK (original_contract_amount >= 0),
  ADD COLUMN retention_rate           NUMERIC(5,2)  CHECK (retention_rate BETWEEN 0 AND 100),
  ADD COLUMN tax_rate                 NUMERIC(5,2)  CHECK (tax_rate BETWEEN 0 AND 100),
  ADD COLUMN payment_terms_days       INTEGER       CHECK (payment_terms_days BETWEEN 0 AND 365);

COMMENT ON COLUMN contracts.currency                 IS 'ISO 4217 code. Defaults to the organization currency; invoices and payments must match it.';
COMMENT ON COLUMN contracts.original_contract_amount IS 'Amount at execution. contract_amount = original + approved change orders.';
COMMENT ON COLUMN contracts.retention_rate           IS 'Percent withheld from each progress/final invoice. Snapshot of the organization default when the contract is executed (editable before then). Frozen afterwards.';
COMMENT ON COLUMN contracts.tax_rate                 IS 'Maximum tax percent on invoices. Snapshot at execution. 0 = no tax cap applied.';
COMMENT ON COLUMN contracts.payment_terms_days       IS 'Days from invoice date to due date. Snapshot at execution; sets invoices.due_date when it is omitted.';

-- Existing rows: take the organization's current settings as the best available snapshot.
UPDATE contracts c
   SET currency                 = s.currency,
       original_contract_amount = c.contract_amount,
       retention_rate     = CASE WHEN c.status IN ('executed','active','completed','terminated') THEN s.default_retention_rate END,
       tax_rate           = CASE WHEN c.status IN ('executed','active','completed','terminated') THEN s.default_tax_rate END,
       payment_terms_days = CASE WHEN c.status IN ('executed','active','completed','terminated') THEN s.payment_terms_days END
  FROM organization_settings s
 WHERE s.organization_id = c.organization_id;

ALTER TABLE contracts
  ALTER COLUMN currency                 SET NOT NULL,
  ALTER COLUMN original_contract_amount SET NOT NULL;

CREATE OR REPLACE FUNCTION fn_contract_terms()
RETURNS TRIGGER AS $$
DECLARE
  s          RECORD;
  v_post     TEXT[] := ARRAY['executed', 'active', 'completed', 'terminated'];
  v_invoiced NUMERIC;
  v_cert     NUMERIC;
BEGIN
  SELECT currency, default_tax_rate, default_retention_rate, payment_terms_days
    INTO s
    FROM public.organization_settings
   WHERE organization_id = NEW.organization_id;

  IF TG_OP = 'INSERT' THEN
    NEW.currency := COALESCE(NEW.currency, s.currency);
    NEW.original_contract_amount := COALESCE(NEW.original_contract_amount, NEW.contract_amount);
  ELSE
    IF NOT (OLD.status = ANY (v_post)) THEN
      NEW.original_contract_amount := NEW.contract_amount;     -- pre-execution: original follows the amount
    ELSE
      IF NEW.currency                 IS DISTINCT FROM OLD.currency
         OR NEW.original_contract_amount IS DISTINCT FROM OLD.original_contract_amount
         OR NEW.retention_rate        IS DISTINCT FROM OLD.retention_rate
         OR NEW.tax_rate              IS DISTINCT FROM OLD.tax_rate
         OR NEW.payment_terms_days    IS DISTINCT FROM OLD.payment_terms_days THEN
        RAISE EXCEPTION 'Contract terms are frozen once the contract is executed'
          USING ERRCODE = 'PT409';
      END IF;
      IF NEW.contract_amount IS DISTINCT FROM OLD.contract_amount
         AND COALESCE(current_setting('app.contract_amount_change', true), '') <> 'on' THEN
        RAISE EXCEPTION 'The amount of an executed contract changes only through an approved change order'
          USING ERRCODE = 'PT409';
      END IF;
    END IF;
  END IF;

  -- Snapshot the organization terms at execution (INSERT directly at, or UPDATE into, an executed status).
  IF NEW.status = ANY (v_post) AND (TG_OP = 'INSERT' OR NOT (OLD.status = ANY (v_post))) THEN
    NEW.retention_rate     := COALESCE(NEW.retention_rate,     s.default_retention_rate);
    NEW.tax_rate           := COALESCE(NEW.tax_rate,           s.default_tax_rate);
    NEW.payment_terms_days := COALESCE(NEW.payment_terms_days, s.payment_terms_days);
  END IF;

  -- The amount can never drop below what is already invoiced or certified.
  IF TG_OP = 'UPDATE' AND NEW.contract_amount IS DISTINCT FROM OLD.contract_amount THEN
    SELECT COALESCE(SUM(gross_amount), 0) INTO v_invoiced
      FROM public.invoices
     WHERE contract_id = NEW.id
       AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL;
    IF NEW.contract_amount < v_invoiced THEN
      RAISE EXCEPTION 'Contract amount % is below the amount already invoiced (%)',
        NEW.contract_amount, v_invoiced USING ERRCODE = 'PT422';
    END IF;
    SELECT COALESCE(SUM(certified_amount), 0) INTO v_cert
      FROM public.milestones
     WHERE contract_id = NEW.id AND status <> 'cancelled';
    IF NEW.contract_amount < v_cert THEN
      RAISE EXCEPTION 'Contract amount % is below the amount already certified (%)',
        NEW.contract_amount, v_cert USING ERRCODE = 'PT422';
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- certified_amount is added to milestones in 11.4; the function body only runs after that exists.
-- (Created here so the contract trigger is in place before any invoice rule depends on it.)


-- ----------------------------------------------------------------------------
-- 11.4  MILESTONES: certification (the overbilling control)
-- ----------------------------------------------------------------------------
-- 'completed' means the vendor reached the end of the check-in cycle. It does
-- not say how much money the work is worth. Certification does: a person with
-- authority certifies a completed milestone for an amount, and invoices for
-- that milestone cannot exceed it.

ALTER TABLE milestones
  ADD COLUMN certified_amount DECIMAL(15,2) CHECK (certified_amount >= 0),
  ADD COLUMN certified_at     TIMESTAMPTZ,
  ADD COLUMN certified_by     UUID REFERENCES users(id) ON DELETE RESTRICT,
  ADD CONSTRAINT chk_milestones_certified_together
    CHECK ((certified_amount IS NULL AND certified_at IS NULL AND certified_by IS NULL)
        OR (certified_amount IS NOT NULL AND certified_at IS NOT NULL AND certified_by IS NOT NULL));

COMMENT ON COLUMN milestones.certified_amount IS 'Value of the work certified for payment. Invoices on this milestone cannot exceed it. Set through fn_certify_milestone.';

CREATE TRIGGER trg_03_org_member_certified_by
  BEFORE INSERT OR UPDATE OF certified_by ON milestones
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('certified_by');

CREATE OR REPLACE FUNCTION fn_milestone_certification()
RETURNS TRIGGER AS $$
DECLARE
  v_invoiced  NUMERIC;
  v_amount    NUMERIC;
  v_others    NUMERIC;
BEGIN
  IF TG_OP = 'UPDATE'
     AND NEW.certified_amount IS NOT DISTINCT FROM OLD.certified_amount
     AND NEW.status           IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(SUM(gross_amount), 0) INTO v_invoiced
    FROM public.invoices
   WHERE milestone_id = NEW.id
     AND invoice_type IN ('progress', 'final')
     AND status NOT IN ('rejected', 'cancelled')
     AND deleted_at IS NULL;

  IF NEW.certified_amount IS NULL THEN
    IF TG_OP = 'UPDATE' AND OLD.certified_amount IS NOT NULL AND v_invoiced > 0 THEN
      RAISE EXCEPTION 'Certification cannot be removed: invoices already exist for this milestone'
        USING ERRCODE = 'PT409';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.status <> 'completed' THEN
    RAISE EXCEPTION 'Only a completed milestone can be certified (status: %)', NEW.status
      USING ERRCODE = 'PT409';
  END IF;
  IF NEW.certified_amount < v_invoiced THEN
    RAISE EXCEPTION 'Certified amount % is below the amount already invoiced (%)',
      NEW.certified_amount, v_invoiced USING ERRCODE = 'PT422';
  END IF;

  -- Serialise with invoicing and contract-amount changes on the same contract.
  SELECT contract_amount INTO v_amount
    FROM public.contracts WHERE id = NEW.contract_id FOR UPDATE;
  SELECT COALESCE(SUM(certified_amount), 0) INTO v_others
    FROM public.milestones
   WHERE contract_id = NEW.contract_id AND id <> NEW.id AND status <> 'cancelled';
  IF v_others + NEW.certified_amount > v_amount THEN
    RAISE EXCEPTION 'Certified amounts would exceed the contract amount (% of %)',
      v_others + NEW.certified_amount, v_amount USING ERRCODE = 'PT422';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_milestones_certification
  BEFORE INSERT OR UPDATE ON milestones
  FOR EACH ROW EXECUTE FUNCTION fn_milestone_certification();

CREATE TRIGGER trg_02_contracts_terms
  BEFORE INSERT OR UPDATE ON contracts
  FOR EACH ROW EXECUTE FUNCTION fn_contract_terms();

CREATE OR REPLACE FUNCTION fn_certify_milestone(
  p_organization_id  UUID,
  p_milestone_id     UUID,
  p_certified_amount NUMERIC,
  p_certified_by     UUID
)
RETURNS SETOF milestones AS $$
DECLARE
  v_m       milestones;
  v_result  milestones;
BEGIN
  IF p_milestone_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('milestones', p_milestone_id, p_organization_id);
  IF p_certified_amount IS NULL OR p_certified_amount < 0 THEN
    RAISE EXCEPTION 'A certified amount of zero or more is required' USING ERRCODE = 'PT422';
  END IF;

  SELECT * INTO v_m FROM milestones WHERE id = p_milestone_id FOR UPDATE;
  IF v_m.status <> 'completed' THEN
    RAISE EXCEPTION 'Only a completed milestone can be certified (status: %)', v_m.status
      USING ERRCODE = 'PT409';
  END IF;

  UPDATE milestones
     SET certified_amount = round(p_certified_amount, 2),
         certified_at     = NOW(),
         certified_by     = p_certified_by
   WHERE id = p_milestone_id
   RETURNING * INTO v_result;

  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL   ON FUNCTION fn_certify_milestone(UUID, UUID, NUMERIC, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_certify_milestone(UUID, UUID, NUMERIC, UUID) TO service_role;


-- ----------------------------------------------------------------------------
-- 11.5  APPROVER STAGES and APPROVAL-TIER LOOKUP
-- ----------------------------------------------------------------------------
-- Until per-organization roles exist, an invoice-approval stage is granted per
-- membership. NULL means "derive from the role": admin holds all three stages,
-- project_manager holds only 'pm'. (v4.2 let any member sign any stage.)

ALTER TABLE memberships
  ADD COLUMN invoice_approval_stages TEXT[]
    CHECK (invoice_approval_stages IS NULL
           OR invoice_approval_stages <@ ARRAY['pm', 'cost_control', 'finance']);
COMMENT ON COLUMN memberships.invoice_approval_stages IS 'Invoice approval stages this member may sign: pm, cost_control, finance. NULL = derive from role (admin: all three; project_manager: pm).';

CREATE OR REPLACE FUNCTION fn_member_invoice_stages(p_org UUID, p_user UUID)
RETURNS TEXT[] AS $$
  SELECT COALESCE(
           (SELECT COALESCE(m.invoice_approval_stages,
                            CASE m.role
                              WHEN 'admin'           THEN ARRAY['pm', 'cost_control', 'finance']
                              WHEN 'project_manager' THEN ARRAY['pm']
                              ELSE ARRAY[]::TEXT[]
                            END)
              FROM public.memberships m
             WHERE m.organization_id = p_org AND m.user_id = p_user AND m.is_active = TRUE),
           ARRAY[]::TEXT[]);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Which role must sign an amount, according to organization_settings.approval_tiers.
-- NULL = no tiering configured. An amount above every bounded tier needs an admin.
CREATE OR REPLACE FUNCTION fn_tier_required_role(p_org UUID, p_amount NUMERIC)
RETURNS TEXT AS $$
DECLARE
  v_tiers JSONB;
  r       RECORD;
BEGIN
  SELECT approval_tiers INTO v_tiers
    FROM public.organization_settings WHERE organization_id = p_org;
  IF v_tiers IS NULL OR jsonb_array_length(v_tiers) = 0 THEN
    RETURN NULL;
  END IF;
  FOR r IN SELECT value AS e FROM jsonb_array_elements(v_tiers) LOOP
    IF NOT (r.e ? 'up_to') OR jsonb_typeof(r.e -> 'up_to') = 'null'
       OR p_amount <= (r.e ->> 'up_to')::numeric THEN
      RETURN r.e ->> 'approver_role';
    END IF;
  END LOOP;
  RETURN 'admin';
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_member_invoice_stages(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_tier_required_role(UUID, NUMERIC) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_member_invoice_stages(UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_tier_required_role(UUID, NUMERIC) TO service_role;


-- ----------------------------------------------------------------------------
-- 11.6  INVOICES: approved split, currency, bank link, guards
-- ----------------------------------------------------------------------------

ALTER TABLE invoices
  ADD COLUMN currency                  CHAR(3)       CHECK (currency ~ '^[A-Z]{3}$'),
  ADD COLUMN approved_gross_amount     DECIMAL(15,2) CHECK (approved_gross_amount     >= 0),
  ADD COLUMN approved_retention_amount DECIMAL(15,2) CHECK (approved_retention_amount >= 0),
  ADD COLUMN vendor_bank_account_id    UUID          REFERENCES vendor_bank_accounts(id) ON DELETE RESTRICT,
  ADD COLUMN bank_account_changed      BOOLEAN       NOT NULL DEFAULT FALSE;

COMMENT ON COLUMN invoices.currency                  IS 'Must equal the contract currency.';
COMMENT ON COLUMN invoices.approved_gross_amount     IS 'Gross work value actually approved. With a partial approval it is the invoice gross scaled by approved_payable_amount / payable_amount. Feeds approved cost.';
COMMENT ON COLUMN invoices.approved_retention_amount IS 'Retention on the approved gross (same scaling). Feeds retention held.';
COMMENT ON COLUMN invoices.vendor_bank_account_id    IS 'Vendor bank account the payment goes to. Replaces the free-text masked reference for new invoices.';
COMMENT ON COLUMN invoices.bank_account_changed      IS 'TRUE when this invoice uses a different bank account from the vendor''s previous invoice. Finance must acknowledge it in the approval notes.';

UPDATE invoices i SET currency = c.currency FROM contracts c WHERE c.id = i.contract_id;
UPDATE invoices
   SET approved_gross_amount     = ROUND(gross_amount * CASE WHEN payable_amount = 0 THEN 1
                                         ELSE approved_payable_amount / payable_amount END, 2),
       approved_retention_amount = ROUND(retention_amount * CASE WHEN payable_amount = 0 THEN 1
                                         ELSE approved_payable_amount / payable_amount END, 2)
 WHERE status IN ('approved_for_payment', 'partially_paid', 'paid')
   AND approved_payable_amount IS NOT NULL;

ALTER TABLE invoices
  ALTER COLUMN currency SET NOT NULL,
  ADD CONSTRAINT chk_invoices_approved_gross_within
    CHECK (approved_gross_amount IS NULL OR approved_gross_amount <= gross_amount),
  ADD CONSTRAINT chk_invoices_approved_retention_within
    CHECK (approved_retention_amount IS NULL OR approved_retention_amount <= retention_amount),
  ADD CONSTRAINT chk_invoices_approved_split_set
    CHECK (status NOT IN ('approved_for_payment', 'partially_paid', 'paid')
           OR (approved_gross_amount IS NOT NULL AND approved_retention_amount IS NOT NULL));

CREATE INDEX idx_invoices_bank_account ON invoices (vendor_bank_account_id) WHERE vendor_bank_account_id IS NOT NULL;

CREATE TRIGGER trg_01_org_same_vendor_bank_account_id
  BEFORE INSERT OR UPDATE OF organization_id, vendor_bank_account_id ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('vendor_bank_accounts', 'vendor_bank_account_id');

-- Replaces the v4.2 function. Keeps every v4.2 rule and adds: a new invoice must
-- start as 'submitted'; currency; due date from the contract terms; bank-account
-- ownership and change detection; milestone certification cap; retention and tax
-- against the contract terms.
CREATE OR REPLACE FUNCTION fn_invoice_integrity()
RETURNS TRIGGER AS $$
DECLARE
  v_c            RECORD;
  v_s            RECORD;
  v_ms           RECORD;
  v_acct         RECORD;
  v_prev_acct    UUID;
  v_ms_contract  UUID;
  v_counted      NUMERIC;
  v_withheld     NUMERIC;
  v_released     NUMERIC;
  v_ms_invoiced  NUMERIC;
  v_old_counts   BOOLEAN;
  v_new_counts   BOOLEAN;
  v_import       BOOLEAN;
BEGIN
  v_import     := COALESCE(current_setting('app.invoice_import', true), '') = 'on';
  v_new_counts := NEW.status NOT IN ('rejected', 'cancelled') AND NEW.deleted_at IS NULL;

  -- Once review starts the invoice content is frozen: amounts, milestone, contract
  -- and bank account change only while submitted or sent back for revision.
  IF TG_OP = 'UPDATE' AND NOT v_import AND OLD.status NOT IN ('submitted', 'revision_requested') THEN
    IF NEW.contract_id       <> OLD.contract_id
       OR NEW.vendor_id      <> OLD.vendor_id
       OR NEW.invoice_type   <> OLD.invoice_type
       OR NEW.gross_amount   <> OLD.gross_amount
       OR NEW.retention_amount <> OLD.retention_amount
       OR NEW.tax_amount     <> OLD.tax_amount
       OR NEW.payable_amount <> OLD.payable_amount
       OR NEW.currency       <> OLD.currency
       OR NEW.milestone_id IS DISTINCT FROM OLD.milestone_id
       OR NEW.vendor_bank_account_id IS DISTINCT FROM OLD.vendor_bank_account_id THEN
      RAISE EXCEPTION 'An invoice under review cannot be edited: send it back for revision first'
        USING ERRCODE = 'PT409';
    END IF;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    v_old_counts := OLD.status NOT IN ('rejected', 'cancelled') AND OLD.deleted_at IS NULL;
    IF v_old_counts = v_new_counts
       AND OLD.contract_id      = NEW.contract_id
       AND OLD.vendor_id        = NEW.vendor_id
       AND OLD.invoice_type     = NEW.invoice_type
       AND OLD.gross_amount     = NEW.gross_amount
       AND OLD.retention_amount = NEW.retention_amount
       AND OLD.tax_amount       = NEW.tax_amount
       AND OLD.currency         = NEW.currency
       AND OLD.milestone_id IS NOT DISTINCT FROM NEW.milestone_id
       AND OLD.vendor_bank_account_id IS NOT DISTINCT FROM NEW.vendor_bank_account_id THEN
      RETURN NEW;
    END IF;
  END IF;

  -- Lock the contract: serialises every invoice, certification and amount change on it.
  SELECT id, vendor_id, status, contract_amount, currency, retention_rate, tax_rate, payment_terms_days
    INTO v_c
    FROM public.contracts
   WHERE id = NEW.contract_id
     FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;

  IF v_c.vendor_id IS DISTINCT FROM NEW.vendor_id THEN
    RAISE EXCEPTION 'Invoice vendor must match the contract vendor' USING ERRCODE = 'PT422';
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NOT v_import AND (NEW.status <> 'submitted'
                         OR NEW.approved_payable_amount     IS NOT NULL
                         OR NEW.approved_gross_amount       IS NOT NULL
                         OR NEW.approved_retention_amount   IS NOT NULL
                         OR NEW.paid_at                     IS NOT NULL) THEN
      RAISE EXCEPTION 'A new invoice must start as submitted, with nothing approved or paid'
        USING ERRCODE = 'PT422';
    END IF;
    NEW.currency := COALESCE(NEW.currency, v_c.currency);
    IF NEW.due_date IS NULL AND v_c.payment_terms_days IS NOT NULL THEN
      NEW.due_date := NEW.invoice_date + v_c.payment_terms_days;
    END IF;
  END IF;

  IF NEW.currency <> v_c.currency THEN
    RAISE EXCEPTION 'Invoice currency % must match the contract currency %', NEW.currency, v_c.currency
      USING ERRCODE = 'PT422';
  END IF;

  IF NEW.milestone_id IS NOT NULL THEN
    SELECT contract_id INTO v_ms_contract FROM public.milestones WHERE id = NEW.milestone_id;
    IF v_ms_contract IS DISTINCT FROM NEW.contract_id THEN
      RAISE EXCEPTION 'Milestone does not belong to this contract' USING ERRCODE = 'PT422';
    END IF;
  END IF;

  IF TG_OP = 'INSERT' AND v_c.status NOT IN ('executed', 'active', 'completed') THEN
    RAISE EXCEPTION 'Contract is not open for invoicing (status: %)', v_c.status USING ERRCODE = 'PT422';
  END IF;

  -- Bank account: must belong to this vendor; flag a switch from the previous account.
  IF NEW.vendor_bank_account_id IS NULL THEN
    NEW.bank_account_changed := FALSE;
  ELSE
    SELECT vendor_id, status INTO v_acct
      FROM public.vendor_bank_accounts WHERE id = NEW.vendor_bank_account_id;
    IF v_acct.vendor_id IS DISTINCT FROM NEW.vendor_id THEN
      RAISE EXCEPTION 'Bank account belongs to a different vendor' USING ERRCODE = 'PT422';
    END IF;
    IF TG_OP = 'INSERT' OR NEW.vendor_bank_account_id IS DISTINCT FROM OLD.vendor_bank_account_id THEN
      IF v_acct.status IN ('superseded', 'rejected') THEN
        RAISE EXCEPTION 'Bank account is % and cannot be used', v_acct.status USING ERRCODE = 'PT422';
      END IF;
      SELECT vendor_bank_account_id INTO v_prev_acct
        FROM public.invoices
       WHERE vendor_id = NEW.vendor_id
         AND id <> NEW.id
         AND vendor_bank_account_id IS NOT NULL
         AND status NOT IN ('rejected', 'cancelled')
         AND deleted_at IS NULL
       ORDER BY submitted_at DESC
       LIMIT 1;
      NEW.bank_account_changed := v_prev_acct IS NOT NULL AND v_prev_acct <> NEW.vendor_bank_account_id;
    END IF;
  END IF;

  IF NOT v_new_counts THEN
    RETURN NEW;
  END IF;

  SELECT require_milestone_certification, enforce_invoice_terms INTO v_s
    FROM public.organization_settings WHERE organization_id = NEW.organization_id;

  IF NEW.invoice_type IN ('progress', 'final') THEN
    -- Contract-level cap (v4.2).
    SELECT COALESCE(SUM(gross_amount), 0) INTO v_counted
      FROM public.invoices
     WHERE contract_id = NEW.contract_id
       AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL
       AND id <> NEW.id;
    IF v_counted + NEW.gross_amount > v_c.contract_amount THEN
      RAISE EXCEPTION 'Invoices would exceed the contract amount (% of %)',
        v_counted + NEW.gross_amount, v_c.contract_amount USING ERRCODE = 'PT422';
    END IF;

    -- Milestone-level cap: certified, and not more than the certified amount.
    IF v_s.require_milestone_certification AND NOT v_import THEN
      SELECT certified_amount INTO v_ms FROM public.milestones WHERE id = NEW.milestone_id;
      IF v_ms.certified_amount IS NULL THEN
        RAISE EXCEPTION 'The milestone is not certified for payment' USING ERRCODE = 'PT422';
      END IF;
      SELECT COALESCE(SUM(gross_amount), 0) INTO v_ms_invoiced
        FROM public.invoices
       WHERE milestone_id = NEW.milestone_id
         AND invoice_type IN ('progress', 'final')
         AND status NOT IN ('rejected', 'cancelled')
         AND deleted_at IS NULL
         AND id <> NEW.id;
      IF v_ms_invoiced + NEW.gross_amount > v_ms.certified_amount THEN
        RAISE EXCEPTION 'Invoice exceeds the certified amount for this milestone (% of %)',
          v_ms_invoiced + NEW.gross_amount, v_ms.certified_amount USING ERRCODE = 'PT422';
      END IF;
    END IF;

    -- Retention and tax against the terms frozen on the contract.
    IF v_s.enforce_invoice_terms AND NOT v_import THEN
      IF v_c.retention_rate IS NOT NULL
         AND abs(NEW.retention_amount - round(NEW.gross_amount * v_c.retention_rate / 100, 2)) > 0.01 THEN
        RAISE EXCEPTION 'Retention must be % percent of the gross amount (%)',
          v_c.retention_rate, round(NEW.gross_amount * v_c.retention_rate / 100, 2) USING ERRCODE = 'PT422';
      END IF;
      IF COALESCE(v_c.tax_rate, 0) > 0
         AND NEW.tax_amount > round(NEW.gross_amount * v_c.tax_rate / 100, 2) + 0.01 THEN
        RAISE EXCEPTION 'Tax exceeds the contract tax rate of % percent', v_c.tax_rate USING ERRCODE = 'PT422';
      END IF;
    END IF;
  ELSE
    -- Retention release: cannot release more than has been withheld (v4.2).
    SELECT COALESCE(SUM(retention_amount), 0) INTO v_withheld
      FROM public.invoices
     WHERE contract_id = NEW.contract_id
       AND invoice_type IN ('progress', 'final')
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL;
    SELECT COALESCE(SUM(gross_amount), 0) INTO v_released
      FROM public.invoices
     WHERE contract_id = NEW.contract_id
       AND invoice_type = 'retention_release'
       AND status NOT IN ('rejected', 'cancelled')
       AND deleted_at IS NULL
       AND id <> NEW.id;
    IF v_released + NEW.gross_amount > v_withheld THEN
      RAISE EXCEPTION 'Retention release would exceed retention withheld (% of %)',
        v_released + NEW.gross_amount, v_withheld USING ERRCODE = 'PT422';
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Status can move only through approval decisions, payments, or a short list of
-- vendor/back-office actions. A direct UPDATE cannot skip the approval chain.
CREATE OR REPLACE FUNCTION fn_invoice_status_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF COALESCE(current_setting('app.invoice_transition', true), '') = 'on'
     OR COALESCE(current_setting('app.invoice_import', true), '') = 'on' THEN
    RETURN NEW;
  END IF;
  IF (OLD.status = 'revision_requested' AND NEW.status = 'submitted')
     OR (NEW.status = 'cancelled'
         AND OLD.status IN ('submitted', 'pm_approved', 'cost_approved', 'revision_requested', 'on_hold')) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'Invoice status cannot change from % to % directly: record an approval decision or a payment',
    OLD.status, NEW.status USING ERRCODE = 'PT409';
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_01_invoice_status_guard
  BEFORE UPDATE OF status ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_invoice_status_guard();

-- Money rows are never hard-deleted.
CREATE OR REPLACE FUNCTION fn_block_hard_delete()
RETURNS TRIGGER AS $$
BEGIN
  RAISE EXCEPTION '% rows cannot be deleted: cancel, reverse or soft-delete instead', TG_TABLE_NAME
    USING ERRCODE = 'PT409';
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_block_delete BEFORE DELETE ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();

CREATE OR REPLACE FUNCTION fn_invoice_soft_delete_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
    IF OLD.status IN ('approved_for_payment', 'partially_paid', 'paid')
       OR EXISTS (SELECT 1 FROM public.payments
                   WHERE invoice_id = OLD.id AND status = 'confirmed') THEN
      RAISE EXCEPTION 'An approved or paid invoice cannot be deleted: reverse the payments and reject it first'
        USING ERRCODE = 'PT409';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_01_invoice_soft_delete_guard
  BEFORE UPDATE OF deleted_at ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_invoice_soft_delete_guard();


-- ----------------------------------------------------------------------------
-- 11.7  INVOICE APPROVALS: stage order, authorisation, atomic decision RPC
-- ----------------------------------------------------------------------------

DO $$
DECLARE c TEXT;
BEGIN
  SELECT conname INTO c
    FROM pg_constraint
   WHERE conrelid = 'invoice_approvals'::regclass
     AND contype  = 'c'
     AND pg_get_constraintdef(oid) LIKE '%clarification_requested%';
  IF c IS NOT NULL THEN
    EXECUTE format('ALTER TABLE invoice_approvals DROP CONSTRAINT %I', c);
  END IF;
END $$;

ALTER TABLE invoice_approvals
  ADD CONSTRAINT chk_invoice_approvals_decision
    CHECK (decision IN ('approved', 'partial_approved', 'amount_adjusted',
                        'rejected', 'revision_requested',
                        'clarification_requested', 'on_hold', 'hold_released')),
  ALTER COLUMN decided_at SET DEFAULT clock_timestamp();

COMMENT ON COLUMN invoice_approvals.decision IS 'approved | partial_approved | amount_adjusted | rejected | revision_requested | clarification_requested (no status change) | on_hold | hold_released (resumes review).';

CREATE OR REPLACE FUNCTION fn_invoice_approval_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_inv        RECORD;
  v_s          RECORD;
  v_reset      TIMESTAMPTZ;
  v_approval   BOOLEAN;
  v_prior      BOOLEAN;
  v_role       TEXT;
  v_req        TEXT;
  v_acct       RECORD;
BEGIN
  SELECT id, organization_id, status, payable_amount, vendor_bank_account_id, bank_account_changed
    INTO v_inv
    FROM public.invoices
   WHERE id = NEW.invoice_id
     FOR UPDATE;

  IF v_inv.status NOT IN ('submitted', 'pm_approved', 'cost_approved', 'on_hold') THEN
    RAISE EXCEPTION 'Invoice is not under review (status: %)', v_inv.status USING ERRCODE = 'PT409';
  END IF;

  IF NOT (NEW.stage = ANY (public.fn_member_invoice_stages(v_inv.organization_id, NEW.decided_by))) THEN
    RAISE EXCEPTION 'This user is not authorised to decide at the % stage', NEW.stage
      USING ERRCODE = 'PT403';
  END IF;

  IF NEW.decision = 'hold_released' AND v_inv.status <> 'on_hold' THEN
    RAISE EXCEPTION 'The invoice is not on hold' USING ERRCODE = 'PT409';
  END IF;
  IF v_inv.status = 'on_hold'
     AND NEW.decision NOT IN ('hold_released', 'rejected', 'revision_requested', 'clarification_requested') THEN
    RAISE EXCEPTION 'Release the hold before approving' USING ERRCODE = 'PT409';
  END IF;

  v_approval := NEW.decision IN ('approved', 'partial_approved', 'amount_adjusted');
  IF NOT v_approval THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(MAX(decided_at), '-infinity'::timestamptz) INTO v_reset
    FROM public.invoice_approvals
   WHERE invoice_id = NEW.invoice_id AND decision IN ('rejected', 'revision_requested');

  -- Stage order: cost_control needs a pm approval, finance needs a cost_control approval.
  IF NEW.stage IN ('cost_control', 'finance') THEN
    SELECT EXISTS (SELECT 1 FROM public.invoice_approvals
                    WHERE invoice_id = NEW.invoice_id
                      AND stage = CASE NEW.stage WHEN 'cost_control' THEN 'pm' ELSE 'cost_control' END
                      AND decision IN ('approved', 'partial_approved', 'amount_adjusted')
                      AND decided_at > v_reset)
      INTO v_prior;
    IF NOT v_prior THEN
      RAISE EXCEPTION 'The % stage needs a prior approval at the % stage', NEW.stage,
        CASE NEW.stage WHEN 'cost_control' THEN 'pm' ELSE 'cost_control' END
        USING ERRCODE = 'PT409';
    END IF;
  END IF;

  IF NEW.approved_amount IS NOT NULL AND NEW.approved_amount > v_inv.payable_amount THEN
    RAISE EXCEPTION 'Approved amount % exceeds the invoice payable amount %',
      NEW.approved_amount, v_inv.payable_amount USING ERRCODE = 'PT422';
  END IF;

  SELECT invoice_distinct_approvers, require_verified_bank_account INTO v_s
    FROM public.organization_settings WHERE organization_id = v_inv.organization_id;

  IF v_s.invoice_distinct_approvers AND EXISTS (
       SELECT 1 FROM public.invoice_approvals
        WHERE invoice_id = NEW.invoice_id
          AND decided_by = NEW.decided_by
          AND decision IN ('approved', 'partial_approved', 'amount_adjusted')
          AND decided_at > v_reset) THEN
    RAISE EXCEPTION 'The same person cannot approve more than one stage of an invoice'
      USING ERRCODE = 'PT403';
  END IF;

  IF NEW.stage = 'finance' THEN
    -- Amount tiers: a large invoice needs an admin at the final approval.
    v_req := public.fn_tier_required_role(v_inv.organization_id,
                                          COALESCE(NEW.approved_amount, v_inv.payable_amount));
    IF v_req = 'admin' THEN
      SELECT role INTO v_role FROM public.memberships
       WHERE organization_id = v_inv.organization_id AND user_id = NEW.decided_by AND is_active = TRUE;
      IF v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'This amount needs approval by an administrator' USING ERRCODE = 'PT403';
      END IF;
    END IF;

    IF v_s.require_verified_bank_account THEN
      SELECT status INTO v_acct FROM public.vendor_bank_accounts
       WHERE id = v_inv.vendor_bank_account_id;
      IF v_inv.vendor_bank_account_id IS NULL OR v_acct.status IS DISTINCT FROM 'verified' THEN
        RAISE EXCEPTION 'The invoice must reference a verified vendor bank account before it is approved for payment'
          USING ERRCODE = 'PT422';
      END IF;
    END IF;

    IF v_inv.bank_account_changed AND btrim(COALESCE(NEW.notes, '')) = '' THEN
      RAISE EXCEPTION 'The bank account differs from the previous invoice: record in the notes how the change was confirmed'
        USING ERRCODE = 'PT422';
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_invoice_approvals_rules
  BEFORE INSERT ON invoice_approvals
  FOR EACH ROW EXECUTE FUNCTION fn_invoice_approval_rules();

-- The decision row drives the invoice: status and approved amounts are set here.
CREATE OR REPLACE FUNCTION fn_invoice_approval_apply()
RETURNS TRIGGER AS $$
DECLARE
  v_inv     RECORD;
  v_reset   TIMESTAMPTZ;
  v_status  TEXT;
  v_amount  NUMERIC;
  v_ratio   NUMERIC;
BEGIN
  IF NEW.decision = 'clarification_requested' THEN
    RETURN NEW;
  END IF;

  SELECT id, status, gross_amount, retention_amount, payable_amount
    INTO v_inv FROM public.invoices WHERE id = NEW.invoice_id;

  SELECT COALESCE(MAX(decided_at), '-infinity'::timestamptz) INTO v_reset
    FROM public.invoice_approvals
   WHERE invoice_id = NEW.invoice_id AND decision IN ('rejected', 'revision_requested');

  IF NEW.decision = 'rejected' THEN
    v_status := 'rejected';
  ELSIF NEW.decision = 'revision_requested' THEN
    v_status := 'revision_requested';
  ELSIF NEW.decision = 'on_hold' THEN
    v_status := 'on_hold';
  ELSE
    -- approvals and hold release: the highest stage approved since the last reset
    SELECT CASE WHEN bool_or(stage = 'finance')      THEN 'approved_for_payment'
                WHEN bool_or(stage = 'cost_control') THEN 'cost_approved'
                WHEN bool_or(stage = 'pm')           THEN 'pm_approved'
                ELSE 'submitted' END
      INTO v_status
      FROM public.invoice_approvals
     WHERE invoice_id = NEW.invoice_id
       AND decided_at > v_reset
       AND decision IN ('approved', 'partial_approved', 'amount_adjusted');
  END IF;

  PERFORM set_config('app.invoice_transition', 'on', true);

  IF v_status = 'approved_for_payment' THEN
    -- Final amount: finance's own figure, else the latest recommendation, else the full payable.
    v_amount := CASE
      WHEN NEW.decision IN ('partial_approved', 'amount_adjusted') THEN NEW.approved_amount
      ELSE COALESCE((SELECT approved_amount FROM public.invoice_approvals
                      WHERE invoice_id = NEW.invoice_id
                        AND decided_at > v_reset
                        AND approved_amount IS NOT NULL
                        AND decision IN ('partial_approved', 'amount_adjusted')
                      ORDER BY decided_at DESC LIMIT 1),
                    v_inv.payable_amount)
    END;
    v_ratio := CASE WHEN v_inv.payable_amount = 0 THEN 1 ELSE v_amount / v_inv.payable_amount END;
    UPDATE public.invoices
       SET status                    = v_status,
           approved_payable_amount   = v_amount,
           approved_gross_amount     = ROUND(v_inv.gross_amount     * v_ratio, 2),
           approved_retention_amount = ROUND(v_inv.retention_amount * v_ratio, 2)
     WHERE id = NEW.invoice_id;
  ELSIF v_status IS DISTINCT FROM v_inv.status THEN
    UPDATE public.invoices SET status = v_status WHERE id = NEW.invoice_id;
  END IF;

  PERFORM set_config('app.invoice_transition', 'off', true);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_03_invoice_approvals_apply
  AFTER INSERT ON invoice_approvals
  FOR EACH ROW EXECUTE FUNCTION fn_invoice_approval_apply();

CREATE OR REPLACE FUNCTION fn_decide_invoice(
  p_organization_id  UUID,
  p_invoice_id       UUID,
  p_stage            TEXT,
  p_decision         TEXT,
  p_approved_amount  NUMERIC,
  p_notes            TEXT,
  p_decided_by       UUID
)
RETURNS SETOF invoices AS $$
BEGIN
  IF p_invoice_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('invoices', p_invoice_id, p_organization_id);

  INSERT INTO invoice_approvals (organization_id, invoice_id, stage, decision, approved_amount, notes, decided_by)
  VALUES (p_organization_id, p_invoice_id, p_stage, p_decision, p_approved_amount, p_notes, p_decided_by);

  RETURN QUERY SELECT * FROM invoices WHERE id = p_invoice_id;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL   ON FUNCTION fn_decide_invoice(UUID, UUID, TEXT, TEXT, NUMERIC, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_decide_invoice(UUID, UUID, TEXT, TEXT, NUMERIC, TEXT, UUID) TO service_role;


-- ----------------------------------------------------------------------------
-- 11.8  PAYMENTS: currency, and the sync function raises the status flag
-- ----------------------------------------------------------------------------

ALTER TABLE payments ADD COLUMN currency CHAR(3) CHECK (currency ~ '^[A-Z]{3}$');
UPDATE payments p SET currency = i.currency FROM invoices i WHERE i.id = p.invoice_id;
ALTER TABLE payments ALTER COLUMN currency SET NOT NULL;
COMMENT ON COLUMN payments.currency IS 'Must equal the invoice currency.';

CREATE OR REPLACE FUNCTION fn_payment_currency()
RETURNS TRIGGER AS $$
DECLARE
  v_cur CHAR(3);
BEGIN
  SELECT currency INTO v_cur FROM public.invoices WHERE id = NEW.invoice_id;
  NEW.currency := COALESCE(NEW.currency, v_cur);
  IF NEW.currency IS DISTINCT FROM v_cur THEN
    RAISE EXCEPTION 'Payment currency % must match the invoice currency %', NEW.currency, v_cur
      USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_01_payments_currency
  BEFORE INSERT ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_payment_currency();

CREATE OR REPLACE FUNCTION fn_sync_invoice_payment_status()
RETURNS TRIGGER AS $$
DECLARE
  v_inv     RECORD;
  v_total   NUMERIC;
  v_target  TEXT;
BEGIN
  SELECT id, status, payable_amount, approved_payable_amount
    INTO v_inv
    FROM public.invoices
   WHERE id = NEW.invoice_id;

  IF v_inv.status NOT IN ('approved_for_payment', 'partially_paid', 'paid') THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE(SUM(amount_paid), 0) INTO v_total
    FROM public.payments
   WHERE invoice_id = NEW.invoice_id AND status = 'confirmed';

  v_target := CASE
    WHEN v_total >= COALESCE(v_inv.approved_payable_amount, v_inv.payable_amount) THEN 'paid'
    WHEN v_total > 0                                                               THEN 'partially_paid'
    ELSE 'approved_for_payment'
  END;

  IF v_target IS DISTINCT FROM v_inv.status THEN
    PERFORM set_config('app.invoice_transition', 'on', true);
    UPDATE public.invoices
       SET status  = v_target,
           paid_at = CASE WHEN v_target = 'paid' THEN NOW() ELSE NULL END
     WHERE id = NEW.invoice_id;
    PERFORM set_config('app.invoice_transition', 'off', true);
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;


-- ----------------------------------------------------------------------------
-- 11.9  CHANGE ORDERS  (CHILD of contracts)
-- ----------------------------------------------------------------------------
-- The only way to change the amount of an executed contract (see fn_contract_terms).

CREATE TABLE change_orders (
  id                    UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id       UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id           UUID          NOT NULL REFERENCES contracts(id)     ON DELETE RESTRICT,
  change_number         INTEGER       NOT NULL CHECK (change_number > 0),
  title                 VARCHAR(200)  NOT NULL CHECK (btrim(title) <> ''),
  description           TEXT,
  amount_change         DECIMAL(15,2) NOT NULL DEFAULT 0,
  schedule_change_days  INTEGER       NOT NULL DEFAULT 0,
  status                VARCHAR(12)   NOT NULL DEFAULT 'submitted'
                                      CHECK (status IN ('submitted', 'approved', 'rejected', 'cancelled')),
  requested_by          UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  decided_by            UUID          REFERENCES users(id) ON DELETE RESTRICT,
  decided_at            TIMESTAMPTZ,
  decision_notes        TEXT,
  created_at            TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at            TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_change_orders_number UNIQUE (contract_id, change_number),
  CONSTRAINT chk_change_orders_nonzero
    CHECK (amount_change <> 0 OR schedule_change_days <> 0),
  CONSTRAINT chk_change_orders_decided
    CHECK (status IN ('submitted', 'cancelled') OR (decided_by IS NOT NULL AND decided_at IS NOT NULL)),
  CONSTRAINT chk_change_orders_reject_reason
    CHECK (status <> 'rejected' OR btrim(COALESCE(decision_notes, '')) <> '')
);
COMMENT ON TABLE  change_orders               IS 'Approved/rejected variations to a contract amount and end date. CHILD of contracts. Approval applies the change to the contract atomically (fn_decide_change_order).';
COMMENT ON COLUMN change_orders.amount_change IS 'Signed: positive increases the contract, negative decreases it.';
CREATE INDEX idx_change_orders_contract ON change_orders (contract_id);
CREATE INDEX idx_change_orders_org      ON change_orders (organization_id, status);

CREATE OR REPLACE FUNCTION fn_change_order_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.contract_id            IS DISTINCT FROM OLD.contract_id
     OR NEW.change_number       IS DISTINCT FROM OLD.change_number
     OR NEW.amount_change       IS DISTINCT FROM OLD.amount_change
     OR NEW.schedule_change_days IS DISTINCT FROM OLD.schedule_change_days
     OR NEW.requested_by        IS DISTINCT FROM OLD.requested_by THEN
    RAISE EXCEPTION 'A change order cannot be edited: cancel it and raise a new one' USING ERRCODE = 'PT409';
  END IF;
  IF OLD.status <> 'submitted' AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION 'A % change order is final', OLD.status USING ERRCODE = 'PT409';
  END IF;
  IF NEW.status = 'approved' AND OLD.status <> 'approved'
     AND COALESCE(current_setting('app.change_order_apply', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Change orders are approved through fn_decide_change_order' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, contract_id ON change_orders
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('contracts', 'contract_id');
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON change_orders
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_requested_by
  BEFORE INSERT OR UPDATE OF requested_by ON change_orders
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('requested_by');
CREATE TRIGGER trg_03_org_member_decided_by
  BEFORE INSERT OR UPDATE OF decided_by ON change_orders
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('decided_by');
CREATE TRIGGER trg_02_change_orders_guard
  BEFORE UPDATE ON change_orders
  FOR EACH ROW EXECUTE FUNCTION fn_change_order_guard();
CREATE TRIGGER trg_change_orders_updated_at
  BEFORE UPDATE ON change_orders FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

CREATE OR REPLACE FUNCTION fn_create_change_order(
  p_organization_id      UUID,
  p_contract_id          UUID,
  p_title                TEXT,
  p_description          TEXT,
  p_amount_change        NUMERIC,
  p_schedule_change_days INTEGER,
  p_requested_by         UUID
)
RETURNS SETOF change_orders AS $$
DECLARE
  v_c       contracts;
  v_next    INTEGER;
  v_result  change_orders;
BEGIN
  IF p_contract_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('contracts', p_contract_id, p_organization_id);

  SELECT * INTO v_c FROM contracts WHERE id = p_contract_id FOR UPDATE;
  IF v_c.status NOT IN ('executed', 'active') THEN
    RAISE EXCEPTION 'Change orders apply to executed or active contracts (status: %)', v_c.status
      USING ERRCODE = 'PT409';
  END IF;

  SELECT COALESCE(MAX(change_number), 0) + 1 INTO v_next
    FROM change_orders WHERE contract_id = p_contract_id;

  INSERT INTO change_orders (organization_id, contract_id, change_number, title, description,
                             amount_change, schedule_change_days, requested_by)
  VALUES (p_organization_id, p_contract_id, v_next, p_title, p_description,
          COALESCE(round(p_amount_change, 2), 0), COALESCE(p_schedule_change_days, 0), p_requested_by)
  RETURNING * INTO v_result;

  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_decide_change_order(
  p_organization_id  UUID,
  p_change_order_id  UUID,
  p_decision         TEXT,
  p_notes            TEXT,
  p_decided_by       UUID
)
RETURNS SETOF change_orders AS $$
DECLARE
  v_co      change_orders;
  v_c       contracts;
  v_req     TEXT;
  v_role    TEXT;
  v_new     NUMERIC;
  v_result  change_orders;
BEGIN
  IF p_change_order_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('change_orders', p_change_order_id, p_organization_id);
  IF p_decision NOT IN ('approved', 'rejected', 'cancelled') THEN
    RAISE EXCEPTION 'Decision must be approved, rejected or cancelled' USING ERRCODE = 'PT422';
  END IF;

  SELECT * INTO v_co FROM change_orders WHERE id = p_change_order_id FOR UPDATE;
  IF v_co.status <> 'submitted' THEN
    RAISE EXCEPTION 'The change order is already %', v_co.status USING ERRCODE = 'PT409';
  END IF;

  IF p_decision = 'approved' THEN
    SELECT * INTO v_c FROM contracts WHERE id = v_co.contract_id FOR UPDATE;
    IF v_c.status NOT IN ('executed', 'active') THEN
      RAISE EXCEPTION 'Contract is not open for change orders (status: %)', v_c.status USING ERRCODE = 'PT409';
    END IF;

    v_req := fn_tier_required_role(p_organization_id, abs(v_co.amount_change));
    IF v_req = 'admin' THEN
      SELECT role INTO v_role FROM memberships
       WHERE organization_id = p_organization_id AND user_id = p_decided_by AND is_active = TRUE;
      IF v_role IS DISTINCT FROM 'admin' THEN
        RAISE EXCEPTION 'This amount needs approval by an administrator' USING ERRCODE = 'PT403';
      END IF;
    END IF;

    v_new := v_c.contract_amount + v_co.amount_change;
    IF v_new < 0 THEN
      RAISE EXCEPTION 'The change order would make the contract amount negative' USING ERRCODE = 'PT422';
    END IF;

    PERFORM set_config('app.contract_amount_change', 'on', true);
    UPDATE contracts
       SET contract_amount = v_new,
           end_date        = CASE WHEN end_date IS NOT NULL THEN end_date + v_co.schedule_change_days ELSE end_date END
     WHERE id = v_c.id;
    PERFORM set_config('app.contract_amount_change', 'off', true);

    PERFORM set_config('app.change_order_apply', 'on', true);
  END IF;

  UPDATE change_orders
     SET status         = p_decision,
         decided_by     = p_decided_by,
         decided_at     = NOW(),
         decision_notes = p_notes
   WHERE id = p_change_order_id
   RETURNING * INTO v_result;

  PERFORM set_config('app.change_order_apply', 'off', true);
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_create_change_order(UUID, UUID, TEXT, TEXT, NUMERIC, INTEGER, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_decide_change_order(UUID, UUID, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_create_change_order(UUID, UUID, TEXT, TEXT, NUMERIC, INTEGER, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_decide_change_order(UUID, UUID, TEXT, TEXT, UUID) TO service_role;


-- ----------------------------------------------------------------------------
-- 11.10  VIEWS: corrected approved cost and retention; change orders; currency
-- ----------------------------------------------------------------------------
-- Same column names and order as v4.2, with new columns appended.
-- approved_cost and retention now use the approved split, so a partial approval
-- no longer overstates cost or retention.

CREATE OR REPLACE VIEW v_contract_financials
WITH (security_invoker = true) AS
SELECT
    c.organization_id,
    c.id                                         AS contract_id,
    c.contract_number,
    c.vendor_id,
    c.task_id,
    t.project_id,
    c.status                                     AS contract_status,
    c.contract_amount                            AS committed_cost,
    COALESCE(i.invoiced_gross, 0)                AS invoiced_amount,
    COALESCE(i.approved_gross, 0)                AS approved_cost,
    COALESCE(i.approved_payable, 0)              AS approved_payable,
    COALESCE(p.paid, 0)                          AS paid_cost,
    COALESCE(i.approved_payable, 0) - COALESCE(p.paid, 0)           AS outstanding_payable,
    COALESCE(i.retention_withheld, 0) - COALESCE(i.retention_released, 0) AS retention_held,
    c.contract_amount - COALESCE(i.approved_gross, 0)               AS remaining_contract_value,
    c.original_contract_amount,
    COALESCE(co.change_total, 0)                 AS change_order_total,
    COALESCE(ms.certified, 0)                    AS certified_amount,
    c.currency
FROM contracts c
JOIN tasks t ON t.id = c.task_id
LEFT JOIN LATERAL (
    SELECT
      SUM(gross_amount) FILTER (WHERE invoice_type IN ('progress','final'))               AS invoiced_gross,
      SUM(approved_gross_amount) FILTER (WHERE invoice_type IN ('progress','final')
                                  AND status IN ('approved_for_payment','partially_paid','paid')) AS approved_gross,
      SUM(approved_payable_amount) FILTER (WHERE status IN ('approved_for_payment','partially_paid','paid')) AS approved_payable,
      SUM(approved_retention_amount) FILTER (WHERE invoice_type IN ('progress','final')
                                      AND status IN ('approved_for_payment','partially_paid','paid')) AS retention_withheld,
      SUM(approved_gross_amount) FILTER (WHERE invoice_type = 'retention_release'
                                  AND status IN ('approved_for_payment','partially_paid','paid')) AS retention_released
      FROM invoices
     WHERE contract_id = c.id
       AND deleted_at IS NULL
       AND status NOT IN ('rejected','cancelled')
) i ON TRUE
LEFT JOIN LATERAL (
    SELECT SUM(py.amount_paid) AS paid
      FROM payments py
      JOIN invoices inv ON inv.id = py.invoice_id
     WHERE inv.contract_id = c.id
       AND py.status = 'confirmed'
) p ON TRUE
LEFT JOIN LATERAL (
    SELECT SUM(amount_change) AS change_total
      FROM change_orders
     WHERE contract_id = c.id AND status = 'approved'
) co ON TRUE
LEFT JOIN LATERAL (
    SELECT SUM(certified_amount) AS certified
      FROM milestones
     WHERE contract_id = c.id AND status <> 'cancelled'
) ms ON TRUE
WHERE c.status IN ('executed', 'active', 'completed', 'terminated');

COMMENT ON VIEW v_contract_financials IS 'Per-contract financial position (committed / approved / paid / retention / outstanding), with original amount, approved change orders and certified amount. approved_cost and retention use the approved split (partial approvals are pro-rata). Filter by organization_id.';

-- pending_invitations is appended; has-room now counts invited seats too.
CREATE OR REPLACE VIEW v_organization_entitlements
WITH (security_invoker = true) AS
SELECT
    o.id                         AS organization_id,
    o.status                     AS organization_status,
    s.id                         AS subscription_id,
    p.code                       AS plan_code,
    p.name                       AS plan_name,
    s.status                     AS subscription_status,
    s.trial_ends_at,
    s.current_period_end,
    COALESCE(p.limits,   '{}'::jsonb) AS limits,
    COALESCE(p.features, '{}'::jsonb) AS features,
    (SELECT COUNT(*) FROM memberships m
      WHERE m.organization_id = o.id AND m.is_active = TRUE)                       AS active_members,
    (SELECT COUNT(*) FROM projects pr
      WHERE pr.organization_id = o.id AND pr.deleted_at IS NULL AND pr.archived_at IS NULL) AS active_projects,
    (SELECT COUNT(*) FROM vendors v
      WHERE v.organization_id = o.id AND v.deleted_at IS NULL)                     AS vendors,
    (o.status = 'active'
     AND s.id IS NOT NULL
     AND (s.status IN ('active', 'past_due')
          OR (s.status = 'trialing' AND (s.trial_ends_at IS NULL OR s.trial_ends_at > NOW()))))
                                 AS is_entitled,
    (SELECT COUNT(*) FROM organization_invitations oi
      WHERE oi.organization_id = o.id AND oi.status = 'pending' AND oi.expires_at > NOW()) AS pending_invitations
FROM organizations o
LEFT JOIN subscriptions s
       ON s.organization_id = o.id
      AND s.status IN ('trialing', 'active', 'past_due', 'paused')
LEFT JOIN plans p ON p.id = s.plan_id
WHERE o.deleted_at IS NULL;

CREATE OR REPLACE FUNCTION fn_org_has_room(p_organization_id UUID, p_resource TEXT)
RETURNS BOOLEAN AS $$
DECLARE
  e        RECORD;
  v_limit  NUMERIC;
  v_used   BIGINT;
BEGIN
  IF p_resource NOT IN ('members', 'active_projects', 'vendors') THEN
    RAISE EXCEPTION 'Unknown resource: %', p_resource USING ERRCODE = 'PT422';
  END IF;
  SELECT * INTO e FROM public.v_organization_entitlements WHERE organization_id = p_organization_id;
  IF NOT FOUND OR e.is_entitled IS NOT TRUE THEN
    RETURN FALSE;
  END IF;
  v_limit := NULLIF(e.limits ->> ('max_' || p_resource), '')::numeric;
  IF v_limit IS NULL THEN
    RETURN TRUE;
  END IF;
  v_used := CASE p_resource
              WHEN 'members'         THEN e.active_members + e.pending_invitations
              WHEN 'active_projects' THEN e.active_projects
              ELSE e.vendors
            END;
  RETURN v_used < v_limit;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;


-- ----------------------------------------------------------------------------
-- 11.11  SUBSCRIPTIONS: automatic trial, webhook inbox, plan privileges
-- ----------------------------------------------------------------------------

ALTER TABLE plans
  ADD COLUMN is_default_trial BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN trial_days       INTEGER NOT NULL DEFAULT 14 CHECK (trial_days >= 0);
COMMENT ON COLUMN plans.is_default_trial IS 'The plan every new organization starts a trial on. At most one plan.';
CREATE UNIQUE INDEX uq_plans_one_default_trial ON plans (is_default_trial) WHERE is_default_trial;
UPDATE plans SET is_default_trial = TRUE WHERE code = 'pro';       -- placeholder choice: confirm

CREATE OR REPLACE FUNCTION fn_create_trial_subscription()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO subscriptions (organization_id, plan_id, status, billing_provider, trial_ends_at)
  SELECT NEW.id, p.id, 'trialing', 'manual', NOW() + make_interval(days => p.trial_days)
    FROM plans p
   WHERE p.is_default_trial AND p.is_active
     AND NOT EXISTS (SELECT 1 FROM subscriptions s
                      WHERE s.organization_id = NEW.id
                        AND s.status IN ('trialing', 'active', 'past_due', 'paused'));
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_organizations_create_trial
  AFTER INSERT ON organizations
  FOR EACH ROW EXECUTE FUNCTION fn_create_trial_subscription();

-- Organizations that already exist without a live subscription are kept working:
-- an active, manually-billed Enterprise subscription (no limits). Review and
-- change these rows if any of them should be on a different plan.
INSERT INTO subscriptions (organization_id, plan_id, status, billing_provider)
SELECT o.id, p.id, 'active', 'manual'
  FROM organizations o
  JOIN plans p ON p.code = 'enterprise'
 WHERE o.deleted_at IS NULL
   AND NOT EXISTS (SELECT 1 FROM subscriptions s
                    WHERE s.organization_id = o.id
                      AND s.status IN ('trialing', 'active', 'past_due', 'paused'));

-- Webhook inbox: lets an event be stored before its organization is known.
-- Platform table (no organization_id), backend only. Once the organization is
-- resolved the event is also written to billing_events.
CREATE TABLE billing_webhook_inbox (
  id                       UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  billing_provider         VARCHAR(20)   NOT NULL CHECK (billing_provider IN ('stripe', 'paddle')),
  provider_event_id        VARCHAR(255)  NOT NULL,
  event_type               VARCHAR(100)  NOT NULL,
  payload                  JSONB,
  matched_organization_id  UUID          REFERENCES organizations(id) ON DELETE SET NULL,
  status                   VARCHAR(12)   NOT NULL DEFAULT 'received'
                                         CHECK (status IN ('received', 'processed', 'ignored', 'failed')),
  error                    TEXT,
  received_at              TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  processed_at             TIMESTAMPTZ,
  payload_purged_at        TIMESTAMPTZ,
  CONSTRAINT uq_billing_inbox_provider_event UNIQUE (billing_provider, provider_event_id)
);
COMMENT ON TABLE billing_webhook_inbox IS 'Raw billing-provider webhooks, stored before the organization is known (idempotent on provider event id). GLOBAL (no organization_id); service_role only.';
CREATE INDEX idx_billing_inbox_status ON billing_webhook_inbox (status, received_at);

-- Payloads can hold customer data: blank them after a retention window.
CREATE OR REPLACE FUNCTION fn_purge_billing_payloads(p_older_than_days INTEGER DEFAULT 90)
RETURNS INTEGER AS $$
DECLARE
  v_a INTEGER;
  v_b INTEGER;
BEGIN
  UPDATE billing_webhook_inbox
     SET payload = NULL, payload_purged_at = NOW()
   WHERE payload IS NOT NULL AND received_at < NOW() - make_interval(days => p_older_than_days);
  GET DIAGNOSTICS v_a = ROW_COUNT;
  UPDATE billing_events
     SET payload = NULL
   WHERE payload IS NOT NULL AND created_at < NOW() - make_interval(days => p_older_than_days);
  GET DIAGNOSTICS v_b = ROW_COUNT;
  RETURN v_a + v_b;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_purge_billing_payloads(INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_purge_billing_payloads(INTEGER) TO service_role;

-- Clients read plans, but not the provider price ids.
REVOKE SELECT ON plans FROM authenticated;
GRANT SELECT (id, code, name, price_monthly_cents, price_yearly_cents, currency,
              limits, features, is_active, sort_order, created_at, updated_at)
  ON plans TO authenticated;


-- ----------------------------------------------------------------------------
-- 11.12  PLAN-LIMIT ENFORCEMENT
-- ----------------------------------------------------------------------------
-- Limits come from the organization's live subscription (plans.limits). A
-- missing limit, or no subscription, means no cap here: whether an organization
-- is entitled at all stays a backend check (v_organization_entitlements).
-- Members are checked when an invitation is created (active + pending) and when
-- a membership becomes active (active only, because the accepted invitation was
-- already counted). An advisory lock closes the count-then-insert race.

CREATE OR REPLACE FUNCTION fn_plan_limit(p_org UUID, p_key TEXT)
RETURNS NUMERIC AS $$
  SELECT NULLIF(p.limits ->> p_key, '')::numeric
    FROM public.subscriptions s
    JOIN public.plans p ON p.id = s.plan_id
   WHERE s.organization_id = p_org
     AND s.status IN ('trialing', 'active', 'past_due', 'paused')
   LIMIT 1;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_enforce_plan_limit()
RETURNS TRIGGER AS $$
DECLARE
  v_resource   TEXT := TG_ARGV[0];
  v_key        TEXT;
  v_activating BOOLEAN;
  v_limit      NUMERIC;
  v_used       BIGINT;
BEGIN
  IF v_resource = 'members' THEN
    v_key := 'max_members';
    v_activating := NEW.is_active AND (TG_OP = 'INSERT' OR NOT OLD.is_active);
  ELSIF v_resource = 'invitations' THEN
    v_key := 'max_members';
    v_activating := NEW.status = 'pending' AND (TG_OP = 'INSERT' OR OLD.status <> 'pending');
  ELSIF v_resource = 'active_projects' THEN
    v_key := 'max_active_projects';
    v_activating := NEW.deleted_at IS NULL AND NEW.archived_at IS NULL
                    AND (TG_OP = 'INSERT' OR OLD.deleted_at IS NOT NULL OR OLD.archived_at IS NOT NULL);
  ELSE
    v_key := 'max_vendors';
    v_activating := NEW.deleted_at IS NULL AND (TG_OP = 'INSERT' OR OLD.deleted_at IS NOT NULL);
  END IF;

  IF NOT v_activating THEN
    RETURN NEW;
  END IF;

  v_limit := public.fn_plan_limit(NEW.organization_id, v_key);
  IF v_limit IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(NEW.organization_id::text || ':' || v_key, 0));

  v_used := CASE v_resource
    WHEN 'members' THEN
      (SELECT COUNT(*) FROM public.memberships
        WHERE organization_id = NEW.organization_id AND is_active = TRUE AND id <> NEW.id)
    WHEN 'invitations' THEN
      (SELECT COUNT(*) FROM public.memberships
        WHERE organization_id = NEW.organization_id AND is_active = TRUE)
      + (SELECT COUNT(*) FROM public.organization_invitations
          WHERE organization_id = NEW.organization_id AND status = 'pending'
            AND expires_at > NOW() AND id <> NEW.id)
    WHEN 'active_projects' THEN
      (SELECT COUNT(*) FROM public.projects
        WHERE organization_id = NEW.organization_id AND deleted_at IS NULL AND archived_at IS NULL
          AND id <> NEW.id)
    ELSE
      (SELECT COUNT(*) FROM public.vendors
        WHERE organization_id = NEW.organization_id AND deleted_at IS NULL AND id <> NEW.id)
  END;

  IF v_used >= v_limit THEN
    RAISE EXCEPTION 'Plan limit reached: the current plan allows % (%)', v_limit::bigint, v_key
      USING ERRCODE = 'PT402';
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_05_plan_limit
  BEFORE INSERT OR UPDATE OF is_active ON memberships
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_plan_limit('members');
CREATE TRIGGER trg_05_plan_limit
  BEFORE INSERT OR UPDATE OF status ON organization_invitations
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_plan_limit('invitations');
CREATE TRIGGER trg_05_plan_limit
  BEFORE INSERT OR UPDATE OF archived_at, deleted_at ON projects
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_plan_limit('active_projects');
CREATE TRIGGER trg_05_plan_limit
  BEFORE INSERT OR UPDATE OF deleted_at ON vendors
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_plan_limit('vendors');


-- ----------------------------------------------------------------------------
-- 11.13  RLS AND PRIVILEGES for the new objects
-- ----------------------------------------------------------------------------

ALTER TABLE vendor_bank_accounts ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON vendor_bank_accounts
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT fn_user_org_ids()));

ALTER TABLE change_orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON change_orders
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT fn_user_org_ids()));

ALTER TABLE organization_settings_history ENABLE ROW LEVEL SECURITY;
CREATE POLICY admin_read ON organization_settings_history
  FOR SELECT TO authenticated
  USING (organization_id IN (SELECT fn_user_admin_org_ids()));

ALTER TABLE billing_webhook_inbox ENABLE ROW LEVEL SECURITY;      -- no policy: backend only

-- Clients: read-only; the secret reference on bank accounts stays hidden.
GRANT SELECT ON change_orders, organization_settings_history TO authenticated;
GRANT SELECT (id, organization_id, vendor_id, holder_name, bank_name, account_last4, status,
              verified_by, verified_at, verification_method, created_at, updated_at)
  ON vendor_bank_accounts TO authenticated;

-- Backend: no DELETE on money rows (v4.2 granted it).
GRANT SELECT, INSERT, UPDATE ON vendor_bank_accounts, change_orders TO service_role;
GRANT SELECT                 ON organization_settings_history       TO service_role;
GRANT SELECT, INSERT, UPDATE ON billing_webhook_inbox               TO service_role;
REVOKE DELETE, TRUNCATE ON payments, invoices, invoice_approvals FROM service_role, authenticated, anon;
GRANT SELECT ON v_contract_financials, v_organization_entitlements TO authenticated, service_role;


-- ============================================================================
-- SECTION 12: v4.4 BUDGETS AND COST CODES
-- ============================================================================
-- Adds the budget side of the financial arm so Budget / Committed / Approved /
-- Paid can be read together at cost-code and project level.
--   12.1  cost_codes          (ROOT)   tenant-editable hierarchy, seeded per organization
--   12.2  budgets             (CHILD of projects)   one budget per project
--   12.3  budget_lines        (CHILD of budgets)    original amount per cost code
--   12.4  budget_adjustments  (CHILD of budget_lines, append-only)  transfers, contingency, funding
--   12.5  contract_budget_allocations (CHILD of contracts)  which budget lines a contract commits
--   12.6  RPCs: fn_approve_budget, fn_transfer_budget, fn_adjust_budget, fn_budget_line_available
--   12.7  Views: v_budget_line_status, v_project_financials
--   12.8  RLS and privileges
--
-- Model (matches the product flow document):
--   original  = line amount when the budget is approved (frozen)
--   revised   = original + adjustments (transfers, contingency use, funding)
--   committed = contract amounts allocated to the line (executed / active / completed)
--   reserved  = allocations on contracts not yet executed (they use budget but are not committed)
--   approved cost and paid cost = the contract's figures spread over its lines in
--               proportion to the allocation (a contract allocated 60/40 across two
--               lines shows 60% / 40% of its approved cost and payments on them)
-- Terminated contracts are excluded from line roll-ups.
-- Control: organization_settings.budget_control_mode = 'block' (default) rejects an
-- allocation that would push a line's committed + reserved above its revised
-- amount, or an adjustment that would drop revised below it. 'allow' and 'warn'
-- do not block in the database ('warn' is for the backend to surface).
-- ============================================================================

ALTER TABLE organization_settings
  ADD COLUMN budget_control_mode VARCHAR(10) NOT NULL DEFAULT 'block'
    CHECK (budget_control_mode IN ('allow', 'warn', 'block'));
COMMENT ON COLUMN organization_settings.budget_control_mode IS 'block = the database rejects allocations above a line''s revised budget; warn / allow = no database block (warn is surfaced by the backend).';


-- ----------------------------------------------------------------------------
-- 12.1  COST CODES  (ROOT)
-- ----------------------------------------------------------------------------

CREATE TABLE cost_codes (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  code             VARCHAR(30)   NOT NULL CHECK (btrim(code) <> ''),
  name             VARCHAR(200)  NOT NULL CHECK (btrim(name) <> ''),
  parent_id        UUID          REFERENCES cost_codes(id) ON DELETE RESTRICT,
  level            SMALLINT      NOT NULL DEFAULT 1 CHECK (level BETWEEN 1 AND 6),
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at       TIMESTAMPTZ
);
COMMENT ON TABLE  cost_codes       IS 'Cost-code hierarchy (up to 6 levels), editable per organization. Seeded with ten top-level codes when an organization is created.';
COMMENT ON COLUMN cost_codes.level IS 'Set by trigger: parent level + 1.';

CREATE UNIQUE INDEX uq_cost_codes_code ON cost_codes (organization_id, lower(code)) WHERE deleted_at IS NULL;
CREATE INDEX idx_cost_codes_org    ON cost_codes (organization_id) WHERE deleted_at IS NULL;
CREATE INDEX idx_cost_codes_parent ON cost_codes (parent_id) WHERE parent_id IS NOT NULL;

CREATE OR REPLACE FUNCTION fn_cost_code_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_parent  RECORD;
  v_cycle   BOOLEAN;
BEGIN
  IF NEW.parent_id IS NULL THEN
    NEW.level := 1;
  ELSE
    SELECT level, deleted_at INTO v_parent FROM public.cost_codes WHERE id = NEW.parent_id;
    IF v_parent.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'The parent cost code is deleted' USING ERRCODE = 'PT422';
    END IF;
    IF v_parent.level >= 6 THEN
      RAISE EXCEPTION 'Cost codes can be at most 6 levels deep' USING ERRCODE = 'PT422';
    END IF;
    NEW.level := v_parent.level + 1;
  END IF;

  IF TG_OP = 'UPDATE' THEN
    IF NEW.parent_id IS DISTINCT FROM OLD.parent_id THEN
      IF NEW.parent_id = NEW.id THEN
        RAISE EXCEPTION 'A cost code cannot be its own parent' USING ERRCODE = 'PT422';
      END IF;
      WITH RECURSIVE anc AS (
        SELECT id, parent_id FROM public.cost_codes WHERE id = NEW.parent_id
        UNION ALL
        SELECT c.id, c.parent_id FROM public.cost_codes c JOIN anc ON c.id = anc.parent_id
      )
      SELECT EXISTS (SELECT 1 FROM anc WHERE id = NEW.id) INTO v_cycle;
      IF v_cycle THEN
        RAISE EXCEPTION 'That move would create a loop in the cost-code tree' USING ERRCODE = 'PT422';
      END IF;
      IF EXISTS (SELECT 1 FROM public.cost_codes WHERE parent_id = NEW.id AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Move or delete the child codes before moving this one' USING ERRCODE = 'PT409';
      END IF;
    END IF;

    IF NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN
      IF EXISTS (SELECT 1 FROM public.cost_codes WHERE parent_id = NEW.id AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Delete the child codes first' USING ERRCODE = 'PT409';
      END IF;
      IF EXISTS (SELECT 1 FROM public.budget_lines WHERE cost_code_id = NEW.id) THEN
        RAISE EXCEPTION 'This cost code is used in a budget: deactivate it instead' USING ERRCODE = 'PT409';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON cost_codes
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_parent_id
  BEFORE INSERT OR UPDATE OF organization_id, parent_id ON cost_codes
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('cost_codes', 'parent_id');
CREATE TRIGGER trg_02_cost_code_rules
  BEFORE INSERT OR UPDATE ON cost_codes
  FOR EACH ROW EXECUTE FUNCTION fn_cost_code_rules();
CREATE TRIGGER trg_cost_codes_updated_at
  BEFORE UPDATE ON cost_codes FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();

-- Default structure for every new organization (editable afterwards).
CREATE OR REPLACE FUNCTION fn_seed_cost_codes(p_org UUID)
RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.cost_codes WHERE organization_id = p_org) THEN
    RETURN;
  END IF;
  INSERT INTO public.cost_codes (organization_id, code, name)
  SELECT p_org, c.code, c.name FROM (VALUES
    ('01', 'Land Acquisition'),
    ('02', 'Entitlements'),
    ('03', 'Design and Consultants'),
    ('04', 'Horizontal Development'),
    ('05', 'Vertical Construction'),
    ('06', 'Utilities'),
    ('07', 'Sales and Marketing'),
    ('08', 'Financing'),
    ('09', 'Contingency'),
    ('10', 'Closeout')
  ) AS c(code, name);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
REVOKE ALL ON FUNCTION fn_seed_cost_codes(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_seed_cost_codes(UUID) TO service_role;

CREATE OR REPLACE FUNCTION fn_organizations_seed_cost_codes()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_cost_codes(NEW.id);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_organizations_seed_cost_codes
  AFTER INSERT ON organizations
  FOR EACH ROW EXECUTE FUNCTION fn_organizations_seed_cost_codes();

-- Existing organizations.
DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT id FROM organizations LOOP
    PERFORM fn_seed_cost_codes(r.id);
  END LOOP;
END $$;


-- ----------------------------------------------------------------------------
-- 12.2  BUDGETS  (CHILD of projects, one per project)
-- ----------------------------------------------------------------------------

CREATE TABLE budgets (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL UNIQUE REFERENCES projects(id) ON DELETE RESTRICT,
  currency         CHAR(3)       CHECK (currency ~ '^[A-Z]{3}$'),
  status           VARCHAR(10)   NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'approved')),
  approved_by      UUID          REFERENCES users(id) ON DELETE RESTRICT,
  approved_at      TIMESTAMPTZ,
  notes            TEXT,
  created_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_budgets_approved
    CHECK (status = 'draft' OR (approved_by IS NOT NULL AND approved_at IS NOT NULL))
);
COMMENT ON TABLE  budgets          IS 'The project budget (one per project). Lines are edited while draft; approval freezes the original amounts. Later changes are recorded as budget_adjustments.';
COMMENT ON COLUMN budgets.currency IS 'Defaults to the organization currency. Contracts allocated to this budget must use the same currency.';
CREATE INDEX idx_budgets_org ON budgets (organization_id);

CREATE OR REPLACE FUNCTION fn_budget_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'draft' THEN
      RAISE EXCEPTION 'A new budget starts as draft' USING ERRCODE = 'PT422';
    END IF;
    NEW.currency := COALESCE(NEW.currency,
      (SELECT currency FROM public.organization_settings WHERE organization_id = NEW.organization_id));
    RETURN NEW;
  END IF;

  IF NEW.project_id IS DISTINCT FROM OLD.project_id THEN
    RAISE EXCEPTION 'A budget cannot be moved to another project' USING ERRCODE = 'PT409';
  END IF;
  IF OLD.status = 'approved' THEN
    IF NEW.status <> 'approved' OR NEW.currency IS DISTINCT FROM OLD.currency
       OR NEW.approved_by IS DISTINCT FROM OLD.approved_by OR NEW.approved_at IS DISTINCT FROM OLD.approved_at THEN
      RAISE EXCEPTION 'An approved budget is final: record changes as budget adjustments' USING ERRCODE = 'PT409';
    END IF;
  ELSIF NEW.status = 'approved'
        AND COALESCE(current_setting('app.budget_approval', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Budgets are approved through fn_approve_budget' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON budgets
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('projects', 'project_id');
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON budgets
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_budget_rules
  BEFORE INSERT OR UPDATE ON budgets
  FOR EACH ROW EXECUTE FUNCTION fn_budget_rules();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON budgets
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_03_org_member_approved_by
  BEFORE INSERT OR UPDATE OF approved_by ON budgets
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('approved_by');
CREATE TRIGGER trg_budgets_updated_at
  BEFORE UPDATE ON budgets FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();


-- ----------------------------------------------------------------------------
-- 12.3  BUDGET LINES  (CHILD of budgets)
-- ----------------------------------------------------------------------------

CREATE TABLE budget_lines (
  id                    UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id       UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  budget_id             UUID          NOT NULL REFERENCES budgets(id)       ON DELETE RESTRICT,
  cost_code_id          UUID          NOT NULL REFERENCES cost_codes(id)    ON DELETE RESTRICT,
  description           TEXT,
  original_amount       DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (original_amount >= 0),
  forecast_uncommitted  DECIMAL(15,2) CHECK (forecast_uncommitted >= 0),
  created_at            TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at            TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_budget_lines_code UNIQUE (budget_id, cost_code_id)
);
COMMENT ON TABLE  budget_lines                      IS 'One line per cost code in a budget. original_amount is editable while the budget is draft and frozen once it is approved.';
COMMENT ON COLUMN budget_lines.forecast_uncommitted IS 'Forecast cost of work on this line not yet contracted. NULL = assume the remaining revised budget will be spent.';
CREATE INDEX idx_budget_lines_budget ON budget_lines (budget_id);
CREATE INDEX idx_budget_lines_code   ON budget_lines (cost_code_id);

CREATE OR REPLACE FUNCTION fn_budget_line_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_status TEXT;
  v_code   RECORD;
BEGIN
  IF TG_OP = 'DELETE' THEN
    SELECT status INTO v_status FROM public.budgets WHERE id = OLD.budget_id;
    IF v_status = 'approved' THEN
      RAISE EXCEPTION 'Lines of an approved budget cannot be deleted' USING ERRCODE = 'PT409';
    END IF;
    RETURN OLD;
  END IF;

  SELECT status INTO v_status FROM public.budgets WHERE id = NEW.budget_id;

  IF TG_OP = 'INSERT' THEN
    SELECT is_active, deleted_at INTO v_code FROM public.cost_codes WHERE id = NEW.cost_code_id;
    IF v_code.deleted_at IS NOT NULL OR v_code.is_active IS NOT TRUE THEN
      RAISE EXCEPTION 'The cost code is inactive or deleted' USING ERRCODE = 'PT422';
    END IF;
    IF v_status = 'approved' AND NEW.original_amount <> 0 THEN
      RAISE EXCEPTION 'A line added after approval starts at zero: fund it with a budget adjustment'
        USING ERRCODE = 'PT409';
    END IF;
  ELSIF v_status = 'approved'
        AND (NEW.original_amount <> OLD.original_amount
             OR NEW.cost_code_id <> OLD.cost_code_id
             OR NEW.budget_id    <> OLD.budget_id) THEN
    RAISE EXCEPTION 'The original amount of an approved budget is frozen: record a budget adjustment'
      USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, budget_id ON budget_lines
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('budgets', 'budget_id');
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON budget_lines
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_cost_code_id
  BEFORE INSERT OR UPDATE OF organization_id, cost_code_id ON budget_lines
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('cost_codes', 'cost_code_id');
CREATE TRIGGER trg_02_budget_line_rules
  BEFORE INSERT OR UPDATE OR DELETE ON budget_lines
  FOR EACH ROW EXECUTE FUNCTION fn_budget_line_rules();
CREATE TRIGGER trg_budget_lines_updated_at
  BEFORE UPDATE ON budget_lines FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();


-- ----------------------------------------------------------------------------
-- 12.4  BUDGET ADJUSTMENTS  (CHILD of budget_lines, append-only)
-- ----------------------------------------------------------------------------
-- revised = original + sum(adjustments). A transfer is two rows sharing a transfer_id.

CREATE TABLE budget_adjustments (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id)  ON DELETE RESTRICT,
  budget_line_id   UUID          NOT NULL REFERENCES budget_lines(id)   ON DELETE RESTRICT,
  kind             VARCHAR(12)   NOT NULL CHECK (kind IN ('transfer', 'contingency', 'funding', 'change_order', 'correction')),
  amount           DECIMAL(15,2) NOT NULL CHECK (amount <> 0),
  transfer_id      UUID,
  reason           TEXT          NOT NULL CHECK (btrim(reason) <> ''),
  created_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT chk_budget_adj_transfer
    CHECK ((kind IN ('transfer', 'contingency')) = (transfer_id IS NOT NULL))
);
COMMENT ON TABLE budget_adjustments IS 'Signed changes to a line''s budget after approval. Append-only. kind: transfer / contingency (two rows with one transfer_id), funding, change_order, correction.';
CREATE INDEX idx_budget_adj_line     ON budget_adjustments (budget_line_id);
CREATE INDEX idx_budget_adj_transfer ON budget_adjustments (transfer_id) WHERE transfer_id IS NOT NULL;

CREATE OR REPLACE FUNCTION fn_budget_adjustment_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_line     RECORD;
  v_status   TEXT;
  v_adj      NUMERIC;
  v_revised  NUMERIC;
  v_alloc    NUMERIC;
  v_mode     TEXT;
BEGIN
  SELECT id, budget_id, original_amount INTO v_line
    FROM public.budget_lines WHERE id = NEW.budget_line_id FOR UPDATE;
  SELECT status INTO v_status FROM public.budgets WHERE id = v_line.budget_id;
  IF v_status IS DISTINCT FROM 'approved' THEN
    RAISE EXCEPTION 'Adjustments apply to an approved budget; edit the lines of a draft budget directly'
      USING ERRCODE = 'PT409';
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_adj
    FROM public.budget_adjustments WHERE budget_line_id = NEW.budget_line_id;
  v_revised := v_line.original_amount + v_adj + NEW.amount;
  IF v_revised < 0 THEN
    RAISE EXCEPTION 'The line would have a negative budget (%)', v_revised USING ERRCODE = 'PT422';
  END IF;

  IF NEW.amount < 0 THEN
    SELECT budget_control_mode INTO v_mode
      FROM public.organization_settings WHERE organization_id = NEW.organization_id;
    IF v_mode = 'block' THEN
      SELECT COALESCE(SUM(amount), 0) INTO v_alloc
        FROM public.contract_budget_allocations WHERE budget_line_id = NEW.budget_line_id;
      IF v_alloc > v_revised THEN
        RAISE EXCEPTION 'The line has % committed or reserved: its budget cannot drop to %', v_alloc, v_revised
          USING ERRCODE = 'PT422';
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, budget_line_id ON budget_adjustments
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('budget_lines', 'budget_line_id');
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON budget_adjustments
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_budget_adjustment_rules
  BEFORE INSERT ON budget_adjustments
  FOR EACH ROW EXECUTE FUNCTION fn_budget_adjustment_rules();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON budget_adjustments
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_budget_adjustments_append_only
  BEFORE UPDATE OR DELETE ON budget_adjustments
  FOR EACH ROW EXECUTE FUNCTION fn_append_only();


-- ----------------------------------------------------------------------------
-- 12.5  CONTRACT BUDGET ALLOCATIONS  (CHILD of contracts)
-- ----------------------------------------------------------------------------
-- Which budget lines a contract draws on. Allocations may be set from draft
-- (they reserve budget) and set to 0 to release; rows are never deleted.

CREATE TABLE contract_budget_allocations (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id      UUID          NOT NULL REFERENCES contracts(id)     ON DELETE RESTRICT,
  budget_line_id   UUID          NOT NULL REFERENCES budget_lines(id)  ON DELETE RESTRICT,
  amount           DECIMAL(15,2) NOT NULL CHECK (amount >= 0),
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_cba_contract_line UNIQUE (contract_id, budget_line_id)
);
COMMENT ON TABLE contract_budget_allocations IS 'Links a contract to the budget lines it commits. The allocations of a contract may not exceed its contract_amount. Set amount to 0 to release.';
CREATE INDEX idx_cba_line     ON contract_budget_allocations (budget_line_id);
CREATE INDEX idx_cba_contract ON contract_budget_allocations (contract_id);

CREATE OR REPLACE FUNCTION fn_allocation_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_c        RECORD;
  v_line     RECORD;
  v_b        RECORD;
  v_project  UUID;
  v_adj      NUMERIC;
  v_revised  NUMERIC;
  v_alloc    NUMERIC;
  v_total    NUMERIC;
  v_mode     TEXT;
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.contract_id <> OLD.contract_id OR NEW.budget_line_id <> OLD.budget_line_id) THEN
    RAISE EXCEPTION 'An allocation cannot be moved: set it to zero and create a new one' USING ERRCODE = 'PT409';
  END IF;

  SELECT c.id, c.status, c.contract_amount, c.currency, t.project_id
    INTO v_c
    FROM public.contracts c JOIN public.tasks t ON t.id = c.task_id
   WHERE c.id = NEW.contract_id
     FOR UPDATE OF c;
  IF v_c.status IN ('terminated', 'completed') THEN
    RAISE EXCEPTION 'Allocations of a % contract are closed', v_c.status USING ERRCODE = 'PT409';
  END IF;

  SELECT id, budget_id, original_amount INTO v_line
    FROM public.budget_lines WHERE id = NEW.budget_line_id FOR UPDATE;
  SELECT project_id, status, currency INTO v_b FROM public.budgets WHERE id = v_line.budget_id;
  IF v_b.status <> 'approved' THEN
    RAISE EXCEPTION 'Approve the budget before allocating contracts to it' USING ERRCODE = 'PT409';
  END IF;
  IF v_b.project_id IS DISTINCT FROM v_c.project_id THEN
    RAISE EXCEPTION 'The budget line belongs to a different project than the contract' USING ERRCODE = 'PT422';
  END IF;
  IF v_b.currency IS DISTINCT FROM v_c.currency THEN
    RAISE EXCEPTION 'Contract currency % does not match the budget currency %', v_c.currency, v_b.currency
      USING ERRCODE = 'PT422';
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_total
    FROM public.contract_budget_allocations
   WHERE contract_id = NEW.contract_id AND id <> NEW.id;
  IF v_total + NEW.amount > v_c.contract_amount THEN
    RAISE EXCEPTION 'Allocations (%) would exceed the contract amount (%)',
      v_total + NEW.amount, v_c.contract_amount USING ERRCODE = 'PT422';
  END IF;

  SELECT budget_control_mode INTO v_mode
    FROM public.organization_settings WHERE organization_id = NEW.organization_id;
  IF v_mode = 'block' THEN
    SELECT COALESCE(SUM(amount), 0) INTO v_adj
      FROM public.budget_adjustments WHERE budget_line_id = NEW.budget_line_id;
    v_revised := v_line.original_amount + v_adj;
    SELECT COALESCE(SUM(amount), 0) INTO v_alloc
      FROM public.contract_budget_allocations
     WHERE budget_line_id = NEW.budget_line_id AND id <> NEW.id;
    IF v_alloc + NEW.amount > v_revised THEN
      RAISE EXCEPTION 'The line has % of % available; allocating % would exceed its budget',
        v_revised - v_alloc, v_revised, NEW.amount USING ERRCODE = 'PT422';
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, contract_id ON contract_budget_allocations
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('contracts', 'contract_id');
CREATE TRIGGER trg_00_org_freeze
  BEFORE UPDATE OF organization_id ON contract_budget_allocations
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_budget_line_id
  BEFORE INSERT OR UPDATE OF organization_id, budget_line_id ON contract_budget_allocations
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('budget_lines', 'budget_line_id');
CREATE TRIGGER trg_02_allocation_rules
  BEFORE INSERT OR UPDATE ON contract_budget_allocations
  FOR EACH ROW EXECUTE FUNCTION fn_allocation_rules();
CREATE TRIGGER trg_cba_updated_at
  BEFORE UPDATE ON contract_budget_allocations FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON contract_budget_allocations
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();

-- A contract amount cannot fall below what is allocated to budget lines.
CREATE OR REPLACE FUNCTION fn_contract_allocation_floor()
RETURNS TRIGGER AS $$
DECLARE
  v_alloc NUMERIC;
BEGIN
  IF NEW.contract_amount < OLD.contract_amount THEN
    SELECT COALESCE(SUM(amount), 0) INTO v_alloc
      FROM public.contract_budget_allocations WHERE contract_id = NEW.id;
    IF NEW.contract_amount < v_alloc THEN
      RAISE EXCEPTION 'Contract amount % is below the % allocated to budget lines: reduce the allocations first',
        NEW.contract_amount, v_alloc USING ERRCODE = 'PT422';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_03_contracts_allocation_floor
  BEFORE UPDATE OF contract_amount ON contracts
  FOR EACH ROW EXECUTE FUNCTION fn_contract_allocation_floor();


-- ----------------------------------------------------------------------------
-- 12.6  RPCs
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION fn_approve_budget(
  p_organization_id UUID,
  p_budget_id       UUID,
  p_approved_by     UUID
)
RETURNS SETOF budgets AS $$
DECLARE
  v_b       budgets;
  v_total   NUMERIC;
  v_req     TEXT;
  v_role    TEXT;
  v_result  budgets;
BEGIN
  IF p_budget_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('budgets', p_budget_id, p_organization_id);

  SELECT * INTO v_b FROM budgets WHERE id = p_budget_id FOR UPDATE;
  IF v_b.status <> 'draft' THEN
    RAISE EXCEPTION 'The budget is already approved' USING ERRCODE = 'PT409';
  END IF;

  SELECT SUM(original_amount) INTO v_total FROM budget_lines WHERE budget_id = p_budget_id;
  IF v_total IS NULL THEN
    RAISE EXCEPTION 'A budget needs at least one line before it can be approved' USING ERRCODE = 'PT422';
  END IF;

  v_req := fn_tier_required_role(p_organization_id, v_total);
  IF v_req = 'admin' THEN
    SELECT role INTO v_role FROM memberships
     WHERE organization_id = p_organization_id AND user_id = p_approved_by AND is_active = TRUE;
    IF v_role IS DISTINCT FROM 'admin' THEN
      RAISE EXCEPTION 'A budget of this size needs approval by an administrator' USING ERRCODE = 'PT403';
    END IF;
  END IF;

  PERFORM set_config('app.budget_approval', 'on', true);
  UPDATE budgets
     SET status = 'approved', approved_by = p_approved_by, approved_at = NOW()
   WHERE id = p_budget_id
   RETURNING * INTO v_result;
  PERFORM set_config('app.budget_approval', 'off', true);

  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

-- Move budget between two lines of the same budget (transfer), or draw on contingency.
CREATE OR REPLACE FUNCTION fn_transfer_budget(
  p_organization_id UUID,
  p_from_line_id    UUID,
  p_to_line_id      UUID,
  p_amount          NUMERIC,
  p_reason          TEXT,
  p_created_by      UUID,
  p_kind            TEXT DEFAULT 'transfer'
)
RETURNS SETOF budget_adjustments AS $$
DECLARE
  v_from_b  UUID;
  v_to_b    UUID;
  v_tid     UUID := gen_random_uuid();
  v_req     TEXT;
  v_role    TEXT;
BEGIN
  IF p_from_line_id IS NULL OR p_to_line_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('budget_lines', p_from_line_id, p_organization_id);
  PERFORM fn_assert_in_org('budget_lines', p_to_line_id,   p_organization_id);
  IF p_kind NOT IN ('transfer', 'contingency') THEN
    RAISE EXCEPTION 'Kind must be transfer or contingency' USING ERRCODE = 'PT422';
  END IF;
  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'The transfer amount must be positive' USING ERRCODE = 'PT422';
  END IF;
  IF p_from_line_id = p_to_line_id THEN
    RAISE EXCEPTION 'Choose two different lines' USING ERRCODE = 'PT422';
  END IF;

  PERFORM 1 FROM budget_lines WHERE id IN (p_from_line_id, p_to_line_id) ORDER BY id FOR UPDATE;
  SELECT budget_id INTO v_from_b FROM budget_lines WHERE id = p_from_line_id;
  SELECT budget_id INTO v_to_b   FROM budget_lines WHERE id = p_to_line_id;
  IF v_from_b IS DISTINCT FROM v_to_b THEN
    RAISE EXCEPTION 'Both lines must belong to the same budget' USING ERRCODE = 'PT422';
  END IF;

  v_req := fn_tier_required_role(p_organization_id, p_amount);
  IF v_req = 'admin' THEN
    SELECT role INTO v_role FROM memberships
     WHERE organization_id = p_organization_id AND user_id = p_created_by AND is_active = TRUE;
    IF v_role IS DISTINCT FROM 'admin' THEN
      RAISE EXCEPTION 'A transfer of this size needs an administrator' USING ERRCODE = 'PT403';
    END IF;
  END IF;

  INSERT INTO budget_adjustments (organization_id, budget_line_id, kind, amount, transfer_id, reason, created_by)
  VALUES (p_organization_id, p_from_line_id, p_kind, -round(p_amount, 2), v_tid, p_reason, p_created_by),
         (p_organization_id, p_to_line_id,   p_kind,  round(p_amount, 2), v_tid, p_reason, p_created_by);

  RETURN QUERY SELECT * FROM budget_adjustments WHERE transfer_id = v_tid ORDER BY amount;
END;
$$ LANGUAGE plpgsql;

-- Add or remove budget on one line: new funding, a change order's cost, a correction.
CREATE OR REPLACE FUNCTION fn_adjust_budget(
  p_organization_id UUID,
  p_line_id         UUID,
  p_amount          NUMERIC,
  p_kind            TEXT,
  p_reason          TEXT,
  p_created_by      UUID
)
RETURNS SETOF budget_adjustments AS $$
DECLARE
  v_req    TEXT;
  v_role   TEXT;
  v_result budget_adjustments;
BEGIN
  IF p_line_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('budget_lines', p_line_id, p_organization_id);
  IF p_kind NOT IN ('funding', 'change_order', 'correction') THEN
    RAISE EXCEPTION 'Kind must be funding, change_order or correction' USING ERRCODE = 'PT422';
  END IF;
  IF p_amount IS NULL OR p_amount = 0 THEN
    RAISE EXCEPTION 'A non-zero amount is required' USING ERRCODE = 'PT422';
  END IF;

  v_req := fn_tier_required_role(p_organization_id, abs(p_amount));
  IF v_req = 'admin' THEN
    SELECT role INTO v_role FROM memberships
     WHERE organization_id = p_organization_id AND user_id = p_created_by AND is_active = TRUE;
    IF v_role IS DISTINCT FROM 'admin' THEN
      RAISE EXCEPTION 'An adjustment of this size needs an administrator' USING ERRCODE = 'PT403';
    END IF;
  END IF;

  INSERT INTO budget_adjustments (organization_id, budget_line_id, kind, amount, reason, created_by)
  VALUES (p_organization_id, p_line_id, p_kind, round(p_amount, 2), p_reason, p_created_by)
  RETURNING * INTO v_result;
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

-- Budget still free on a line: revised - committed - reserved. For bid-package checks.
CREATE OR REPLACE FUNCTION fn_budget_line_available(p_organization_id UUID, p_line_id UUID)
RETURNS NUMERIC AS $$
DECLARE
  v_orig NUMERIC;
  v_adj  NUMERIC;
  v_alloc NUMERIC;
BEGIN
  IF p_line_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('budget_lines', p_line_id, p_organization_id);
  SELECT original_amount INTO v_orig FROM budget_lines WHERE id = p_line_id;
  SELECT COALESCE(SUM(amount), 0) INTO v_adj   FROM budget_adjustments WHERE budget_line_id = p_line_id;
  SELECT COALESCE(SUM(amount), 0) INTO v_alloc FROM contract_budget_allocations WHERE budget_line_id = p_line_id;
  RETURN v_orig + v_adj - v_alloc;
END;
$$ LANGUAGE plpgsql STABLE;

REVOKE ALL ON FUNCTION fn_approve_budget(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_transfer_budget(UUID, UUID, UUID, NUMERIC, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_adjust_budget(UUID, UUID, NUMERIC, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_budget_line_available(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_approve_budget(UUID, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_transfer_budget(UUID, UUID, UUID, NUMERIC, TEXT, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION fn_adjust_budget(UUID, UUID, NUMERIC, TEXT, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_budget_line_available(UUID, UUID) TO service_role;


-- ----------------------------------------------------------------------------
-- 12.7  VIEWS
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW v_budget_line_status
WITH (security_invoker = true) AS
SELECT
    bl.organization_id,
    b.project_id,
    b.id                                                       AS budget_id,
    bl.id                                                      AS budget_line_id,
    cc.code                                                    AS cost_code,
    cc.name                                                    AS cost_code_name,
    bl.original_amount,
    COALESCE(adj.total, 0)                                     AS adjustments_total,
    bl.original_amount + COALESCE(adj.total, 0)                AS revised_amount,
    COALESCE(al.committed, 0)                                  AS committed_cost,
    COALESCE(al.reserved, 0)                                   AS reserved_budget,
    COALESCE(al.approved_cost, 0)                              AS approved_cost,
    COALESCE(al.paid_cost, 0)                                  AS paid_cost,
    bl.original_amount + COALESCE(adj.total, 0)
      - COALESCE(al.committed, 0) - COALESCE(al.reserved, 0)   AS uncommitted_budget,
    COALESCE(al.committed, 0) + COALESCE(al.reserved, 0)
      + COALESCE(bl.forecast_uncommitted,
                 GREATEST(bl.original_amount + COALESCE(adj.total, 0)
                          - COALESCE(al.committed, 0) - COALESCE(al.reserved, 0), 0))
                                                               AS forecast_at_completion,
    bl.original_amount + COALESCE(adj.total, 0)
      - (COALESCE(al.committed, 0) + COALESCE(al.reserved, 0)
         + COALESCE(bl.forecast_uncommitted,
                    GREATEST(bl.original_amount + COALESCE(adj.total, 0)
                             - COALESCE(al.committed, 0) - COALESCE(al.reserved, 0), 0)))
                                                               AS forecast_variance
FROM budget_lines bl
JOIN budgets b     ON b.id = bl.budget_id
JOIN cost_codes cc ON cc.id = bl.cost_code_id
LEFT JOIN LATERAL (
    SELECT SUM(amount) AS total FROM budget_adjustments WHERE budget_line_id = bl.id
) adj ON TRUE
LEFT JOIN LATERAL (
    SELECT
      SUM(a.amount) FILTER (WHERE c.status IN ('executed', 'active', 'completed'))      AS committed,
      SUM(a.amount) FILTER (WHERE c.status IN ('draft', 'sent_for_signature'))          AS reserved,
      ROUND(SUM(a.amount / NULLIF(c.contract_amount, 0) * cf.approved_cost)
        FILTER (WHERE c.status IN ('executed', 'active', 'completed')), 2)              AS approved_cost,
      ROUND(SUM(a.amount / NULLIF(c.contract_amount, 0) * cf.paid_cost)
        FILTER (WHERE c.status IN ('executed', 'active', 'completed')), 2)              AS paid_cost
      FROM contract_budget_allocations a
      JOIN contracts c ON c.id = a.contract_id
      LEFT JOIN v_contract_financials cf ON cf.contract_id = c.id
     WHERE a.budget_line_id = bl.id
) al ON TRUE;

COMMENT ON VIEW v_budget_line_status IS 'Per budget line: original, adjustments, revised, committed, reserved, approved cost, paid cost, uncommitted budget, forecast at completion and variance. Approved and paid cost are the contract''s figures spread by allocation share. Terminated contracts are excluded. Filter by organization_id.';

CREATE OR REPLACE VIEW v_project_financials
WITH (security_invoker = true) AS
SELECT
    pr.organization_id,
    pr.id                                                      AS project_id,
    pr.name                                                    AS project_name,
    b.id                                                       AS budget_id,
    b.status                                                   AS budget_status,
    COALESCE(bt.original, 0)                                   AS original_budget,
    COALESCE(bt.revised, 0)                                    AS revised_budget,
    COALESCE(cm.committed, 0)                                  AS committed_cost,
    COALESCE(bt.reserved, 0)                                   AS reserved_budget,
    COALESCE(cm.committed, 0) - COALESCE(bt.line_committed, 0) AS unallocated_commitment,
    COALESCE(cm.approved_cost, 0)                              AS approved_cost,
    COALESCE(cm.paid_cost, 0)                                  AS paid_cost,
    COALESCE(cm.retention_held, 0)                             AS retention_held,
    COALESCE(cm.outstanding_payable, 0)                        AS outstanding_payable,
    COALESCE(bt.revised, 0) - COALESCE(cm.committed, 0)        AS uncommitted_budget,
    COALESCE(bt.fac, 0) + (COALESCE(cm.committed, 0) - COALESCE(bt.line_committed, 0))
                                                               AS forecast_at_completion,
    COALESCE(bt.revised, 0)
      - (COALESCE(bt.fac, 0) + (COALESCE(cm.committed, 0) - COALESCE(bt.line_committed, 0)))
                                                               AS forecast_variance
FROM projects pr
LEFT JOIN budgets b ON b.project_id = pr.id
LEFT JOIN LATERAL (
    SELECT SUM(original_amount)       AS original,
           SUM(revised_amount)        AS revised,
           SUM(committed_cost)        AS line_committed,
           SUM(reserved_budget)       AS reserved,
           SUM(forecast_at_completion) AS fac
      FROM v_budget_line_status WHERE budget_id = b.id
) bt ON TRUE
LEFT JOIN LATERAL (
    SELECT SUM(committed_cost)       AS committed,
           SUM(approved_cost)        AS approved_cost,
           SUM(paid_cost)            AS paid_cost,
           SUM(retention_held)       AS retention_held,
           SUM(outstanding_payable)  AS outstanding_payable
      FROM v_contract_financials
     WHERE project_id = pr.id AND contract_status IN ('executed', 'active', 'completed')
) cm ON TRUE
WHERE pr.deleted_at IS NULL;

COMMENT ON VIEW v_project_financials IS 'Per project: budget (original, revised), committed, reserved, unallocated commitment (contracts not tied to a budget line), approved cost, paid cost, retention, outstanding payable, uncommitted budget, forecast at completion and variance. Forecast at completion = line forecasts + unallocated commitments. Filter by organization_id.';


-- ----------------------------------------------------------------------------
-- 12.8  RLS AND PRIVILEGES
-- ----------------------------------------------------------------------------

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['cost_codes', 'budgets', 'budget_lines', 'budget_adjustments',
                           'contract_budget_allocations'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format(
      'CREATE POLICY org_read ON %I
         FOR SELECT TO authenticated
         USING (organization_id IN (SELECT fn_user_org_ids()))', t);
  END LOOP;
END $$;

GRANT SELECT ON cost_codes, budgets, budget_lines, budget_adjustments, contract_budget_allocations,
                v_budget_line_status, v_project_financials TO authenticated;
GRANT SELECT, INSERT, UPDATE ON cost_codes, budgets, contract_budget_allocations TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON budget_lines TO service_role;      -- draft lines only (trigger)
GRANT SELECT, INSERT ON budget_adjustments TO service_role;                -- append-only
GRANT SELECT ON v_budget_line_status, v_project_financials TO service_role;


-- ============================================================================
-- SECTION 13: v4.5 FEASIBILITY, FUNDING, ACCOUNTING EXPORT, FX, CLOSEOUT, BENCHMARKS
-- ============================================================================
-- Closes the gaps listed at the end of v4.4:
--   13.0  Privilege fix from the v4.4 review (secret_ref, anon)
--   13.1  Opportunities, feasibility scenarios, metrics, go / no-go, conversion
--   13.2  Funding sources, funding draws, cash-flow entries, monthly cash flow
--   13.3  Accounting export (GL codes, export batches, export lines)
--   13.4  Exchange rates and base-currency reporting
--   13.5  Closeout: contract closeout, punch list, project documents,
--         lessons learned, vendor standing
--   13.6  Final financial audit and benchmark views
--   13.7  RLS and privileges
--
-- Adds 13 tables (54 in v4.4 -> 67). Same tenancy rules as v4.1-v4.4: organization_id on
-- every row (ROOT = backend supplies it, CHILD = copied from the parent by
-- trg_00_org_inherit), frozen once written, read-only for clients, writes only
-- through the backend / RPCs.
--
-- Session flags used by the triggers (transaction-local, set only by the RPCs):
--   app.opportunity_transition   'on' inside fn_decide_opportunity / fn_convert_opportunity
--   app.closeout_apply           'on' inside fn_close_contract
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 13.0  PRIVILEGE FIX (v4.4.1)
-- ----------------------------------------------------------------------------
-- A column-level GRANT does not remove the table-wide SELECT, so secret_ref was
-- readable by every member; and anon kept default privileges on the v4.3/v4.4
-- tables. (Row-level security already blocked the rows; this removes the grants.)

REVOKE SELECT ON vendor_bank_accounts FROM authenticated;
GRANT SELECT (id, organization_id, vendor_id, holder_name, bank_name, account_last4, status,
              verified_by, verified_at, verification_method, created_at, updated_at)
  ON vendor_bank_accounts TO authenticated;

REVOKE ALL ON vendor_bank_accounts, change_orders, organization_settings_history,
              billing_webhook_inbox, cost_codes, budgets, budget_lines, budget_adjustments,
              contract_budget_allocations, v_budget_line_status, v_project_financials
  FROM anon;


-- ----------------------------------------------------------------------------
-- 13.1  OPPORTUNITIES AND FEASIBILITY
-- ----------------------------------------------------------------------------

CREATE TABLE opportunities (
  id                         UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id            UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  name                       VARCHAR(255)  NOT NULL CHECK (btrim(name) <> ''),
  opportunity_type           VARCHAR(30)   NOT NULL
                                           CHECK (opportunity_type IN ('raw_land', 'horizontal_development',
                                                  'vertical_residential', 'commercial', 'infrastructure',
                                                  'renovation', 'general_contracting')),
  location                   TEXT,
  land_area                  NUMERIC(14,2) CHECK (land_area >= 0),
  land_area_unit             VARCHAR(10)   NOT NULL DEFAULT 'sqft' CHECK (land_area_unit IN ('sqft', 'sqm', 'acre', 'hectare')),
  gross_floor_area_sqft      NUMERIC(14,2) CHECK (gross_floor_area_sqft >= 0),
  proposed_development_type  VARCHAR(100),
  estimated_units            INTEGER       CHECK (estimated_units >= 0),
  expected_duration_months   INTEGER       CHECK (expected_duration_months BETWEEN 1 AND 240),
  source                     VARCHAR(200),
  expected_decision_date     DATE,
  owner_id                   UUID          REFERENCES users(id) ON DELETE RESTRICT,
  currency                   CHAR(3)       CHECK (currency ~ '^[A-Z]{3}$'),
  status                     VARCHAR(25)   NOT NULL DEFAULT 'new'
                                           CHECK (status IN ('new', 'under_evaluation', 'feasibility_in_progress',
                                                             'approved', 'rejected', 'on_hold', 'converted')),
  project_id                 UUID          UNIQUE REFERENCES projects(id) ON DELETE RESTRICT,
  notes                      TEXT,
  created_by                 UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                 TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at                 TIMESTAMPTZ,
  CONSTRAINT chk_opportunities_converted CHECK (status <> 'converted' OR project_id IS NOT NULL)
);
COMMENT ON TABLE  opportunities        IS 'A potential land or construction opportunity, evaluated before it becomes a project. ROOT. Status moves new -> under_evaluation -> feasibility_in_progress by the backend; approved / rejected only through fn_decide_opportunity; converted only through fn_convert_opportunity.';
COMMENT ON COLUMN opportunities.currency IS 'Defaults to the organization currency. Scenario amounts are in this currency.';
COMMENT ON COLUMN opportunities.gross_floor_area_sqft IS 'Built area in square feet; used for cost per square foot.';
COMMENT ON COLUMN opportunities.project_id IS 'Set when the opportunity is converted into a project.';

CREATE INDEX idx_opportunities_org_status ON opportunities (organization_id, status) WHERE deleted_at IS NULL;

CREATE OR REPLACE FUNCTION fn_opportunity_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_flag   BOOLEAN := COALESCE(current_setting('app.opportunity_transition', true), '') = 'on';
  v_open   TEXT[]  := ARRAY['new', 'under_evaluation', 'feasibility_in_progress', 'on_hold'];
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'new' THEN
      RAISE EXCEPTION 'A new opportunity starts as new' USING ERRCODE = 'PT422';
    END IF;
    NEW.currency := COALESCE(NEW.currency,
      (SELECT currency FROM public.organization_settings WHERE organization_id = NEW.organization_id));
    RETURN NEW;
  END IF;

  IF NEW.currency IS DISTINCT FROM OLD.currency AND OLD.status <> 'new' THEN
    RAISE EXCEPTION 'The currency cannot change once evaluation has started' USING ERRCODE = 'PT409';
  END IF;
  IF NEW.project_id IS DISTINCT FROM OLD.project_id AND NOT v_flag THEN
    RAISE EXCEPTION 'The project link is set by fn_convert_opportunity' USING ERRCODE = 'PT409';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status AND NOT v_flag THEN
    IF NOT (OLD.status = ANY (v_open)) OR NOT (NEW.status = ANY (v_open)) THEN
      RAISE EXCEPTION 'Opportunity status cannot change from % to % directly: record a go / no-go decision or convert it',
        OLD.status, NEW.status USING ERRCODE = 'PT409';
    END IF;
    IF NEW.status = 'new' THEN
      RAISE EXCEPTION 'An opportunity cannot go back to new' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_02_opportunity_rules
  BEFORE INSERT OR UPDATE ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_opportunity_rules();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_project_id
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('projects', 'project_id');
CREATE TRIGGER trg_03_org_member_owner_id
  BEFORE INSERT OR UPDATE OF owner_id ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('owner_id');
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_opportunities_updated_at BEFORE UPDATE ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON opportunities
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Scenarios: one row per what-if. Costs and revenue are totals in the opportunity currency.
--   Costs 0 -> up-front (land, legal, entitlements); spread evenly over duration_months
--   (horizontal, vertical, professional, financing, marketing, contingency).
--   Revenue arrives evenly over sales_months after completion. Recurring lines
--   (rental, commercial, parking, service charges) are totals over that period at
--   full occupancy and are scaled by occupancy_pct.
CREATE TABLE feasibility_scenarios (
  id                          UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id             UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  opportunity_id              UUID          NOT NULL REFERENCES opportunities(id) ON DELETE RESTRICT,
  name                        VARCHAR(120)  NOT NULL CHECK (btrim(name) <> ''),
  kind                        VARCHAR(30)   NOT NULL DEFAULT 'custom'
                                            CHECK (kind IN ('base', 'best', 'worst', 'delayed_construction',
                                                   'higher_material_cost', 'lower_selling_price',
                                                   'higher_interest_rate', 'lower_occupancy', 'custom')),
  land_cost                   DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (land_cost >= 0),
  legal_due_diligence_cost    DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (legal_due_diligence_cost >= 0),
  entitlement_cost            DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (entitlement_cost >= 0),
  horizontal_cost             DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (horizontal_cost >= 0),
  vertical_cost               DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (vertical_cost >= 0),
  professional_fees           DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (professional_fees >= 0),
  financing_cost              DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (financing_cost >= 0),
  marketing_sales_cost        DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (marketing_sales_cost >= 0),
  contingency                 DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (contingency >= 0),
  units                       INTEGER       NOT NULL DEFAULT 0 CHECK (units >= 0),
  price_per_unit              DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (price_per_unit >= 0),
  plot_sales                  DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (plot_sales >= 0),
  rental_income               DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (rental_income >= 0),
  commercial_leasing_income   DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (commercial_leasing_income >= 0),
  parking_revenue             DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (parking_revenue >= 0),
  service_charges             DECIMAL(15,2) NOT NULL DEFAULT 0 CHECK (service_charges >= 0),
  occupancy_pct               NUMERIC(5,2)  NOT NULL DEFAULT 100 CHECK (occupancy_pct BETWEEN 0 AND 100),
  duration_months             INTEGER       NOT NULL DEFAULT 12 CHECK (duration_months BETWEEN 1 AND 240),
  sales_months                INTEGER       NOT NULL DEFAULT 6  CHECK (sales_months BETWEEN 1 AND 240),
  discount_rate_pct           NUMERIC(5,2)  NOT NULL DEFAULT 10 CHECK (discount_rate_pct BETWEEN 0 AND 100),
  equity_pct                  NUMERIC(5,2)  NOT NULL DEFAULT 40 CHECK (equity_pct BETWEEN 0 AND 100),
  profit_tax_rate_pct         NUMERIC(5,2)  NOT NULL DEFAULT 0  CHECK (profit_tax_rate_pct BETWEEN 0 AND 100),
  notes                       TEXT,
  created_by                  UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at                  TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                  TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE feasibility_scenarios IS 'Cost and revenue assumptions for one what-if of an opportunity (base, best, worst, delayed, higher cost ...). CHILD of opportunities. One base scenario per opportunity. Frozen once the opportunity is approved, rejected or converted. Results are read from v_feasibility_metrics.';
COMMENT ON COLUMN feasibility_scenarios.occupancy_pct IS 'Applied to rental, commercial leasing, parking and service-charge income.';

CREATE UNIQUE INDEX uq_feasibility_one_base ON feasibility_scenarios (opportunity_id) WHERE kind = 'base';
CREATE INDEX idx_feasibility_scenarios_opp ON feasibility_scenarios (opportunity_id);

CREATE OR REPLACE FUNCTION fn_feasibility_scenario_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_status TEXT;
  v_opp    UUID;
BEGIN
  v_opp := COALESCE(NEW.opportunity_id, OLD.opportunity_id);
  SELECT status INTO v_status FROM public.opportunities WHERE id = v_opp;
  IF v_status IN ('approved', 'rejected', 'converted') THEN
    RAISE EXCEPTION 'The opportunity is % : its scenarios are frozen', v_status USING ERRCODE = 'PT409';
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.opportunity_id <> OLD.opportunity_id THEN
    RAISE EXCEPTION 'A scenario cannot move to another opportunity' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, opportunity_id ON feasibility_scenarios
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('opportunities', 'opportunity_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON feasibility_scenarios
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_feasibility_scenario_rules
  BEFORE INSERT OR UPDATE ON feasibility_scenarios
  FOR EACH ROW EXECUTE FUNCTION fn_feasibility_scenario_rules();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON feasibility_scenarios
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_feasibility_scenarios_updated_at BEFORE UPDATE ON feasibility_scenarios
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON feasibility_scenarios
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Monthly cash flow of one scenario (month 0 = up-front costs).
CREATE OR REPLACE FUNCTION fn_feasibility_cash_flow(p_scenario_id UUID)
RETURNS TABLE (month INTEGER, cost NUMERIC, revenue NUMERIC, net NUMERIC, cumulative NUMERIC) AS $$
  WITH s AS (
    SELECT *,
           (land_cost + legal_due_diligence_cost + entitlement_cost)                             AS upfront,
           (horizontal_cost + vertical_cost + professional_fees + financing_cost
            + marketing_sales_cost + contingency)                                                AS phased,
           (units * price_per_unit + plot_sales
            + (rental_income + commercial_leasing_income + parking_revenue + service_charges)
              * occupancy_pct / 100)                                                             AS total_revenue
      FROM public.feasibility_scenarios WHERE id = p_scenario_id
  ), m AS (
    SELECT s.*, g AS mo FROM s, generate_series(0, s.duration_months + s.sales_months) g
  ), f AS (
    SELECT mo AS month,
           (CASE WHEN mo = 0 THEN upfront ELSE 0 END
            + CASE WHEN mo BETWEEN 1 AND duration_months THEN phased / duration_months ELSE 0 END)::numeric AS cost,
           (CASE WHEN mo > duration_months THEN total_revenue / sales_months ELSE 0 END)::numeric          AS revenue
      FROM m
  )
  SELECT month, cost, revenue, revenue - cost AS net,
         SUM(revenue - cost) OVER (ORDER BY month) AS cumulative
    FROM f ORDER BY month;
$$ LANGUAGE sql STABLE;

-- Internal rate of return of a series of monthly net flows, annualised, in percent.
-- NULL when the flows never change sign.
CREATE OR REPLACE FUNCTION fn_irr(p_flows NUMERIC[])
RETURNS NUMERIC AS $$
DECLARE
  lo      DOUBLE PRECISION := -0.99;
  hi      DOUBLE PRECISION := 5.0;
  mid     DOUBLE PRECISION;
  f_mid   DOUBLE PRECISION;
  f_lo    DOUBLE PRECISION;
  i       INTEGER;
  n       INTEGER := COALESCE(array_length(p_flows, 1), 0);
  has_pos BOOLEAN := FALSE;
  has_neg BOOLEAN := FALSE;
  v       DOUBLE PRECISION;
BEGIN
  IF n < 2 THEN RETURN NULL; END IF;
  FOR i IN 1..n LOOP
    IF p_flows[i] > 0 THEN has_pos := TRUE; END IF;
    IF p_flows[i] < 0 THEN has_neg := TRUE; END IF;
  END LOOP;
  IF NOT (has_pos AND has_neg) THEN RETURN NULL; END IF;

  f_lo := 0;
  FOR i IN 1..n LOOP f_lo := f_lo + p_flows[i]::double precision / power(1 + lo, i - 1); END LOOP;
  FOR k IN 1..200 LOOP
    mid := (lo + hi) / 2;
    f_mid := 0;
    FOR i IN 1..n LOOP f_mid := f_mid + p_flows[i]::double precision / power(1 + mid, i - 1); END LOOP;
    IF abs(f_mid) < 0.000001 OR (hi - lo) < 0.0000000001 THEN EXIT; END IF;
    IF (f_mid > 0) = (f_lo > 0) THEN lo := mid; f_lo := f_mid; ELSE hi := mid; END IF;
  END LOOP;
  v := power(1 + mid, 12) - 1;
  RETURN round((v * 100)::numeric, 2);
END;
$$ LANGUAGE plpgsql IMMUTABLE;

CREATE OR REPLACE VIEW v_feasibility_metrics
WITH (security_invoker = true) AS
SELECT
    s.organization_id,
    s.opportunity_id,
    s.id                                                    AS scenario_id,
    s.name                                                  AS scenario_name,
    s.kind,
    t.total_development_cost,
    t.gross_development_value,
    t.gross_development_value - t.total_development_cost    AS gross_profit,
    ROUND((t.gross_development_value - t.total_development_cost)
          * (1 - s.profit_tax_rate_pct / 100), 2)           AS net_profit,
    CASE WHEN t.gross_development_value > 0
         THEN ROUND((t.gross_development_value - t.total_development_cost) / t.gross_development_value * 100, 2) END
                                                            AS margin_pct,
    CASE WHEN t.total_development_cost > 0
         THEN ROUND((t.gross_development_value - t.total_development_cost) / t.total_development_cost * 100, 2) END
                                                            AS roi_pct,
    ROUND(cf.npv, 2)                                        AS npv,
    fn_irr(cf.flows)                                        AS irr_annual_pct,
    CASE WHEN s.units > 0 THEN ROUND(t.total_development_cost / s.units, 2) END
                                                            AS cost_per_unit,
    CASE WHEN o.gross_floor_area_sqft > 0 THEN ROUND(t.total_development_cost / o.gross_floor_area_sqft, 2) END
                                                            AS cost_per_sqft,
    CASE WHEN s.units > 0
         THEN GREATEST(ROUND((t.total_development_cost - s.plot_sales - t.recurring_revenue) / s.units, 2), 0) END
                                                            AS break_even_price_per_unit,
    CASE WHEN t.recurring_full > 0
         THEN ROUND(GREATEST(t.total_development_cost - s.units * s.price_per_unit - s.plot_sales, 0)
                    / t.recurring_full * 100, 2) END        AS break_even_occupancy_pct,
    t.total_development_cost                                AS funding_requirement,
    ROUND(t.total_development_cost * s.equity_pct / 100, 2)         AS equity_requirement,
    ROUND(t.total_development_cost * (100 - s.equity_pct) / 100, 2) AS debt_requirement,
    ROUND(GREATEST(-COALESCE(cf.min_cumulative, 0), 0), 2)  AS peak_cash_requirement,
    CASE WHEN (t.gross_development_value - t.total_development_cost) <= 0 THEN 'not_viable'
         WHEN COALESCE(cf.npv, 0) <= 0                                    THEN 'marginal'
         ELSE 'viable' END                                  AS viability,
    o.currency
FROM feasibility_scenarios s
JOIN opportunities o ON o.id = s.opportunity_id
CROSS JOIN LATERAL (
    SELECT (s.land_cost + s.legal_due_diligence_cost + s.entitlement_cost + s.horizontal_cost
            + s.vertical_cost + s.professional_fees + s.financing_cost + s.marketing_sales_cost
            + s.contingency)                                                   AS total_development_cost,
           (s.units * s.price_per_unit + s.plot_sales
            + (s.rental_income + s.commercial_leasing_income + s.parking_revenue + s.service_charges)
              * s.occupancy_pct / 100)                                         AS gross_development_value,
           ((s.rental_income + s.commercial_leasing_income + s.parking_revenue + s.service_charges)
              * s.occupancy_pct / 100)                                         AS recurring_revenue,
           (s.rental_income + s.commercial_leasing_income + s.parking_revenue + s.service_charges) AS recurring_full
) t
CROSS JOIN LATERAL (
    SELECT SUM(net / power(1 + s.discount_rate_pct / 100, month / 12.0))      AS npv,
           MIN(cumulative)                                                    AS min_cumulative,
           array_agg(net ORDER BY month)                                      AS flows
      FROM fn_feasibility_cash_flow(s.id)
) cf;
COMMENT ON VIEW v_feasibility_metrics IS 'Feasibility results per scenario: total cost, GDV, gross / net profit, margin, ROI, NPV, IRR, cost per unit and per sq ft, break-even price and occupancy, funding / equity / debt requirement, peak cash, viability (viable = profit and NPV positive; marginal = profit but NPV <= 0; not_viable = no profit). Filter by organization_id.';


-- Derive a scenario from the base (or any) scenario.
-- p_pct is the size of the shock in percent; the meaning depends on the kind.
CREATE OR REPLACE FUNCTION fn_derive_scenario(
  p_organization_id UUID,
  p_source_id       UUID,
  p_name            TEXT,
  p_kind            TEXT,
  p_pct             NUMERIC,
  p_created_by      UUID
)
RETURNS SETOF feasibility_scenarios AS $$
DECLARE
  v_s       feasibility_scenarios;
  v_new     feasibility_scenarios;
  v_up      NUMERIC;
  v_down    NUMERIC;
BEGIN
  IF p_source_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('feasibility_scenarios', p_source_id, p_organization_id);
  IF p_kind NOT IN ('best', 'worst', 'delayed_construction', 'higher_material_cost',
                    'lower_selling_price', 'higher_interest_rate', 'lower_occupancy', 'custom') THEN
    RAISE EXCEPTION 'Unsupported scenario kind %', p_kind USING ERRCODE = 'PT422';
  END IF;
  IF p_pct IS NULL OR p_pct < 0 OR p_pct > 100 THEN
    RAISE EXCEPTION 'The shock must be between 0 and 100 percent' USING ERRCODE = 'PT422';
  END IF;

  SELECT * INTO v_s FROM feasibility_scenarios WHERE id = p_source_id;
  v_up   := 1 + p_pct / 100;
  v_down := 1 - p_pct / 100;

  v_new := v_s;
  v_new.id := gen_random_uuid();
  v_new.name := p_name;
  v_new.kind := p_kind;
  v_new.created_by := p_created_by;
  v_new.created_at := NOW();
  v_new.updated_at := NOW();

  IF p_kind = 'best' THEN
    v_new.horizontal_cost := round(v_s.horizontal_cost * v_down, 2);
    v_new.vertical_cost   := round(v_s.vertical_cost   * v_down, 2);
    v_new.price_per_unit  := round(v_s.price_per_unit  * v_up, 2);
  ELSIF p_kind = 'worst' THEN
    v_new.horizontal_cost := round(v_s.horizontal_cost * v_up, 2);
    v_new.vertical_cost   := round(v_s.vertical_cost   * v_up, 2);
    v_new.price_per_unit  := round(v_s.price_per_unit  * v_down, 2);
    v_new.occupancy_pct   := GREATEST(v_s.occupancy_pct - p_pct, 0);
  ELSIF p_kind = 'delayed_construction' THEN
    v_new.duration_months := LEAST(ceil(v_s.duration_months * v_up)::int, 240);
    v_new.financing_cost  := round(v_s.financing_cost * v_up, 2);
  ELSIF p_kind = 'higher_material_cost' THEN
    v_new.horizontal_cost := round(v_s.horizontal_cost * v_up, 2);
    v_new.vertical_cost   := round(v_s.vertical_cost   * v_up, 2);
  ELSIF p_kind = 'lower_selling_price' THEN
    v_new.price_per_unit  := round(v_s.price_per_unit * v_down, 2);
    v_new.plot_sales      := round(v_s.plot_sales     * v_down, 2);
  ELSIF p_kind = 'higher_interest_rate' THEN
    v_new.financing_cost  := round(v_s.financing_cost * v_up, 2);
  ELSIF p_kind = 'lower_occupancy' THEN
    v_new.occupancy_pct   := GREATEST(v_s.occupancy_pct - p_pct, 0);
  END IF;

  INSERT INTO feasibility_scenarios SELECT v_new.* RETURNING * INTO v_new;
  RETURN NEXT v_new;
END;
$$ LANGUAGE plpgsql;


-- Go / no-go reviews: development -> finance -> executive. Append-only.
CREATE TABLE feasibility_reviews (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id)         ON DELETE RESTRICT,
  opportunity_id   UUID          NOT NULL REFERENCES opportunities(id)         ON DELETE RESTRICT,
  scenario_id      UUID          NOT NULL REFERENCES feasibility_scenarios(id) ON DELETE RESTRICT,
  stage            VARCHAR(12)   NOT NULL CHECK (stage IN ('development', 'finance', 'executive')),
  decision         VARCHAR(8)    NOT NULL CHECK (decision IN ('go', 'no_go', 'revise')),
  notes            TEXT,
  decided_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  decided_at       TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp(),
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_feasibility_reviews_reason
    CHECK (decision = 'go' OR btrim(COALESCE(notes, '')) <> '')
);
COMMENT ON TABLE feasibility_reviews IS 'Go / no-go decisions on an opportunity. Stages run in order (development, finance, executive). no_go rejects the opportunity; revise sends it back and restarts the chain; an executive go on the base scenario approves it. The executive stage needs an administrator. Append-only.';
CREATE INDEX idx_feasibility_reviews_opp ON feasibility_reviews (opportunity_id, decided_at);

CREATE OR REPLACE FUNCTION fn_feasibility_review_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_opp    RECORD;
  v_sc     RECORD;
  v_reset  TIMESTAMPTZ;
  v_prior  BOOLEAN;
  v_role   TEXT;
BEGIN
  SELECT id, status INTO v_opp FROM public.opportunities WHERE id = NEW.opportunity_id FOR UPDATE;
  IF v_opp.status NOT IN ('under_evaluation', 'feasibility_in_progress') THEN
    RAISE EXCEPTION 'The opportunity is not under review (status: %)', v_opp.status USING ERRCODE = 'PT409';
  END IF;

  SELECT opportunity_id, kind INTO v_sc FROM public.feasibility_scenarios WHERE id = NEW.scenario_id;
  IF v_sc.opportunity_id IS DISTINCT FROM NEW.opportunity_id THEN
    RAISE EXCEPTION 'The scenario belongs to a different opportunity' USING ERRCODE = 'PT422';
  END IF;

  SELECT role INTO v_role FROM public.memberships
   WHERE organization_id = NEW.organization_id AND user_id = NEW.decided_by AND is_active = TRUE;
  IF v_role IS NULL THEN
    RAISE EXCEPTION 'The reviewer is not an active member' USING ERRCODE = 'PT403';
  END IF;
  IF NEW.stage = 'executive' AND v_role <> 'admin' THEN
    RAISE EXCEPTION 'The executive review needs an administrator' USING ERRCODE = 'PT403';
  END IF;

  IF NEW.decision = 'go' THEN
    SELECT COALESCE(MAX(decided_at), '-infinity'::timestamptz) INTO v_reset
      FROM public.feasibility_reviews WHERE opportunity_id = NEW.opportunity_id AND decision = 'revise';

    IF NEW.stage IN ('finance', 'executive') THEN
      SELECT EXISTS (SELECT 1 FROM public.feasibility_reviews
                      WHERE opportunity_id = NEW.opportunity_id
                        AND stage = CASE NEW.stage WHEN 'finance' THEN 'development' ELSE 'finance' END
                        AND decision = 'go' AND decided_at > v_reset)
        INTO v_prior;
      IF NOT v_prior THEN
        RAISE EXCEPTION 'The % review needs a prior go at the % stage', NEW.stage,
          CASE NEW.stage WHEN 'finance' THEN 'development' ELSE 'finance' END USING ERRCODE = 'PT409';
      END IF;
    END IF;

    IF NEW.stage = 'executive' AND v_sc.kind <> 'base' THEN
      RAISE EXCEPTION 'An opportunity is approved on its base scenario' USING ERRCODE = 'PT422';
    END IF;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_feasibility_review_apply()
RETURNS TRIGGER AS $$
DECLARE
  v_status TEXT;
BEGIN
  v_status := CASE
    WHEN NEW.decision = 'no_go'  THEN 'rejected'
    WHEN NEW.decision = 'revise' THEN 'under_evaluation'
    WHEN NEW.stage = 'executive' THEN 'approved'
    ELSE 'feasibility_in_progress' END;
  PERFORM set_config('app.opportunity_transition', 'on', true);
  UPDATE public.opportunities SET status = v_status
   WHERE id = NEW.opportunity_id AND status IS DISTINCT FROM v_status;
  PERFORM set_config('app.opportunity_transition', 'off', true);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, opportunity_id ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('opportunities', 'opportunity_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_scenario_id
  BEFORE INSERT OR UPDATE OF organization_id, scenario_id ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('feasibility_scenarios', 'scenario_id');
CREATE TRIGGER trg_02_feasibility_review_rules
  BEFORE INSERT ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_feasibility_review_rules();
CREATE TRIGGER trg_03_org_member_decided_by
  BEFORE INSERT OR UPDATE OF decided_by ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('decided_by');
CREATE TRIGGER trg_03_feasibility_review_apply
  AFTER INSERT ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_feasibility_review_apply();
CREATE TRIGGER trg_feasibility_reviews_append_only
  BEFORE UPDATE OR DELETE ON feasibility_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE OR REPLACE FUNCTION fn_decide_opportunity(
  p_organization_id UUID,
  p_opportunity_id  UUID,
  p_scenario_id     UUID,
  p_stage           TEXT,
  p_decision        TEXT,
  p_notes           TEXT,
  p_decided_by      UUID
)
RETURNS SETOF opportunities AS $$
BEGIN
  IF p_opportunity_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('opportunities', p_opportunity_id, p_organization_id);
  PERFORM fn_assert_in_org('feasibility_scenarios', p_scenario_id, p_organization_id);

  INSERT INTO feasibility_reviews (organization_id, opportunity_id, scenario_id, stage, decision, notes, decided_by)
  VALUES (p_organization_id, p_opportunity_id, p_scenario_id, p_stage, p_decision, p_notes, p_decided_by);

  RETURN QUERY SELECT * FROM opportunities WHERE id = p_opportunity_id;
END;
$$ LANGUAGE plpgsql;


-- Convert an approved opportunity into a project with a DRAFT budget built from
-- its base scenario. Default cost-code mapping (edit the lines while the budget is draft):
--   01 land | 02 legal + entitlements | 03 professional fees | 04 horizontal
--   05 vertical | 07 marketing and sales | 08 financing | 09 contingency
CREATE OR REPLACE FUNCTION fn_convert_opportunity(
  p_organization_id UUID,
  p_opportunity_id  UUID,
  p_created_by      UUID
)
RETURNS SETOF projects AS $$
DECLARE
  v_o       opportunities;
  v_s       feasibility_scenarios;
  v_p       projects;
  v_b       UUID;
  v_total   NUMERIC;
  r         RECORD;
  v_cc      UUID;
BEGIN
  IF p_opportunity_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('opportunities', p_opportunity_id, p_organization_id);

  SELECT * INTO v_o FROM opportunities WHERE id = p_opportunity_id FOR UPDATE;
  IF v_o.status <> 'approved' THEN
    RAISE EXCEPTION 'Only an approved opportunity can be converted (status: %)', v_o.status USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO v_s FROM feasibility_scenarios WHERE opportunity_id = p_opportunity_id AND kind = 'base';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The opportunity has no base scenario' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO projects (organization_id, name, address, budget, status, created_by)
  VALUES (p_organization_id, v_o.name, v_o.location,
          v_s.land_cost + v_s.legal_due_diligence_cost + v_s.entitlement_cost + v_s.horizontal_cost
          + v_s.vertical_cost + v_s.professional_fees + v_s.financing_cost + v_s.marketing_sales_cost
          + v_s.contingency,
          'planning', p_created_by)
  RETURNING * INTO v_p;

  INSERT INTO budgets (organization_id, project_id, currency, notes, created_by)
  VALUES (p_organization_id, v_p.id, v_o.currency, 'Created from opportunity: ' || v_o.name, p_created_by)
  RETURNING id INTO v_b;

  FOR r IN
    SELECT * FROM (VALUES
      ('01', v_s.land_cost),
      ('02', v_s.legal_due_diligence_cost + v_s.entitlement_cost),
      ('03', v_s.professional_fees),
      ('04', v_s.horizontal_cost),
      ('05', v_s.vertical_cost),
      ('07', v_s.marketing_sales_cost),
      ('08', v_s.financing_cost),
      ('09', v_s.contingency)
    ) AS m(code, amount) WHERE m.amount > 0
  LOOP
    SELECT id INTO v_cc FROM cost_codes
     WHERE organization_id = p_organization_id AND lower(code) = lower(r.code)
       AND deleted_at IS NULL AND is_active;
    IF v_cc IS NULL THEN
      RAISE EXCEPTION 'Cost code % is missing or inactive: restore it before converting', r.code USING ERRCODE = 'PT422';
    END IF;
    INSERT INTO budget_lines (organization_id, budget_id, cost_code_id, original_amount, description)
    VALUES (p_organization_id, v_b, v_cc, r.amount, 'From feasibility base scenario');
  END LOOP;

  PERFORM set_config('app.opportunity_transition', 'on', true);
  UPDATE opportunities SET status = 'converted', project_id = v_p.id WHERE id = p_opportunity_id;
  PERFORM set_config('app.opportunity_transition', 'off', true);

  RETURN NEXT v_p;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_derive_scenario(UUID, UUID, TEXT, TEXT, NUMERIC, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_decide_opportunity(UUID, UUID, UUID, TEXT, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_convert_opportunity(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_derive_scenario(UUID, UUID, TEXT, TEXT, NUMERIC, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_decide_opportunity(UUID, UUID, UUID, TEXT, TEXT, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_convert_opportunity(UUID, UUID, UUID) TO service_role;
REVOKE ALL ON FUNCTION fn_feasibility_cash_flow(UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION fn_irr(NUMERIC[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fn_feasibility_cash_flow(UUID), fn_irr(NUMERIC[]) TO authenticated, service_role;


-- ----------------------------------------------------------------------------
-- 13.2  FUNDING AND CASH FLOW
-- ----------------------------------------------------------------------------

CREATE TABLE funding_sources (
  id                 UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id    UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id         UUID          NOT NULL REFERENCES projects(id)      ON DELETE RESTRICT,
  source_type        VARCHAR(25)   NOT NULL
                                   CHECK (source_type IN ('sponsor_equity', 'investor_equity', 'bank_loan',
                                          'construction_financing', 'mezzanine', 'presales',
                                          'government_incentive', 'joint_venture')),
  name               VARCHAR(200)  NOT NULL CHECK (btrim(name) <> ''),
  committed_amount   DECIMAL(15,2) NOT NULL CHECK (committed_amount >= 0),
  interest_rate_pct  NUMERIC(6,3)  CHECK (interest_rate_pct BETWEEN 0 AND 100),
  status             VARCHAR(10)   NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'committed', 'closed')),
  notes              TEXT,
  created_by         UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  deleted_at         TIMESTAMPTZ
);
COMMENT ON TABLE funding_sources IS 'A source of project funding (equity, loan, pre-sales, incentive ...). CHILD of projects. Draws are scheduled in funding_draws and may not exceed committed_amount.';
CREATE INDEX idx_funding_sources_project ON funding_sources (project_id) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON funding_sources
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('projects', 'project_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON funding_sources
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON funding_sources
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_funding_sources_updated_at BEFORE UPDATE ON funding_sources
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON funding_sources
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


CREATE TABLE funding_draws (
  id                  UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id     UUID          NOT NULL REFERENCES organizations(id)   ON DELETE RESTRICT,
  funding_source_id   UUID          NOT NULL REFERENCES funding_sources(id) ON DELETE RESTRICT,
  draw_month          DATE          NOT NULL CHECK (EXTRACT(DAY FROM draw_month) = 1),
  amount              DECIMAL(15,2) NOT NULL CHECK (amount > 0),
  status              VARCHAR(10)   NOT NULL DEFAULT 'planned' CHECK (status IN ('planned', 'received', 'cancelled')),
  received_at         TIMESTAMPTZ,
  notes               TEXT,
  created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_funding_draws_received CHECK (status <> 'received' OR received_at IS NOT NULL)
);
COMMENT ON TABLE funding_draws IS 'Planned and received drawdowns of a funding source, by month (first day of the month). CHILD of funding_sources. Cancelled draws are ignored.';
CREATE INDEX idx_funding_draws_source ON funding_draws (funding_source_id);

CREATE OR REPLACE FUNCTION fn_funding_draw_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_src    RECORD;
  v_other  NUMERIC;
BEGIN
  IF NEW.status = 'cancelled' THEN
    RETURN NEW;
  END IF;
  SELECT id, committed_amount, status, deleted_at INTO v_src
    FROM public.funding_sources WHERE id = NEW.funding_source_id FOR UPDATE;
  IF v_src.deleted_at IS NOT NULL OR v_src.status = 'closed' THEN
    RAISE EXCEPTION 'The funding source is closed or deleted' USING ERRCODE = 'PT409';
  END IF;
  SELECT COALESCE(SUM(amount), 0) INTO v_other
    FROM public.funding_draws
   WHERE funding_source_id = NEW.funding_source_id AND status <> 'cancelled' AND id <> NEW.id;
  IF v_other + NEW.amount > v_src.committed_amount THEN
    RAISE EXCEPTION 'Draws (%) would exceed the committed amount (%)',
      v_other + NEW.amount, v_src.committed_amount USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, funding_source_id ON funding_draws
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('funding_sources', 'funding_source_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON funding_draws
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_funding_draw_rules BEFORE INSERT OR UPDATE ON funding_draws
  FOR EACH ROW EXECUTE FUNCTION fn_funding_draw_rules();
CREATE TRIGGER trg_funding_draws_updated_at BEFORE UPDATE ON funding_draws
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON funding_draws
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Manual forecast / actual entries: income, other expenditure, debt repayment.
-- Contract payments and approved invoices feed the cash flow automatically.
CREATE TABLE project_cash_entries (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id       UUID          NOT NULL REFERENCES projects(id)      ON DELETE RESTRICT,
  entry_month      DATE          NOT NULL CHECK (EXTRACT(DAY FROM entry_month) = 1),
  category         VARCHAR(20)   NOT NULL
                                 CHECK (category IN ('sales_income', 'rental_income', 'other_income',
                                                     'expenditure', 'debt_repayment')),
  basis            VARCHAR(8)    NOT NULL CHECK (basis IN ('planned', 'actual')),
  amount           DECIMAL(15,2) NOT NULL CHECK (amount > 0),
  description      TEXT,
  created_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  voided_at        TIMESTAMPTZ
);
COMMENT ON TABLE project_cash_entries IS 'Income, other expenditure and debt repayment by month, planned or actual. CHILD of projects. Never deleted: void an entry instead. In the cash-flow view, months up to the current month use actual entries and later months use planned entries.';
CREATE INDEX idx_project_cash_entries ON project_cash_entries (project_id, entry_month) WHERE voided_at IS NULL;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON project_cash_entries
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('projects', 'project_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON project_cash_entries
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON project_cash_entries
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_block_delete BEFORE DELETE ON project_cash_entries
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Monthly cash flow per project:
--   opening + funding + income - spend - debt repayment = closing
--   funding_in     funding draws that are not cancelled
--   income_in      sales / rental / other income entries
--   spend_actual   confirmed payments to vendors (and actual expenditure entries), months up to now
--   spend_planned  planned expenditure entries, future months
--   payable_due    approved but unpaid invoices, in the month they fall due (not before this month)
CREATE OR REPLACE VIEW v_project_cash_flow
WITH (security_invoker = true) AS
WITH cur AS (SELECT date_trunc('month', CURRENT_DATE::timestamp)::date AS m),
ev AS (
  SELECT fs.organization_id, fs.project_id, d.draw_month AS month,
         d.amount AS funding_in, 0::numeric AS income_in, 0::numeric AS spend_actual,
         0::numeric AS spend_planned, 0::numeric AS debt_repayment, 0::numeric AS payable_due
    FROM funding_draws d JOIN funding_sources fs ON fs.id = d.funding_source_id
   WHERE d.status <> 'cancelled' AND fs.deleted_at IS NULL
  UNION ALL
  SELECT e.organization_id, e.project_id, e.entry_month,
         0, CASE WHEN e.category IN ('sales_income', 'rental_income', 'other_income')
                      AND ((e.basis = 'actual' AND e.entry_month <= (SELECT m FROM cur))
                        OR (e.basis = 'planned' AND e.entry_month >  (SELECT m FROM cur))) THEN e.amount ELSE 0 END,
         CASE WHEN e.category = 'expenditure' AND e.basis = 'actual'  AND e.entry_month <= (SELECT m FROM cur) THEN e.amount ELSE 0 END,
         CASE WHEN e.category = 'expenditure' AND e.basis = 'planned' AND e.entry_month >  (SELECT m FROM cur) THEN e.amount ELSE 0 END,
         CASE WHEN e.category = 'debt_repayment'
                      AND ((e.basis = 'actual' AND e.entry_month <= (SELECT m FROM cur))
                        OR (e.basis = 'planned' AND e.entry_month >  (SELECT m FROM cur))) THEN e.amount ELSE 0 END,
         0
    FROM project_cash_entries e WHERE e.voided_at IS NULL
  UNION ALL
  SELECT py.organization_id, t.project_id, date_trunc('month', py.payment_date::timestamp)::date,
         0, 0, py.amount_paid, 0, 0, 0
    FROM payments py
    JOIN invoices i  ON i.id = py.invoice_id
    JOIN contracts c ON c.id = i.contract_id
    JOIN tasks t     ON t.id = c.task_id
   WHERE py.status = 'confirmed'
  UNION ALL
  SELECT i.organization_id, t.project_id,
         GREATEST(date_trunc('month', COALESCE(i.due_date, CURRENT_DATE)::timestamp)::date, (SELECT m FROM cur)),
         0, 0, 0, 0, 0,
         i.approved_payable_amount - COALESCE((SELECT SUM(py.amount_paid) FROM payments py
                                                WHERE py.invoice_id = i.id AND py.status = 'confirmed'), 0)
    FROM invoices i
    JOIN contracts c ON c.id = i.contract_id
    JOIN tasks t     ON t.id = c.task_id
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL
), m AS (
  SELECT organization_id, project_id, month,
         SUM(funding_in) AS funding_in, SUM(income_in) AS income_in, SUM(spend_actual) AS spend_actual,
         SUM(spend_planned) AS spend_planned, SUM(debt_repayment) AS debt_repayment, SUM(payable_due) AS payable_due
    FROM ev GROUP BY organization_id, project_id, month
), n AS (
  SELECT m.*, funding_in + income_in - spend_actual - spend_planned - payable_due - debt_repayment AS net_cash
    FROM m
)
SELECT organization_id, project_id, month,
       SUM(net_cash) OVER w - net_cash                    AS opening_cash,
       funding_in, income_in, spend_actual, spend_planned, payable_due, debt_repayment,
       net_cash,
       SUM(net_cash) OVER w                               AS closing_cash,
       (SUM(net_cash) OVER w) < 0                         AS negative_cash,
       GREATEST(-(SUM(net_cash) OVER w), 0)               AS funding_gap
  FROM n
WINDOW w AS (PARTITION BY organization_id, project_id ORDER BY month);
COMMENT ON VIEW v_project_cash_flow IS 'Monthly cash flow per project: opening, funding, income, vendor payments (actual), planned spend, approved payables falling due, debt repayment, closing cash, negative-cash flag and funding gap. Filter by organization_id.';


-- ----------------------------------------------------------------------------
-- 13.3  ACCOUNTING EXPORT
-- ----------------------------------------------------------------------------

ALTER TABLE cost_codes ADD COLUMN gl_account VARCHAR(50);
COMMENT ON COLUMN cost_codes.gl_account IS 'General-ledger account the cost code posts to in the accounting system. Used by the export lines.';

CREATE TABLE accounting_exports (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  kind             VARCHAR(10)   NOT NULL CHECK (kind IN ('invoices', 'payments')),
  period_start     DATE          NOT NULL,
  period_end       DATE          NOT NULL,
  status           VARCHAR(10)   NOT NULL DEFAULT 'generated' CHECK (status IN ('generated', 'voided')),
  row_count        INTEGER       NOT NULL DEFAULT 0,
  total_amount     DECIMAL(15,2) NOT NULL DEFAULT 0,
  file_path        TEXT,
  created_by       UUID          NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  voided_at        TIMESTAMPTZ,
  void_reason      TEXT,
  CONSTRAINT chk_accounting_exports_period CHECK (period_end >= period_start),
  CONSTRAINT chk_accounting_exports_void   CHECK (status = 'generated' OR (voided_at IS NOT NULL AND btrim(COALESCE(void_reason, '')) <> ''))
);
COMMENT ON TABLE accounting_exports IS 'A batch of invoices or payments handed to the accounting system. ROOT. Each invoice or payment can be in only one live batch; void a batch to export its items again.';

CREATE TABLE accounting_export_items (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id)     ON DELETE RESTRICT,
  export_id        UUID          NOT NULL REFERENCES accounting_exports(id) ON DELETE RESTRICT,
  entity_type      VARCHAR(10)   NOT NULL CHECK (entity_type IN ('invoice', 'payment')),
  entity_id        UUID          NOT NULL,
  amount           DECIMAL(15,2) NOT NULL,
  voided           BOOLEAN       NOT NULL DEFAULT FALSE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE accounting_export_items IS 'The invoices or payments in an export batch. CHILD of accounting_exports. Only voided can change (false -> true), when the batch is voided.';
CREATE UNIQUE INDEX uq_export_items_live ON accounting_export_items (organization_id, entity_type, entity_id) WHERE NOT voided;
CREATE INDEX idx_export_items_export ON accounting_export_items (export_id);

CREATE OR REPLACE FUNCTION fn_export_item_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_ok BOOLEAN;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.export_id <> OLD.export_id OR NEW.entity_type <> OLD.entity_type OR NEW.entity_id <> OLD.entity_id
       OR NEW.amount <> OLD.amount OR (OLD.voided AND NOT NEW.voided) THEN
      RAISE EXCEPTION 'Export items cannot be edited' USING ERRCODE = 'PT409';
    END IF;
    RETURN NEW;
  END IF;
  EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE id = $1 AND organization_id = $2)',
                 CASE NEW.entity_type WHEN 'invoice' THEN 'invoices' ELSE 'payments' END)
    INTO v_ok USING NEW.entity_id, NEW.organization_id;
  IF NOT v_ok THEN
    RAISE EXCEPTION 'The % does not exist in this organization', NEW.entity_type USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_export_rules()
RETURNS TRIGGER AS $$
BEGIN
  -- row_count / total_amount are filled once, right after the batch is created (they start at 0)
  IF NEW.kind <> OLD.kind OR NEW.period_start <> OLD.period_start OR NEW.period_end <> OLD.period_end
     OR (OLD.row_count <> 0 AND (NEW.row_count <> OLD.row_count OR NEW.total_amount <> OLD.total_amount))
     OR NEW.created_by <> OLD.created_by OR (OLD.status = 'voided' AND NEW.status <> 'voided') THEN
    RAISE EXCEPTION 'An export batch cannot be edited: void it and create a new one' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON accounting_exports
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON accounting_exports
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_02_export_rules BEFORE UPDATE ON accounting_exports
  FOR EACH ROW EXECUTE FUNCTION fn_export_rules();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON accounting_exports
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, export_id ON accounting_export_items
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('accounting_exports', 'export_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON accounting_export_items
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_export_item_rules BEFORE INSERT OR UPDATE ON accounting_export_items
  FOR EACH ROW EXECUTE FUNCTION fn_export_item_rules();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON accounting_export_items
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Create a batch of finance-approved invoices (by invoice date) or confirmed
-- payments (by payment date) that are not yet in a live batch.
CREATE OR REPLACE FUNCTION fn_create_accounting_export(
  p_organization_id UUID,
  p_kind            TEXT,
  p_period_start    DATE,
  p_period_end      DATE,
  p_created_by      UUID,
  p_file_path       TEXT DEFAULT NULL
)
RETURNS SETOF accounting_exports AS $$
DECLARE
  v_id      UUID;
  v_count   INTEGER;
  v_total   NUMERIC;
  v_result  accounting_exports;
BEGIN
  IF p_kind NOT IN ('invoices', 'payments') THEN
    RAISE EXCEPTION 'Kind must be invoices or payments' USING ERRCODE = 'PT422';
  END IF;
  IF p_organization_id IS NULL OR p_period_start IS NULL OR p_period_end IS NULL OR p_period_end < p_period_start THEN
    RAISE EXCEPTION 'A valid period is required' USING ERRCODE = 'PT422';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('acct_export:' || p_organization_id::text, 0));

  INSERT INTO accounting_exports (organization_id, kind, period_start, period_end, created_by, file_path)
  VALUES (p_organization_id, p_kind, p_period_start, p_period_end, p_created_by, p_file_path)
  RETURNING id INTO v_id;

  IF p_kind = 'invoices' THEN
    INSERT INTO accounting_export_items (organization_id, export_id, entity_type, entity_id, amount)
    SELECT i.organization_id, v_id, 'invoice', i.id, i.approved_payable_amount
      FROM invoices i
     WHERE i.organization_id = p_organization_id
       AND i.status IN ('approved_for_payment', 'partially_paid', 'paid')
       AND i.deleted_at IS NULL
       AND i.invoice_date BETWEEN p_period_start AND p_period_end
       AND NOT EXISTS (SELECT 1 FROM accounting_export_items x
                        WHERE x.organization_id = i.organization_id AND x.entity_type = 'invoice'
                          AND x.entity_id = i.id AND NOT x.voided);
  ELSE
    INSERT INTO accounting_export_items (organization_id, export_id, entity_type, entity_id, amount)
    SELECT py.organization_id, v_id, 'payment', py.id, py.amount_paid
      FROM payments py
     WHERE py.organization_id = p_organization_id
       AND py.status = 'confirmed'
       AND py.payment_date BETWEEN p_period_start AND p_period_end
       AND NOT EXISTS (SELECT 1 FROM accounting_export_items x
                        WHERE x.organization_id = py.organization_id AND x.entity_type = 'payment'
                          AND x.entity_id = py.id AND NOT x.voided);
  END IF;

  SELECT COUNT(*), COALESCE(SUM(amount), 0) INTO v_count, v_total
    FROM accounting_export_items WHERE export_id = v_id;
  IF v_count = 0 THEN
    RAISE EXCEPTION 'Nothing to export for this period' USING ERRCODE = 'PT422';
  END IF;

  UPDATE accounting_exports SET row_count = v_count, total_amount = v_total WHERE id = v_id;
  SELECT * INTO v_result FROM accounting_exports WHERE id = v_id;
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_void_accounting_export(
  p_organization_id UUID,
  p_export_id       UUID,
  p_reason          TEXT
)
RETURNS SETOF accounting_exports AS $$
DECLARE
  v_result accounting_exports;
BEGIN
  IF p_export_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('accounting_exports', p_export_id, p_organization_id);
  IF btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'A reason is required' USING ERRCODE = 'PT422';
  END IF;
  UPDATE accounting_exports SET status = 'voided', voided_at = NOW(), void_reason = p_reason
   WHERE id = p_export_id AND status = 'generated'
   RETURNING * INTO v_result;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The export is already voided' USING ERRCODE = 'PT409';
  END IF;
  UPDATE accounting_export_items SET voided = TRUE WHERE export_id = p_export_id;
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;

REVOKE ALL ON FUNCTION fn_create_accounting_export(UUID, TEXT, DATE, DATE, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_void_accounting_export(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_create_accounting_export(UUID, TEXT, DATE, DATE, UUID, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION fn_void_accounting_export(UUID, UUID, TEXT) TO service_role;


-- Ledger lines for the live items of every batch. An invoice becomes:
--   expense lines   approved gross, split across cost codes by contract allocation
--                   (any unallocated remainder has a NULL cost code)
--   retention line  approved retention withheld (negative: a liability)
--   tax line        approved tax
-- so the lines of an invoice add up to its approved payable amount.
-- A retention-release invoice is one line. A payment is one line.
CREATE OR REPLACE VIEW v_accounting_export_lines
WITH (security_invoker = true) AS
WITH inv AS (
  SELECT x.export_id, x.organization_id, i.id AS invoice_id, i.invoice_number, i.invoice_date,
         i.invoice_type, i.vendor_id, i.contract_id, i.currency,
         i.approved_gross_amount, i.approved_retention_amount, i.approved_payable_amount,
         c.contract_amount, t.project_id
    FROM accounting_export_items x
    JOIN invoices i  ON i.id = x.entity_id
    JOIN contracts c ON c.id = i.contract_id
    JOIN tasks t     ON t.id = c.task_id
   WHERE x.entity_type = 'invoice' AND NOT x.voided
), alloc AS (
  SELECT inv.*, cc.code AS cost_code, cc.gl_account,
         ROUND(inv.approved_gross_amount * a.amount / NULLIF(inv.contract_amount, 0), 2) AS line_amount
    FROM inv
    JOIN contract_budget_allocations a ON a.contract_id = inv.contract_id AND a.amount > 0
    JOIN budget_lines bl ON bl.id = a.budget_line_id
    JOIN cost_codes cc   ON cc.id = bl.cost_code_id
   WHERE inv.invoice_type IN ('progress', 'final')
)
SELECT export_id, organization_id, 'invoice'::text AS entity_type, invoice_id AS entity_id, invoice_number AS document_number,
       invoice_date AS document_date, vendor_id, project_id, 'expense'::text AS line_type,
       cost_code, gl_account, line_amount AS amount, currency
  FROM alloc WHERE line_amount IS NOT NULL
UNION ALL
SELECT inv.export_id, inv.organization_id, 'invoice', inv.invoice_id, inv.invoice_number, inv.invoice_date,
       inv.vendor_id, inv.project_id, 'expense', NULL, NULL,
       inv.approved_gross_amount - COALESCE((SELECT SUM(a.line_amount) FROM alloc a
                                              WHERE a.export_id = inv.export_id AND a.invoice_id = inv.invoice_id), 0),
       inv.currency
  FROM inv
 WHERE inv.invoice_type IN ('progress', 'final')
   AND inv.approved_gross_amount - COALESCE((SELECT SUM(a.line_amount) FROM alloc a
                                              WHERE a.export_id = inv.export_id AND a.invoice_id = inv.invoice_id), 0) <> 0
UNION ALL
SELECT export_id, organization_id, 'invoice', invoice_id, invoice_number, invoice_date,
       vendor_id, project_id, 'retention_held', NULL, NULL, -approved_retention_amount, currency
  FROM inv WHERE invoice_type IN ('progress', 'final') AND approved_retention_amount <> 0
UNION ALL
SELECT export_id, organization_id, 'invoice', invoice_id, invoice_number, invoice_date,
       vendor_id, project_id, 'tax', NULL, NULL,
       approved_payable_amount - approved_gross_amount + approved_retention_amount, currency
  FROM inv
 WHERE invoice_type IN ('progress', 'final')
   AND approved_payable_amount - approved_gross_amount + approved_retention_amount <> 0
UNION ALL
SELECT export_id, organization_id, 'invoice', invoice_id, invoice_number, invoice_date,
       vendor_id, project_id, 'retention_release', NULL, NULL, approved_payable_amount, currency
  FROM inv WHERE invoice_type = 'retention_release'
UNION ALL
SELECT x.export_id, x.organization_id, 'payment', py.id, py.transaction_reference, py.payment_date,
       i.vendor_id, t.project_id, 'payment', NULL, NULL, py.amount_paid, py.currency
  FROM accounting_export_items x
  JOIN payments py ON py.id = x.entity_id
  JOIN invoices i  ON i.id = py.invoice_id
  JOIN contracts c ON c.id = i.contract_id
  JOIN tasks t     ON t.id = c.task_id
 WHERE x.entity_type = 'payment' AND NOT x.voided;
COMMENT ON VIEW v_accounting_export_lines IS 'Ledger lines of live export batches (invoice: expense by cost code / GL account, retention, tax; payment: one line). Filter by export_id and organization_id.';


-- ----------------------------------------------------------------------------
-- 13.4  EXCHANGE RATES AND BASE-CURRENCY REPORTING
-- ----------------------------------------------------------------------------

CREATE TABLE exchange_rates (
  id               UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID           NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  from_currency    CHAR(3)        NOT NULL CHECK (from_currency ~ '^[A-Z]{3}$'),
  to_currency      CHAR(3)        NOT NULL CHECK (to_currency   ~ '^[A-Z]{3}$'),
  rate             NUMERIC(18,8)  NOT NULL CHECK (rate > 0),
  rate_date        DATE           NOT NULL,
  source           VARCHAR(20)    NOT NULL DEFAULT 'manual' CHECK (source IN ('manual', 'provider')),
  created_by       UUID           REFERENCES users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ    NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT chk_exchange_rates_pair CHECK (from_currency <> to_currency)
);
COMMENT ON TABLE  exchange_rates      IS 'Currency rates per organization (ROOT). 1 unit of from_currency = rate units of to_currency. Append-only: correct a rate by adding a newer row (the latest row for a date wins).';
CREATE INDEX idx_exchange_rates_lookup ON exchange_rates (organization_id, from_currency, to_currency, rate_date DESC, created_at DESC);

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON exchange_rates
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_created_by
  BEFORE INSERT OR UPDATE OF created_by ON exchange_rates
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('created_by');
CREATE TRIGGER trg_exchange_rates_append_only BEFORE UPDATE OR DELETE ON exchange_rates
  FOR EACH ROW EXECUTE FUNCTION fn_append_only();

-- Rate in force on a date: same currency = 1; direct rate; else the inverse of
-- the opposite pair; NULL when none exists.
CREATE OR REPLACE FUNCTION fn_fx_rate(p_org UUID, p_from CHAR, p_to CHAR, p_date DATE DEFAULT CURRENT_DATE)
RETURNS NUMERIC AS $$
  SELECT CASE
    WHEN p_from = p_to THEN 1::numeric
    ELSE COALESCE(
      (SELECT rate FROM public.exchange_rates
        WHERE organization_id = p_org AND from_currency = p_from AND to_currency = p_to AND rate_date <= p_date
        ORDER BY rate_date DESC, created_at DESC LIMIT 1),
      (SELECT 1 / rate FROM public.exchange_rates
        WHERE organization_id = p_org AND from_currency = p_to AND to_currency = p_from AND rate_date <= p_date
        ORDER BY rate_date DESC, created_at DESC LIMIT 1))
  END;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_convert_amount(p_org UUID, p_amount NUMERIC, p_from CHAR, p_to CHAR, p_date DATE DEFAULT CURRENT_DATE)
RETURNS NUMERIC AS $$
DECLARE
  v_rate NUMERIC;
BEGIN
  v_rate := fn_fx_rate(p_org, p_from, p_to, p_date);
  IF v_rate IS NULL THEN
    RAISE EXCEPTION 'No exchange rate from % to % on or before %', p_from, p_to, p_date USING ERRCODE = 'PT422';
  END IF;
  RETURN round(p_amount * v_rate, 2);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_fx_rate(UUID, CHAR, CHAR, DATE) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_convert_amount(UUID, NUMERIC, CHAR, CHAR, DATE) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_fx_rate(UUID, CHAR, CHAR, DATE) TO service_role;
GRANT EXECUTE ON FUNCTION fn_convert_amount(UUID, NUMERIC, CHAR, CHAR, DATE) TO service_role;

-- Contract financials in the organization's base currency, at today's rate.
-- When no rate exists the converted columns are NULL and fx_missing is TRUE.
CREATE OR REPLACE VIEW v_contract_financials_base
WITH (security_invoker = true) AS
SELECT
    f.organization_id, f.contract_id, f.contract_number, f.vendor_id, f.task_id, f.project_id,
    f.contract_status, f.currency AS contract_currency, s.currency AS base_currency,
    x.rate AS fx_rate, (x.rate IS NULL) AS fx_missing,
    ROUND(f.committed_cost            * x.rate, 2) AS committed_cost,
    ROUND(f.original_contract_amount  * x.rate, 2) AS original_contract_amount,
    ROUND(f.change_order_total        * x.rate, 2) AS change_order_total,
    ROUND(f.certified_amount          * x.rate, 2) AS certified_amount,
    ROUND(f.invoiced_amount           * x.rate, 2) AS invoiced_amount,
    ROUND(f.approved_cost             * x.rate, 2) AS approved_cost,
    ROUND(f.approved_payable          * x.rate, 2) AS approved_payable,
    ROUND(f.paid_cost                 * x.rate, 2) AS paid_cost,
    ROUND(f.outstanding_payable       * x.rate, 2) AS outstanding_payable,
    ROUND(f.retention_held            * x.rate, 2) AS retention_held,
    ROUND(f.remaining_contract_value  * x.rate, 2) AS remaining_contract_value
FROM v_contract_financials f
JOIN organization_settings s ON s.organization_id = f.organization_id
CROSS JOIN LATERAL (SELECT fn_fx_rate(f.organization_id, f.currency, s.currency, CURRENT_DATE) AS rate) x;
COMMENT ON VIEW v_contract_financials_base IS 'v_contract_financials converted to the organization base currency (organization_settings.currency) at the latest rate on or before today. fx_missing = TRUE when no rate is on file.';


-- ----------------------------------------------------------------------------
-- 13.5  CLOSEOUT
-- ----------------------------------------------------------------------------

CREATE TABLE contract_closeout (
  id                         UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id            UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id                UUID         NOT NULL UNIQUE REFERENCES contracts(id) ON DELETE RESTRICT,
  status                     VARCHAR(8)   NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'closed')),
  defect_liability_end_date  DATE,
  final_amount_confirmed     BOOLEAN      NOT NULL DEFAULT FALSE,
  claims_resolved            BOOLEAN      NOT NULL DEFAULT FALSE,
  documents_complete         BOOLEAN      NOT NULL DEFAULT FALSE,
  warranty_received          BOOLEAN      NOT NULL DEFAULT FALSE,
  notes                      TEXT,
  closed_at                  TIMESTAMPTZ,
  closed_by                  UUID         REFERENCES users(id) ON DELETE RESTRICT,
  created_at                 TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at                 TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_contract_closeout_closed CHECK (status = 'open' OR (closed_at IS NOT NULL AND closed_by IS NOT NULL))
);
COMMENT ON TABLE contract_closeout IS 'Closeout record of a contract (one per contract). CHILD of contracts. The manual confirmations (final amount, claims, documents, warranty) are set by the backend; status becomes closed only through fn_close_contract, which verifies every check. A closed record is final.';

CREATE OR REPLACE FUNCTION fn_contract_closeout_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_status TEXT;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'open' THEN
      RAISE EXCEPTION 'A closeout record starts open' USING ERRCODE = 'PT422';
    END IF;
    SELECT status INTO v_status FROM public.contracts WHERE id = NEW.contract_id;
    IF v_status NOT IN ('executed', 'active', 'completed') THEN
      RAISE EXCEPTION 'The contract is not executed (status: %)', v_status USING ERRCODE = 'PT422';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.status = 'closed' THEN
    RAISE EXCEPTION 'A closed contract closeout is final' USING ERRCODE = 'PT409';
  END IF;
  IF NEW.status = 'closed' AND COALESCE(current_setting('app.closeout_apply', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Use fn_close_contract to close a contract' USING ERRCODE = 'PT409';
  END IF;
  IF NEW.contract_id <> OLD.contract_id THEN
    RAISE EXCEPTION 'The contract cannot change' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, contract_id ON contract_closeout
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('contracts', 'contract_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON contract_closeout
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_contract_closeout_rules BEFORE INSERT OR UPDATE ON contract_closeout
  FOR EACH ROW EXECUTE FUNCTION fn_contract_closeout_rules();
CREATE TRIGGER trg_03_org_member_closed_by
  BEFORE INSERT OR UPDATE OF closed_by ON contract_closeout
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('closed_by');
CREATE TRIGGER trg_contract_closeout_updated_at BEFORE UPDATE ON contract_closeout
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON contract_closeout
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


CREATE TABLE punch_list_items (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  contract_id      UUID         NOT NULL REFERENCES contracts(id)     ON DELETE RESTRICT,
  milestone_id     UUID         REFERENCES milestones(id)             ON DELETE RESTRICT,
  description      TEXT         NOT NULL CHECK (btrim(description) <> ''),
  status           VARCHAR(10)  NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'corrected', 'verified')),
  due_date         DATE,
  raised_by        UUID         NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  raised_at        TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  corrected_at     TIMESTAMPTZ,
  verified_by      UUID         REFERENCES users(id) ON DELETE RESTRICT,
  verified_at      TIMESTAMPTZ,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_punch_verified CHECK (status <> 'verified' OR (verified_by IS NOT NULL AND verified_at IS NOT NULL)),
  CONSTRAINT chk_punch_corrected CHECK (status = 'open' OR corrected_at IS NOT NULL)
);
COMMENT ON TABLE punch_list_items IS 'Defects found at final inspection (punch list). CHILD of contracts. open -> corrected (vendor fixed it) -> verified (reinspection passed); a failed reinspection sends corrected back to open. Verified is final. Contract closeout needs every item verified.';
CREATE INDEX idx_punch_contract ON punch_list_items (contract_id, status);

CREATE OR REPLACE FUNCTION fn_punch_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'open' THEN
      RAISE EXCEPTION 'A punch item starts open' USING ERRCODE = 'PT422';
    END IF;
    RETURN NEW;
  END IF;
  IF OLD.status = 'verified' THEN
    RAISE EXCEPTION 'A verified punch item is final' USING ERRCODE = 'PT409';
  END IF;
  IF NEW.status <> OLD.status AND NOT (
       (OLD.status = 'open'      AND NEW.status = 'corrected')
    OR (OLD.status = 'corrected' AND NEW.status IN ('verified', 'open'))) THEN
    RAISE EXCEPTION 'A punch item cannot go from % to %', OLD.status, NEW.status USING ERRCODE = 'PT409';
  END IF;
  IF NEW.status = 'open' AND OLD.status = 'corrected' THEN
    NEW.corrected_at := NULL;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, contract_id ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('contracts', 'contract_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_milestone_id
  BEFORE INSERT OR UPDATE OF organization_id, milestone_id ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('milestones', 'milestone_id');
CREATE TRIGGER trg_02_punch_rules BEFORE INSERT OR UPDATE ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_punch_rules();
CREATE TRIGGER trg_03_org_member_raised_by
  BEFORE INSERT OR UPDATE OF raised_by ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('raised_by');
CREATE TRIGGER trg_03_org_member_verified_by
  BEFORE INSERT OR UPDATE OF verified_by ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('verified_by');
CREATE TRIGGER trg_punch_list_items_updated_at BEFORE UPDATE ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON punch_list_items
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Every condition a contract must meet before it is closed.
CREATE OR REPLACE FUNCTION fn_contract_closeout_checks(p_contract_id UUID)
RETURNS TABLE (check_name TEXT, passed BOOLEAN, detail TEXT) AS $$
  WITH c AS (SELECT * FROM public.contracts WHERE id = p_contract_id),
  co AS (SELECT * FROM public.contract_closeout WHERE contract_id = p_contract_id),
  ms AS (
    SELECT COUNT(*) FILTER (WHERE status NOT IN ('completed', 'cancelled'))                    AS open_ms,
           COUNT(*) FILTER (WHERE status = 'completed' AND certified_amount IS NULL)           AS uncertified
      FROM public.milestones WHERE contract_id = p_contract_id
  ), iv AS (
    SELECT COUNT(*) FILTER (WHERE status IN ('submitted', 'pm_approved', 'cost_approved',
                                             'revision_requested', 'on_hold'))                 AS in_review,
           COALESCE(SUM(approved_payable_amount) FILTER (WHERE status IN ('approved_for_payment', 'partially_paid', 'paid')), 0) AS approved_payable,
           COALESCE(SUM(approved_retention_amount) FILTER (WHERE invoice_type IN ('progress', 'final')
                      AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0)    AS withheld,
           COALESCE(SUM(approved_gross_amount) FILTER (WHERE invoice_type = 'retention_release'
                      AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0)    AS released
      FROM public.invoices WHERE contract_id = p_contract_id AND deleted_at IS NULL
  ), pd AS (
    SELECT COALESCE(SUM(py.amount_paid), 0) AS paid
      FROM public.payments py JOIN public.invoices i ON i.id = py.invoice_id
     WHERE i.contract_id = p_contract_id AND py.status = 'confirmed'
  ), cho AS (
    SELECT COUNT(*) AS pending FROM public.change_orders WHERE contract_id = p_contract_id AND status = 'submitted'
  ), pn AS (
    SELECT COUNT(*) AS open_items FROM public.punch_list_items WHERE contract_id = p_contract_id AND status <> 'verified'
  )
  SELECT 'contract_completed', (SELECT status = 'completed' FROM c),
         'Contract status: ' || COALESCE((SELECT status FROM c), 'not found')
  UNION ALL SELECT 'milestones_done', (SELECT open_ms = 0 FROM ms), (SELECT open_ms FROM ms) || ' milestone(s) still open'
  UNION ALL SELECT 'milestones_certified', (SELECT uncertified = 0 FROM ms), (SELECT uncertified FROM ms) || ' completed milestone(s) not certified'
  UNION ALL SELECT 'invoices_processed', (SELECT in_review = 0 FROM iv), (SELECT in_review FROM iv) || ' invoice(s) still in review'
  UNION ALL SELECT 'approved_invoices_paid', ((SELECT approved_payable FROM iv) - (SELECT paid FROM pd) <= 0),
         'Outstanding payable: ' || ((SELECT approved_payable FROM iv) - (SELECT paid FROM pd))
  UNION ALL SELECT 'retention_released', ((SELECT withheld FROM iv) - (SELECT released FROM iv) <= 0),
         'Retention still held: ' || ((SELECT withheld FROM iv) - (SELECT released FROM iv))
  UNION ALL SELECT 'change_orders_resolved', (SELECT pending = 0 FROM cho), (SELECT pending FROM cho) || ' change order(s) pending'
  UNION ALL SELECT 'punch_list_verified', (SELECT open_items = 0 FROM pn), (SELECT open_items FROM pn) || ' punch item(s) not verified'
  UNION ALL SELECT 'final_amount_confirmed', COALESCE((SELECT final_amount_confirmed FROM co), FALSE), 'Final contract amount confirmation'
  UNION ALL SELECT 'claims_resolved',        COALESCE((SELECT claims_resolved FROM co), FALSE),        'All claims resolved'
  UNION ALL SELECT 'documents_complete',     COALESCE((SELECT documents_complete FROM co), FALSE),     'Required documents submitted'
  UNION ALL SELECT 'warranty_received',      COALESCE((SELECT warranty_received FROM co), FALSE),      'Warranty documents received';
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION fn_close_contract(
  p_organization_id UUID,
  p_contract_id     UUID,
  p_closed_by       UUID
)
RETURNS SETOF contract_closeout AS $$
DECLARE
  v_failed  TEXT;
  v_rows    INTEGER;
  v_result  contract_closeout;
BEGIN
  IF p_contract_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('contracts', p_contract_id, p_organization_id);
  PERFORM 1 FROM contracts WHERE id = p_contract_id FOR UPDATE;

  INSERT INTO contract_closeout (organization_id, contract_id)
  VALUES (p_organization_id, p_contract_id) ON CONFLICT (contract_id) DO NOTHING;

  SELECT string_agg(check_name || ' (' || detail || ')', '; ') INTO v_failed
    FROM fn_contract_closeout_checks(p_contract_id) WHERE NOT passed;
  IF v_failed IS NOT NULL THEN
    RAISE EXCEPTION 'The contract cannot be closed: %', v_failed USING ERRCODE = 'PT422';
  END IF;

  PERFORM set_config('app.closeout_apply', 'on', true);
  UPDATE contract_closeout SET status = 'closed', closed_at = NOW(), closed_by = p_closed_by
   WHERE contract_id = p_contract_id AND status = 'open'
   RETURNING * INTO v_result;
  GET DIAGNOSTICS v_rows = ROW_COUNT;      -- before PERFORM, which would reset FOUND
  PERFORM set_config('app.closeout_apply', 'off', true);
  IF v_rows = 0 THEN
    RAISE EXCEPTION 'The contract is already closed' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;


CREATE TABLE project_closeout_documents (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id       UUID         NOT NULL REFERENCES projects(id)      ON DELETE RESTRICT,
  doc_type         VARCHAR(30)  NOT NULL
                                CHECK (doc_type IN ('as_built_drawings', 'warranties', 'operations_manuals',
                                       'testing_certificates', 'commissioning_reports', 'final_permits',
                                       'final_inspection_reports', 'contractor_performance_reports',
                                       'owner_acceptance')),
  title            VARCHAR(255),
  file_path        TEXT,
  status           VARCHAR(10)  NOT NULL DEFAULT 'required' CHECK (status IN ('required', 'received', 'accepted', 'waived')),
  received_at      TIMESTAMPTZ,
  accepted_by      UUID         REFERENCES users(id) ON DELETE RESTRICT,
  accepted_at      TIMESTAMPTZ,
  notes            TEXT,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_pcd_accepted CHECK (status <> 'accepted' OR (accepted_by IS NOT NULL AND accepted_at IS NOT NULL)),
  CONSTRAINT chk_pcd_waived   CHECK (status <> 'waived' OR btrim(COALESCE(notes, '')) <> '')
);
COMMENT ON TABLE project_closeout_documents IS 'Closeout documents of a project (as-builts, warranties, manuals, certificates, permits, reports, owner acceptance). CHILD of projects. required -> received -> accepted, or waived with a reason. fn_close_project needs none left required / received and an accepted owner_acceptance.';
CREATE INDEX idx_pcd_project ON project_closeout_documents (project_id, status);

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON project_closeout_documents
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('projects', 'project_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON project_closeout_documents
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_accepted_by
  BEFORE INSERT OR UPDATE OF accepted_by ON project_closeout_documents
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('accepted_by');
CREATE TRIGGER trg_project_closeout_documents_updated_at BEFORE UPDATE ON project_closeout_documents
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON project_closeout_documents
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();

-- Create a "required" row for every closeout document type that has none yet.
CREATE OR REPLACE FUNCTION fn_seed_project_closeout(p_organization_id UUID, p_project_id UUID)
RETURNS INTEGER AS $$
DECLARE
  v_n INTEGER;
BEGIN
  IF p_project_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('projects', p_project_id, p_organization_id);
  INSERT INTO project_closeout_documents (organization_id, project_id, doc_type)
  SELECT p_organization_id, p_project_id, t
    FROM unnest(ARRAY['as_built_drawings', 'warranties', 'operations_manuals', 'testing_certificates',
                      'commissioning_reports', 'final_permits', 'final_inspection_reports',
                      'contractor_performance_reports', 'owner_acceptance']) AS t
   WHERE NOT EXISTS (SELECT 1 FROM project_closeout_documents d WHERE d.project_id = p_project_id AND d.doc_type = t);
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_close_project(
  p_organization_id UUID,
  p_project_id      UUID,
  p_closed_by       UUID
)
RETURNS SETOF projects AS $$
DECLARE
  v_status   TEXT;
  v_open_c   INTEGER;
  v_unclosed INTEGER;
  v_docs     INTEGER;
  v_owner    BOOLEAN;
  v_result   projects;
BEGIN
  IF p_project_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org('projects', p_project_id, p_organization_id);
  SELECT status INTO v_status FROM projects WHERE id = p_project_id FOR UPDATE;
  IF v_status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'The project is already %', v_status USING ERRCODE = 'PT409';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM memberships WHERE organization_id = p_organization_id AND user_id = p_closed_by AND is_active) THEN
    RAISE EXCEPTION 'The user is not an active member' USING ERRCODE = 'PT403';
  END IF;

  SELECT COUNT(*) FILTER (WHERE c.status NOT IN ('completed', 'terminated')),
         COUNT(*) FILTER (WHERE c.status = 'completed'
                            AND NOT EXISTS (SELECT 1 FROM contract_closeout k WHERE k.contract_id = c.id AND k.status = 'closed'))
    INTO v_open_c, v_unclosed
    FROM contracts c JOIN tasks t ON t.id = c.task_id
   WHERE t.project_id = p_project_id AND c.status <> 'draft';
  IF v_open_c > 0 THEN
    RAISE EXCEPTION '% contract(s) are not completed or terminated', v_open_c USING ERRCODE = 'PT422';
  END IF;
  IF v_unclosed > 0 THEN
    RAISE EXCEPTION '% completed contract(s) are not closed out', v_unclosed USING ERRCODE = 'PT422';
  END IF;

  SELECT COUNT(*) FILTER (WHERE status IN ('required', 'received')),
         COALESCE(BOOL_OR(doc_type = 'owner_acceptance' AND status = 'accepted'), FALSE)
    INTO v_docs, v_owner
    FROM project_closeout_documents WHERE project_id = p_project_id;
  IF v_docs > 0 THEN
    RAISE EXCEPTION '% closeout document(s) are still required or not yet accepted', v_docs USING ERRCODE = 'PT422';
  END IF;
  IF NOT v_owner THEN
    RAISE EXCEPTION 'The owner acceptance has not been accepted' USING ERRCODE = 'PT422';
  END IF;

  UPDATE projects SET status = 'completed' WHERE id = p_project_id RETURNING * INTO v_result;
  RETURN NEXT v_result;
END;
$$ LANGUAGE plpgsql;


-- Lessons learned.
CREATE TABLE lessons_learned (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  project_id       UUID         NOT NULL REFERENCES projects(id)      ON DELETE RESTRICT,
  category         VARCHAR(30)  NOT NULL
                                CHECK (category IN ('cost_overrun', 'delay', 'vendor_performance',
                                       'underestimated_scope', 'procurement_strategy', 'contract_terms',
                                       'approval_bottleneck', 'missed_risk', 'other')),
  severity         VARCHAR(8)   NOT NULL DEFAULT 'medium' CHECK (severity IN ('low', 'medium', 'high')),
  description      TEXT         NOT NULL CHECK (btrim(description) <> ''),
  recommendation   TEXT,
  recorded_by      UUID         NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  deleted_at       TIMESTAMPTZ
);
COMMENT ON TABLE lessons_learned IS 'What went over budget, what caused delays, which vendors and strategies worked, which risks were missed. CHILD of projects.';
CREATE INDEX idx_lessons_project ON lessons_learned (project_id) WHERE deleted_at IS NULL;

CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, project_id ON lessons_learned
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('projects', 'project_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON lessons_learned
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_recorded_by
  BEFORE INSERT OR UPDATE OF recorded_by ON lessons_learned
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('recorded_by');
CREATE TRIGGER trg_lessons_learned_updated_at BEFORE UPDATE ON lessons_learned
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON lessons_learned
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- Vendor standing and multi-criteria performance scores.
ALTER TABLE vendors
  ADD COLUMN standing            VARCHAR(15) NOT NULL DEFAULT 'approved'
                                 CHECK (standing IN ('preferred', 'approved', 'conditional', 'suspended', 'do_not_invite')),
  ADD COLUMN standing_updated_at TIMESTAMPTZ,
  ADD COLUMN standing_updated_by UUID REFERENCES users(id) ON DELETE SET NULL;
COMMENT ON COLUMN vendors.standing IS 'Outcome of performance reviews, used when filtering vendors for new bid packages: preferred, approved, conditional, suspended, do_not_invite.';

CREATE TRIGGER trg_03_org_member_standing_updated_by
  BEFORE INSERT OR UPDATE OF standing_updated_by ON vendors
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('standing_updated_by');

CREATE OR REPLACE FUNCTION fn_valid_review_scores(p_scores JSONB)
RETURNS BOOLEAN AS $$
  SELECT jsonb_typeof(p_scores) = 'object'
     AND NOT EXISTS (
       SELECT 1 FROM jsonb_each(p_scores) e
        WHERE e.key NOT IN ('schedule', 'quality', 'safety', 'communication', 'invoice_accuracy',
                            'change_order_frequency', 'budget_performance', 'document_compliance', 'responsiveness')
           OR jsonb_typeof(e.value) <> 'number'
           OR (e.value)::text::numeric NOT BETWEEN 1 AND 5);
$$ LANGUAGE sql IMMUTABLE;

ALTER TABLE vendor_performance_reviews
  ADD COLUMN criteria_scores JSONB NOT NULL DEFAULT '{}'::jsonb
  CONSTRAINT chk_review_criteria_scores CHECK (fn_valid_review_scores(criteria_scores));
COMMENT ON COLUMN vendor_performance_reviews.criteria_scores IS 'Optional 1-5 scores per criterion: schedule, quality, safety, communication, invoice_accuracy, change_order_frequency, budget_performance, document_compliance, responsiveness.';


-- ----------------------------------------------------------------------------
-- 13.6  FINAL FINANCIAL AUDIT AND BENCHMARKS  (per organization, never across tenants)
-- ----------------------------------------------------------------------------

-- Original feasibility vs approved budget vs committed vs approved vs paid, for each project.
CREATE OR REPLACE VIEW v_project_final_audit
WITH (security_invoker = true) AS
SELECT
    pr.organization_id,
    pr.id                                    AS project_id,
    pr.name                                  AS project_name,
    pr.status                                AS project_status,
    o.id                                     AS opportunity_id,
    o.opportunity_type,
    o.estimated_units                        AS units,
    o.gross_floor_area_sqft,
    fm.total_development_cost                AS feasibility_cost,
    fm.gross_development_value               AS feasibility_revenue,
    pf.original_budget,
    pf.revised_budget,
    pf.committed_cost,
    pf.approved_cost,
    pf.paid_cost,
    pf.retention_held,
    pf.outstanding_payable                   AS unpaid_liabilities,
    co.change_order_total,
    co.original_contracts,
    pf.original_budget - fm.total_development_cost AS budget_vs_feasibility,
    pf.revised_budget  - pf.approved_cost    AS budget_variance,
    CASE WHEN o.estimated_units > 0 THEN ROUND(pf.paid_cost / o.estimated_units, 2) END       AS cost_per_unit,
    CASE WHEN o.gross_floor_area_sqft > 0 THEN ROUND(pf.paid_cost / o.gross_floor_area_sqft, 2) END AS cost_per_sqft,
    inc.actual_income,
    inc.actual_income - pf.paid_cost         AS final_profit,
    CASE WHEN pf.paid_cost > 0 THEN ROUND((inc.actual_income - pf.paid_cost) / pf.paid_cost * 100, 2) END AS final_roi_pct,
    (ms.last_actual_end - pr.estimated_end_date) AS schedule_variance_days
FROM projects pr
JOIN v_project_financials pf ON pf.project_id = pr.id
LEFT JOIN opportunities o ON o.project_id = pr.id
LEFT JOIN v_feasibility_metrics fm ON fm.opportunity_id = o.id AND fm.kind = 'base'
CROSS JOIN LATERAL (
    SELECT COALESCE(SUM(cf.change_order_total), 0)       AS change_order_total,
           COALESCE(SUM(cf.original_contract_amount), 0) AS original_contracts
      FROM v_contract_financials cf WHERE cf.project_id = pr.id
) co
CROSS JOIN LATERAL (
    SELECT COALESCE(SUM(e.amount), 0) AS actual_income
      FROM project_cash_entries e
     WHERE e.project_id = pr.id AND e.voided_at IS NULL AND e.basis = 'actual'
       AND e.category IN ('sales_income', 'rental_income', 'other_income')
) inc
CROSS JOIN LATERAL (
    SELECT MAX(m.actual_end_date) AS last_actual_end
      FROM milestones m JOIN tasks t ON t.id = m.task_id WHERE t.project_id = pr.id
) ms
WHERE pr.deleted_at IS NULL;
COMMENT ON VIEW v_project_final_audit IS 'Per project: feasibility vs original / revised budget vs committed vs approved vs paid, unpaid liabilities, retention, change orders, cost per unit and per sq ft, actual income and final profit / ROI, schedule variance. Filter by organization_id.';

-- Benchmark library from completed projects of the same organization.
CREATE OR REPLACE VIEW v_project_benchmarks
WITH (security_invoker = true) AS
SELECT
    a.organization_id, a.project_id, a.project_name, a.opportunity_type,
    a.units, a.gross_floor_area_sqft,
    a.feasibility_cost, a.committed_cost, a.paid_cost AS final_cost,
    a.cost_per_unit, a.cost_per_sqft,
    CASE WHEN a.original_contracts > 0 THEN ROUND(a.change_order_total / a.original_contracts * 100, 2) END AS change_order_pct,
    CASE WHEN a.feasibility_cost > 0
         THEN ROUND(100 - ABS(a.paid_cost - a.feasibility_cost) / a.feasibility_cost * 100, 2) END         AS forecast_accuracy_pct,
    a.schedule_variance_days,
    d.avg_milestone_delay_days
FROM v_project_final_audit a
CROSS JOIN LATERAL (
    SELECT ROUND(AVG(m.actual_end_date - m.baseline_end_date), 1) AS avg_milestone_delay_days
      FROM milestones m JOIN tasks t ON t.id = m.task_id
     WHERE t.project_id = a.project_id AND m.actual_end_date IS NOT NULL AND m.baseline_end_date IS NOT NULL
) d
WHERE a.project_status = 'completed';
COMMENT ON VIEW v_project_benchmarks IS 'One row per completed project: final cost, cost per unit / sq ft, change-order percentage, forecast accuracy against the feasibility estimate, schedule variance and average milestone delay.';

CREATE OR REPLACE VIEW v_trade_cost_benchmarks
WITH (security_invoker = true) AS
SELECT
    c.organization_id,
    tr.id                                   AS trade_id,
    tr.name                                 AS trade_name,
    COUNT(*)                                AS contracts,
    ROUND(AVG(c.contract_amount), 2)        AS avg_contract_amount,
    MIN(c.contract_amount)                  AS min_contract_amount,
    MAX(c.contract_amount)                  AS max_contract_amount,
    ROUND(AVG((c.contract_amount - c.original_contract_amount)
              / NULLIF(c.original_contract_amount, 0) * 100), 2) AS avg_change_order_pct
FROM contracts c
JOIN tasks t   ON t.id = c.task_id
JOIN trades tr ON tr.id = t.trade_id
WHERE c.status IN ('executed', 'active', 'completed')
GROUP BY c.organization_id, tr.id, tr.name;
COMMENT ON VIEW v_trade_cost_benchmarks IS 'Contract amounts and change-order percentage by trade, per organization (vendor pricing benchmark).';

CREATE OR REPLACE VIEW v_cycle_time_benchmarks
WITH (security_invoker = true) AS
SELECT
    i.organization_id,
    COUNT(*)                                                                    AS invoices,
    ROUND(AVG(EXTRACT(EPOCH FROM (fa.approved_at - i.submitted_at)) / 86400)::numeric, 1) AS avg_invoice_cycle_days,
    ROUND(AVG(EXTRACT(EPOCH FROM (i.paid_at - fa.approved_at)) / 86400)
          FILTER (WHERE i.paid_at IS NOT NULL)::numeric, 1)                     AS avg_payment_cycle_days
FROM invoices i
JOIN LATERAL (
    SELECT MAX(a.decided_at) AS approved_at
      FROM invoice_approvals a
     WHERE a.invoice_id = i.id AND a.stage = 'finance' AND a.decision IN ('approved', 'partial_approved', 'amount_adjusted')
) fa ON fa.approved_at IS NOT NULL
WHERE i.deleted_at IS NULL AND i.status IN ('approved_for_payment', 'partially_paid', 'paid')
GROUP BY i.organization_id;
COMMENT ON VIEW v_cycle_time_benchmarks IS 'Average days from invoice submission to finance approval, and from approval to payment, per organization.';


-- ----------------------------------------------------------------------------
-- 13.7  ROW-LEVEL SECURITY AND PRIVILEGES FOR SECTION 13
-- ----------------------------------------------------------------------------

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['opportunities', 'feasibility_scenarios', 'feasibility_reviews', 'funding_sources',
                           'funding_draws', 'project_cash_entries', 'accounting_exports',
                           'accounting_export_items', 'exchange_rates', 'contract_closeout',
                           'punch_list_items', 'project_closeout_documents', 'lessons_learned'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY org_read ON %I FOR SELECT TO authenticated USING (organization_id IN (SELECT fn_user_org_ids()))', t);
    EXECUTE format('REVOKE ALL ON %I FROM anon', t);
    EXECUTE format('REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON %I FROM authenticated', t);
    EXECUTE format('GRANT SELECT ON %I TO authenticated', t);
  END LOOP;
END $$;

-- Backend (service_role): no hard deletes anywhere; append-only tables get no UPDATE.
GRANT SELECT, INSERT, UPDATE ON opportunities, feasibility_scenarios, funding_sources, funding_draws,
      project_cash_entries, accounting_exports, accounting_export_items, contract_closeout,
      punch_list_items, project_closeout_documents, lessons_learned TO service_role;
GRANT SELECT, INSERT ON feasibility_reviews, exchange_rates TO service_role;

REVOKE ALL ON v_feasibility_metrics, v_project_cash_flow, v_accounting_export_lines, v_contract_financials_base,
              v_project_final_audit, v_project_benchmarks, v_trade_cost_benchmarks, v_cycle_time_benchmarks
  FROM anon;
GRANT SELECT ON v_feasibility_metrics, v_project_cash_flow, v_accounting_export_lines, v_contract_financials_base,
                v_project_final_audit, v_project_benchmarks, v_trade_cost_benchmarks, v_cycle_time_benchmarks
  TO authenticated, service_role;

REVOKE ALL ON FUNCTION fn_contract_closeout_checks(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION fn_contract_closeout_checks(UUID) TO authenticated, service_role;
REVOKE ALL ON FUNCTION fn_close_contract(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_close_project(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_seed_project_closeout(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_close_contract(UUID, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_close_project(UUID, UUID, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION fn_seed_project_closeout(UUID, UUID) TO service_role;


-- ============================================================================
-- SECTION 14: v4.6 APPLICATION-LAYER FOUNDATIONS IN THE DATABASE
-- ============================================================================
-- Moves the pieces the application layer needs into the database, so that every
-- tenant rule is enforced in one place:
--   14.1  Sign-in and organization context   (active organization, invitations, auth events)
--   14.2  Backend call layer                  (request context, audit log, idempotency, RPC catalogue)
--   14.3  File storage                        (file registry, per-organization paths, storage limit)
--   14.4  Scheduled reminders                 (reminder queue, generators, background jobs)
--   14.5  Billing provider                    (subscription sync, billing invoices, webhook handling)
--   14.6  AI review                           (reviews, findings, human decision, quota)
--   14.7  Usage views, row-level security and privileges
--
-- Adds 9 tables (67 -> 76) and 4 settings columns. Same tenancy rules as v4.1-v4.5:
-- organization_id on every tenant row, frozen once written, read-only for clients,
-- every write through service_role RPCs that take p_organization_id first.
-- Session settings (transaction-local, set by fn_set_request_context):
--   app.organization_id, app.user_id, app.request_id
-- ============================================================================


-- ----------------------------------------------------------------------------
-- 14.0  SETTINGS, PLAN LIMITS, FEATURE CHECK
-- ----------------------------------------------------------------------------

ALTER TABLE organization_settings
  ADD COLUMN reminders_enabled              BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN payment_due_warning_days       INTEGER NOT NULL DEFAULT 3  CHECK (payment_due_warning_days BETWEEN 0 AND 30),
  ADD COLUMN defect_liability_warning_days  INTEGER NOT NULL DEFAULT 14 CHECK (defect_liability_warning_days BETWEEN 0 AND 90),
  ADD COLUMN ai_review_enabled              BOOLEAN NOT NULL DEFAULT TRUE;
COMMENT ON COLUMN organization_settings.reminders_enabled IS 'Switch for automatic reminders (bid deadlines, payments due, defect liability, trial ending). Needs the automated_reminders plan feature for bid and payment reminders.';
COMMENT ON COLUMN organization_settings.payment_due_warning_days IS 'Warn finance this many days before an approved invoice falls due.';
COMMENT ON COLUMN organization_settings.defect_liability_warning_days IS 'Warn administrators this many days before a defect-liability period ends.';
COMMENT ON COLUMN organization_settings.ai_review_enabled IS 'Organization switch for AI review. Needs the ai_review plan feature.';

-- PLACEHOLDER limits: confirm with product before launch.
UPDATE plans SET limits = limits || '{"max_storage_mb": 5120}'::jsonb                                 WHERE code = 'core';
UPDATE plans SET limits = limits || '{"max_storage_mb": 51200, "max_ai_reviews_per_month": 200}'::jsonb WHERE code = 'pro';

-- Does the organization's live subscription include a feature flag (plans.features)?
CREATE OR REPLACE FUNCTION fn_org_has_feature(p_organization_id UUID, p_feature TEXT)
RETURNS BOOLEAN AS $$
  SELECT COALESCE(
    (SELECT (p.features ->> p_feature)::boolean
       FROM public.subscriptions s
       JOIN public.plans p ON p.id = s.plan_id
      WHERE s.organization_id = p_organization_id
        AND s.status IN ('trialing', 'active', 'past_due')
        AND (s.status <> 'trialing' OR s.trial_ends_at IS NULL OR s.trial_ends_at > NOW())
      LIMIT 1), FALSE);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;
REVOKE ALL ON FUNCTION fn_org_has_feature(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_org_has_feature(UUID, TEXT) TO service_role;


-- ----------------------------------------------------------------------------
-- 14.1  SIGN-IN AND ORGANIZATION CONTEXT
-- ----------------------------------------------------------------------------
-- Sign-in itself is Supabase Auth. The database adds: which organization a user
-- is working in, how invitations become memberships, and a security event log.

CREATE TABLE user_organization_context (
  user_id                 UUID         PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  active_organization_id  UUID         REFERENCES organizations(id) ON DELETE SET NULL,
  updated_at              TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE user_organization_context IS 'The organization a user is currently working in (global, one row per user). Set only through fn_set_active_organization; the active organization must be one the user is an active member of.';

CREATE OR REPLACE FUNCTION fn_user_context_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.active_organization_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.memberships m JOIN public.organizations o ON o.id = m.organization_id
        WHERE m.user_id = NEW.user_id AND m.organization_id = NEW.active_organization_id
          AND m.is_active AND o.status = 'active' AND o.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'The user is not an active member of that active organization' USING ERRCODE = 'PT403';
  END IF;
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_02_user_context_rules BEFORE INSERT OR UPDATE ON user_organization_context
  FOR EACH ROW EXECUTE FUNCTION fn_user_context_rules();


CREATE TABLE auth_events (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id          UUID          REFERENCES users(id) ON DELETE SET NULL,
  email            VARCHAR(255),
  organization_id  UUID          REFERENCES organizations(id) ON DELETE RESTRICT,
  event_type       VARCHAR(25)   NOT NULL
                                 CHECK (event_type IN ('sign_in', 'sign_out', 'sign_in_failed', 'password_reset',
                                        'org_switch', 'invitation_accepted', 'mfa_enrolled', 'mfa_removed')),
  ip_address       VARCHAR(64),
  user_agent       TEXT,
  metadata         JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(metadata) = 'object'),
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT chk_auth_events_subject CHECK (user_id IS NOT NULL OR email IS NOT NULL)
);
COMMENT ON TABLE auth_events IS 'Security event log: sign-ins, failures, organization switches, accepted invitations. User-scoped, not tenant-owned (a failed sign-in has no organization). Append-only. A user reads their own events; organization administrators read events of their organization.';
CREATE INDEX idx_auth_events_user ON auth_events (user_id, created_at DESC);
CREATE INDEX idx_auth_events_org  ON auth_events (organization_id, created_at DESC) WHERE organization_id IS NOT NULL;
CREATE TRIGGER trg_auth_events_append_only BEFORE UPDATE OR DELETE ON auth_events
  FOR EACH ROW EXECUTE FUNCTION fn_append_only();


-- Organizations the signed-in user can work in (clients read this view).
CREATE OR REPLACE VIEW v_my_organizations
WITH (security_invoker = true) AS
SELECT o.id AS organization_id, o.name, o.slug, o.timezone, m.role, m.invoice_approval_stages,
       COALESCE(c.active_organization_id = o.id, FALSE) AS is_active_context
  FROM memberships m
  JOIN organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
  LEFT JOIN user_organization_context c ON c.user_id = m.user_id
 WHERE m.user_id = auth.uid() AND m.is_active;
COMMENT ON VIEW v_my_organizations IS 'The signed-in user''s organizations with role and approval stages, and which one is the active context.';

-- Same for any user (backend, right after sign-in).
CREATE OR REPLACE FUNCTION fn_my_organizations(p_user_id UUID)
RETURNS TABLE (organization_id UUID, name TEXT, slug TEXT, timezone TEXT, role TEXT,
               invoice_approval_stages TEXT[], is_active_context BOOLEAN) AS $$
  SELECT o.id, o.name::text, o.slug::text, o.timezone::text, m.role::text, m.invoice_approval_stages,
         COALESCE(c.active_organization_id = o.id, FALSE)
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
    LEFT JOIN public.user_organization_context c ON c.user_id = m.user_id
   WHERE m.user_id = p_user_id AND m.is_active
   ORDER BY o.name;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Every request starts here: who is this user acting for, in which role, on which plan.
-- p_requested_org = the organization the client asked for (header / path); NULL = use
-- the stored active organization, or the only membership. More than one -> PT422.
CREATE OR REPLACE FUNCTION fn_resolve_organization_context(p_user_id UUID, p_requested_org UUID DEFAULT NULL)
RETURNS TABLE (organization_id UUID, organization_name TEXT, timezone TEXT, role TEXT,
               invoice_approval_stages TEXT[], plan_code TEXT, subscription_status TEXT, is_entitled BOOLEAN) AS $$
#variable_conflict use_column
DECLARE
  v_org   UUID := p_requested_org;
  v_n     INTEGER;
  v_ids   UUID[];
  v_org_status TEXT;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'A user is required' USING ERRCODE = 'PT403';
  END IF;

  IF v_org IS NULL THEN
    SELECT c.active_organization_id INTO v_org FROM public.user_organization_context c WHERE c.user_id = p_user_id;
    IF v_org IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.memberships m JOIN public.organizations o ON o.id = m.organization_id
          WHERE m.user_id = p_user_id AND m.organization_id = v_org AND m.is_active
            AND o.status = 'active' AND o.deleted_at IS NULL) THEN
      v_org := NULL;
    END IF;
  END IF;

  IF v_org IS NULL THEN
    SELECT COUNT(*), array_agg(m.organization_id)
      INTO v_n, v_ids
      FROM public.memberships m JOIN public.organizations o ON o.id = m.organization_id
     WHERE m.user_id = p_user_id AND m.is_active AND o.status = 'active' AND o.deleted_at IS NULL;
    IF v_n = 0 THEN
      RAISE EXCEPTION 'The user has no active organization' USING ERRCODE = 'PT403';
    ELSIF v_n > 1 THEN
      RAISE EXCEPTION 'Select an organization to continue' USING ERRCODE = 'PT422';
    END IF;
    v_org := v_ids[1];
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.memberships m
                  WHERE m.user_id = p_user_id AND m.organization_id = v_org AND m.is_active) THEN
    RAISE EXCEPTION 'The user is not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  SELECT o.status INTO v_org_status FROM public.organizations o WHERE o.id = v_org AND o.deleted_at IS NULL;
  IF v_org_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'The organization is suspended' USING ERRCODE = 'PT403';
  END IF;

  RETURN QUERY
  SELECT o.id, o.name::text, o.timezone::text, m.role::text, m.invoice_approval_stages,
         e.plan_code::text, e.subscription_status::text, COALESCE(e.is_entitled, FALSE)
    FROM public.organizations o
    JOIN public.memberships m ON m.organization_id = o.id AND m.user_id = p_user_id
    LEFT JOIN public.v_organization_entitlements e ON e.organization_id = o.id
   WHERE o.id = v_org;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_set_active_organization(p_user_id UUID, p_organization_id UUID)
RETURNS SETOF user_organization_context AS $$
DECLARE
  v_row user_organization_context;
BEGIN
  IF p_user_id IS NULL OR p_organization_id IS NULL THEN
    RAISE EXCEPTION 'A user and an organization are required' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO user_organization_context (user_id, active_organization_id)
  VALUES (p_user_id, p_organization_id)
  ON CONFLICT (user_id) DO UPDATE SET active_organization_id = EXCLUDED.active_organization_id
  RETURNING * INTO v_row;
  INSERT INTO auth_events (user_id, organization_id, event_type) VALUES (p_user_id, p_organization_id, 'org_switch');
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_record_auth_event(
  p_event_type TEXT, p_user_id UUID, p_email TEXT DEFAULT NULL, p_organization_id UUID DEFAULT NULL,
  p_ip TEXT DEFAULT NULL, p_user_agent TEXT DEFAULT NULL, p_metadata JSONB DEFAULT '{}'
)
RETURNS SETOF auth_events AS $$
DECLARE
  v_row auth_events;
BEGIN
  INSERT INTO auth_events (user_id, email, organization_id, event_type, ip_address, user_agent, metadata)
  VALUES (p_user_id, p_email, p_organization_id, p_event_type, p_ip, p_user_agent, COALESCE(p_metadata, '{}'::jsonb))
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

-- Role helpers for the backend.
CREATE OR REPLACE FUNCTION fn_user_role(p_organization_id UUID, p_user_id UUID)
RETURNS TEXT AS $$
  SELECT role::text FROM public.memberships
   WHERE organization_id = p_organization_id AND user_id = p_user_id AND is_active;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_require_role(p_organization_id UUID, p_user_id UUID, p_roles TEXT[])
RETURNS TEXT AS $$
DECLARE
  v_role TEXT := fn_user_role(p_organization_id, p_user_id);
BEGIN
  IF v_role IS NULL OR NOT (v_role = ANY (p_roles)) THEN
    RAISE EXCEPTION 'This action needs one of the roles: %', array_to_string(p_roles, ', ') USING ERRCODE = 'PT403';
  END IF;
  RETURN v_role;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;


-- Invitations: the token is generated by the backend, only its SHA-256 hash is stored.
CREATE OR REPLACE FUNCTION fn_create_invitation(
  p_organization_id UUID, p_email TEXT, p_role TEXT, p_token_hash TEXT, p_invited_by UUID,
  p_valid_days INTEGER DEFAULT 7
)
RETURNS SETOF organization_invitations AS $$
DECLARE
  v_row organization_invitations;
  v_email TEXT := lower(btrim(COALESCE(p_email, '')));
BEGIN
  PERFORM fn_require_role(p_organization_id, p_invited_by, ARRAY['admin']);
  IF v_email = '' OR v_email !~ '^[^@\s]+@[^@\s]+$' THEN
    RAISE EXCEPTION 'A valid email address is required' USING ERRCODE = 'PT422';
  END IF;
  IF p_valid_days IS NULL OR p_valid_days NOT BETWEEN 1 AND 30 THEN
    RAISE EXCEPTION 'An invitation is valid for 1 to 30 days' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM memberships m JOIN users u ON u.id = m.user_id
              WHERE m.organization_id = p_organization_id AND m.is_active AND lower(u.email) = v_email) THEN
    RAISE EXCEPTION 'That person is already a member' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO organization_invitations (organization_id, email, role, token_hash, status, invited_by, expires_at)
  VALUES (p_organization_id, v_email, p_role, p_token_hash, 'pending', p_invited_by,
          NOW() + make_interval(days => p_valid_days))
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_accept_invitation(p_token_hash TEXT, p_user_id UUID)
RETURNS SETOF memberships AS $$
DECLARE
  v_inv      organization_invitations;
  v_email    TEXT;
  v_m        memberships;
  v_inviter  UUID;
BEGIN
  SELECT * INTO v_inv FROM organization_invitations WHERE token_hash = p_token_hash FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_inv.status <> 'pending' THEN
    RAISE EXCEPTION 'The invitation is %', v_inv.status USING ERRCODE = 'PT409';
  END IF;
  IF v_inv.expires_at <= NOW() THEN
    RAISE EXCEPTION 'The invitation has expired' USING ERRCODE = 'PT409';
  END IF;

  SELECT lower(email) INTO v_email FROM users WHERE id = p_user_id AND is_active;
  IF v_email IS NULL OR v_email <> lower(v_inv.email) THEN
    RAISE EXCEPTION 'The invitation was sent to a different email address' USING ERRCODE = 'PT403';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM organizations WHERE id = v_inv.organization_id AND status = 'active' AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'The organization is suspended' USING ERRCODE = 'PT403';
  END IF;

  SELECT * INTO v_m FROM memberships WHERE organization_id = v_inv.organization_id AND user_id = p_user_id;
  IF FOUND AND v_m.is_active THEN
    RAISE EXCEPTION 'The user is already a member of this organization' USING ERRCODE = 'PT409';
  END IF;

  v_inviter := CASE WHEN EXISTS (SELECT 1 FROM memberships WHERE organization_id = v_inv.organization_id
                                   AND user_id = v_inv.invited_by AND is_active)
                    THEN v_inv.invited_by END;

  IF v_m.id IS NOT NULL THEN
    UPDATE memberships SET is_active = TRUE, role = v_inv.role, invited_by = v_inviter
     WHERE id = v_m.id RETURNING * INTO v_m;
  ELSE
    INSERT INTO memberships (organization_id, user_id, role, invited_by)
    VALUES (v_inv.organization_id, p_user_id, v_inv.role, v_inviter)
    RETURNING * INTO v_m;
  END IF;

  UPDATE organization_invitations SET status = 'accepted', accepted_by = p_user_id, accepted_at = NOW()
   WHERE id = v_inv.id;

  INSERT INTO user_organization_context (user_id, active_organization_id)
  VALUES (p_user_id, v_inv.organization_id)
  ON CONFLICT (user_id) DO UPDATE SET active_organization_id = COALESCE(user_organization_context.active_organization_id, EXCLUDED.active_organization_id);

  INSERT INTO auth_events (user_id, organization_id, event_type, metadata)
  VALUES (p_user_id, v_inv.organization_id, 'invitation_accepted', jsonb_build_object('role', v_inv.role));

  RETURN NEXT v_m;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_revoke_invitation(p_organization_id UUID, p_invitation_id UUID, p_revoked_by UUID)
RETURNS SETOF organization_invitations AS $$
DECLARE
  v_row organization_invitations;
BEGIN
  PERFORM fn_assert_in_org('organization_invitations', p_invitation_id, p_organization_id);
  PERFORM fn_require_role(p_organization_id, p_revoked_by, ARRAY['admin']);
  UPDATE organization_invitations SET status = 'revoked'
   WHERE id = p_invitation_id AND status = 'pending' RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Only a pending invitation can be revoked' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_expire_invitations()
RETURNS INTEGER AS $$
DECLARE
  v_n INTEGER;
BEGIN
  UPDATE organization_invitations SET status = 'expired' WHERE status = 'pending' AND expires_at <= NOW();
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;


-- ----------------------------------------------------------------------------
-- 14.2  BACKEND CALL LAYER
-- ----------------------------------------------------------------------------
-- The backend connects as service_role, so it must say who is acting. It calls
-- fn_set_request_context once at the start of each transaction; the audit log
-- then records the actor and request id on every change it makes.

CREATE TABLE audit_log (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  actor_user_id    UUID          REFERENCES users(id) ON DELETE SET NULL,
  action           VARCHAR(80)   NOT NULL CHECK (action ~ '^[a-z0-9_.]+$'),
  entity_type      VARCHAR(60),
  entity_id        UUID,
  details          JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(details) = 'object'),
  request_id       VARCHAR(100),
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp()
);
COMMENT ON TABLE audit_log IS 'Who did what, per organization (ROOT, append-only). Rows are written by the audit trigger on the key tables (created / updated with old -> new / deleted) and by fn_write_audit for business events. actor_user_id comes from fn_set_request_context; it is NULL for system actions such as webhooks and scheduled jobs. Readable by organization administrators.';
CREATE INDEX idx_audit_log_org_time   ON audit_log (organization_id, created_at DESC);
CREATE INDEX idx_audit_log_entity     ON audit_log (organization_id, entity_type, entity_id, created_at DESC);
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON audit_log
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_audit_log_append_only BEFORE UPDATE OR DELETE ON audit_log
  FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE OR REPLACE FUNCTION fn_set_request_context(
  p_organization_id UUID, p_user_id UUID DEFAULT NULL, p_request_id TEXT DEFAULT NULL
)
RETURNS VOID AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = p_organization_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Organization not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_user_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.memberships WHERE organization_id = p_organization_id AND user_id = p_user_id AND is_active) THEN
    RAISE EXCEPTION 'The user is not an active member of this organization' USING ERRCODE = 'PT403';
  END IF;
  PERFORM set_config('app.organization_id', p_organization_id::text, true);
  PERFORM set_config('app.user_id', COALESCE(p_user_id::text, ''), true);
  PERFORM set_config('app.request_id', COALESCE(left(p_request_id, 100), ''), true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_write_audit(
  p_organization_id UUID, p_action TEXT, p_entity_type TEXT DEFAULT NULL, p_entity_id UUID DEFAULT NULL,
  p_details JSONB DEFAULT '{}'
)
RETURNS UUID AS $$
DECLARE
  v_id UUID;
BEGIN
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details, request_id)
  VALUES (p_organization_id,
          NULLIF(current_setting('app.user_id', true), '')::uuid,
          p_action, p_entity_type, p_entity_id, COALESCE(p_details, '{}'::jsonb),
          NULLIF(current_setting('app.request_id', true), ''))
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Generic change trigger. TG_ARGV[0] = entity label, TG_ARGV[1] = comma list of columns to leave out.
CREATE OR REPLACE FUNCTION fn_audit_row_change()
RETURNS TRIGGER AS $$
DECLARE
  v_label   TEXT   := TG_ARGV[0];
  v_skip    TEXT[] := ARRAY['updated_at', 'created_at'] || COALESCE(string_to_array(NULLIF(TG_ARGV[1], ''), ','), ARRAY[]::text[]);
  v_old     JSONB;
  v_new     JSONB;
  v_row     JSONB;
  v_diff    JSONB := '{}'::jsonb;
  v_key     TEXT;
  v_org     UUID;
  v_entity  UUID;
  v_action  TEXT;
  v_details JSONB;
BEGIN
  v_row := CASE WHEN TG_OP = 'DELETE' THEN to_jsonb(OLD) ELSE to_jsonb(NEW) END;
  v_org := (v_row ->> 'organization_id')::uuid;
  v_entity := COALESCE((v_row ->> 'id')::uuid, v_org);

  IF TG_OP = 'INSERT' THEN
    v_action := v_label || '.created';
    v_details := jsonb_build_object('new', v_row - v_skip);
  ELSIF TG_OP = 'UPDATE' THEN
    v_old := to_jsonb(OLD);
    v_new := to_jsonb(NEW);
    FOR v_key IN SELECT jsonb_object_keys(v_new) LOOP
      IF NOT (v_key = ANY (v_skip)) AND (v_old -> v_key) IS DISTINCT FROM (v_new -> v_key) THEN
        v_diff := v_diff || jsonb_build_object(v_key, jsonb_build_array(v_old -> v_key, v_new -> v_key));
      END IF;
    END LOOP;
    IF v_diff = '{}'::jsonb THEN
      RETURN NULL;
    END IF;
    v_action := v_label || '.updated';
    v_details := jsonb_build_object('changes', v_diff);
  ELSE
    v_action := v_label || '.deleted';
    v_details := jsonb_build_object('old', v_row - v_skip);
  END IF;

  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details, request_id)
  VALUES (v_org, NULLIF(current_setting('app.user_id', true), '')::uuid, v_action, v_label, v_entity, v_details,
          NULLIF(current_setting('app.request_id', true), ''));
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('memberships',               'membership',          ''),
      ('organization_invitations',  'invitation',          'token_hash'),
      ('organization_settings',     'organization_settings', ''),
      ('subscriptions',             'subscription',        ''),
      ('vendors',                   'vendor',              ''),
      ('vendor_bank_accounts',      'vendor_bank_account', 'secret_ref'),
      ('projects',                  'project',             ''),
      ('opportunities',             'opportunity',         ''),
      ('awards',                    'award',               ''),
      ('contracts',                 'contract',            ''),
      ('change_orders',             'change_order',        ''),
      ('invoices',                  'invoice',             ''),
      ('payments',                  'payment',             ''),
      ('budgets',                   'budget',              ''),
      ('accounting_exports',        'accounting_export',   ''),
      ('contract_closeout',         'contract_closeout',   ''),
      ('funding_sources',           'funding_source',      '')
    ) AS t(tbl, label, skip) LOOP
    EXECUTE format('CREATE TRIGGER trg_09_audit AFTER INSERT OR UPDATE OR DELETE ON %I
                      FOR EACH ROW EXECUTE FUNCTION fn_audit_row_change(%L, %L)', r.tbl, r.label, r.skip);
  END LOOP;
END $$;


-- Safe retries: the backend sends an idempotency key with each mutating RPC call.
CREATE TABLE idempotency_keys (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  rpc_name         VARCHAR(100)  NOT NULL,
  idem_key         VARCHAR(200)  NOT NULL CHECK (btrim(idem_key) <> ''),
  request_hash     VARCHAR(64)   NOT NULL,
  status           VARCHAR(12)   NOT NULL DEFAULT 'in_progress' CHECK (status IN ('in_progress', 'completed')),
  response         JSONB,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  expires_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW() + INTERVAL '24 hours',
  CONSTRAINT uq_idempotency UNIQUE (organization_id, rpc_name, idem_key)
);
COMMENT ON TABLE idempotency_keys IS 'Idempotency keys for backend RPC calls (ROOT). A retried call with the same key and the same request returns the stored response instead of running twice; the same key with a different request is refused. Backend only; expired keys are purged.';
CREATE INDEX idx_idempotency_expires ON idempotency_keys (expires_at);
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON idempotency_keys
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();

CREATE OR REPLACE FUNCTION fn_idempotency_begin(p_organization_id UUID, p_rpc_name TEXT, p_key TEXT, p_request_hash TEXT)
RETURNS TABLE (state TEXT, response JSONB) AS $$
DECLARE
  v_row idempotency_keys;
  v_ins UUID;
BEGIN
  INSERT INTO idempotency_keys (organization_id, rpc_name, idem_key, request_hash)
  VALUES (p_organization_id, p_rpc_name, p_key, p_request_hash)
  ON CONFLICT ON CONSTRAINT uq_idempotency DO NOTHING
  RETURNING id INTO v_ins;
  IF v_ins IS NOT NULL THEN
    RETURN QUERY SELECT 'new'::text, NULL::jsonb;
    RETURN;
  END IF;

  SELECT * INTO v_row FROM idempotency_keys
   WHERE organization_id = p_organization_id AND rpc_name = p_rpc_name AND idem_key = p_key FOR UPDATE;
  IF v_row.expires_at <= NOW() THEN
    UPDATE idempotency_keys SET request_hash = p_request_hash, status = 'in_progress', response = NULL,
           created_at = NOW(), expires_at = NOW() + INTERVAL '24 hours'
     WHERE id = v_row.id;
    RETURN QUERY SELECT 'new'::text, NULL::jsonb;
    RETURN;
  END IF;
  IF v_row.request_hash <> p_request_hash THEN
    RAISE EXCEPTION 'The idempotency key was already used for a different request' USING ERRCODE = 'PT409';
  END IF;
  IF v_row.status = 'completed' THEN
    RETURN QUERY SELECT 'replay'::text, v_row.response;
  ELSE
    RETURN QUERY SELECT 'in_progress'::text, NULL::jsonb;
  END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_idempotency_complete(p_organization_id UUID, p_rpc_name TEXT, p_key TEXT, p_response JSONB)
RETURNS VOID AS $$
BEGIN
  UPDATE idempotency_keys SET status = 'completed', response = p_response
   WHERE organization_id = p_organization_id AND rpc_name = p_rpc_name AND idem_key = p_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown idempotency key' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_purge_idempotency_keys()
RETURNS INTEGER AS $$
DECLARE
  v_n INTEGER;
BEGIN
  DELETE FROM idempotency_keys WHERE expires_at <= NOW();
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Self-documenting list of what the backend can call.
CREATE OR REPLACE VIEW v_backend_rpc_catalog AS
SELECT p.proname::text                                   AS function_name,
       pg_get_function_identity_arguments(p.oid)         AS arguments,
       pg_get_function_result(p.oid)                     AS returns,
       (p.proargnames IS NOT NULL AND p.proargnames[1] = 'p_organization_id') AS tenant_scoped,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS callable_by_clients,
       obj_description(p.oid, 'pg_proc')                 AS description
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
 WHERE n.nspname = 'public'
   AND p.prokind = 'f'
   AND p.prorettype <> 'trigger'::regtype
   AND p.proname LIKE ANY (ARRAY['fn\_%', 'transition\_%'])
   AND has_function_privilege('service_role', p.oid, 'EXECUTE');
COMMENT ON VIEW v_backend_rpc_catalog IS 'Database functions the backend (service_role) can call: name, arguments, result, whether the first argument is p_organization_id, and whether signed-in clients can also call it. Backend only.';

REVOKE ALL ON FUNCTION fn_my_organizations(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_resolve_organization_context(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_set_active_organization(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_record_auth_event(TEXT, UUID, TEXT, UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_user_role(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_require_role(UUID, UUID, TEXT[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_create_invitation(UUID, TEXT, TEXT, TEXT, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_accept_invitation(TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_revoke_invitation(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_expire_invitations() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_set_request_context(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_write_audit(UUID, TEXT, TEXT, UUID, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_idempotency_begin(UUID, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_idempotency_complete(UUID, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_purge_idempotency_keys() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_my_organizations(UUID), fn_resolve_organization_context(UUID, UUID),
      fn_set_active_organization(UUID, UUID), fn_record_auth_event(TEXT, UUID, TEXT, UUID, TEXT, TEXT, JSONB),
      fn_user_role(UUID, UUID), fn_require_role(UUID, UUID, TEXT[]),
      fn_create_invitation(UUID, TEXT, TEXT, TEXT, UUID, INTEGER), fn_accept_invitation(TEXT, UUID),
      fn_revoke_invitation(UUID, UUID, UUID), fn_expire_invitations(),
      fn_set_request_context(UUID, UUID, TEXT), fn_write_audit(UUID, TEXT, TEXT, UUID, JSONB),
      fn_idempotency_begin(UUID, TEXT, TEXT, TEXT), fn_idempotency_complete(UUID, TEXT, TEXT, JSONB),
      fn_purge_idempotency_keys() TO service_role;


-- ----------------------------------------------------------------------------
-- 14.3  FILE STORAGE
-- ----------------------------------------------------------------------------
-- Bytes live in Supabase Storage (private bucket "documents"). The database
-- keeps the registry: which file belongs to which organization and record, its
-- size and checksum, its scan result, and the plan storage limit. Every object
-- path starts with the organization id, so storage policies can check tenancy
-- from the path alone.

CREATE TABLE files (
  id                       UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id          UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  bucket                   VARCHAR(63)   NOT NULL DEFAULT 'documents',
  object_path              TEXT          NOT NULL,
  original_name            VARCHAR(255)  NOT NULL CHECK (btrim(original_name) <> ''),
  mime_type                VARCHAR(150)  NOT NULL CHECK (btrim(mime_type) <> ''),
  size_bytes               BIGINT        NOT NULL CHECK (size_bytes >= 0 AND size_bytes <= 524288000),
  checksum_sha256          CHAR(64)      CHECK (checksum_sha256 ~ '^[0-9a-f]{64}$'),
  purpose                  VARCHAR(30)   NOT NULL
                                         CHECK (purpose IN ('invoice', 'payment_proof', 'lien_waiver', 'vendor_document',
                                                'project_document', 'bid_attachment', 'contract_document',
                                                'closeout_document', 'feasibility', 'import', 'other')),
  entity_type              VARCHAR(30)   CHECK (entity_type IN ('project', 'vendor', 'bid_package', 'bid_submission',
                                                'contract', 'change_order', 'milestone', 'invoice', 'payment',
                                                'opportunity', 'punch_list_item')),
  entity_id                UUID,
  status                   VARCHAR(12)   NOT NULL DEFAULT 'pending'
                                         CHECK (status IN ('pending', 'available', 'quarantined', 'deleted')),
  scan_status              VARCHAR(10)   NOT NULL DEFAULT 'pending'
                                         CHECK (scan_status IN ('pending', 'clean', 'infected', 'skipped')),
  uploaded_by              UUID          REFERENCES users(id) ON DELETE RESTRICT,
  uploaded_by_contact_id   UUID          REFERENCES vendor_contacts(id) ON DELETE SET NULL,
  created_at               TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  available_at             TIMESTAMPTZ,
  deleted_at               TIMESTAMPTZ,
  updated_at               TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_files_object UNIQUE (bucket, object_path),
  CONSTRAINT chk_files_path_org    CHECK (left(object_path, 37) = organization_id::text || '/'),
  CONSTRAINT chk_files_path_safe   CHECK (object_path !~ '(^|/)\.\.(/|$)'),
  CONSTRAINT chk_files_entity_pair CHECK ((entity_type IS NULL) = (entity_id IS NULL)),
  CONSTRAINT chk_files_uploader    CHECK (uploaded_by IS NOT NULL OR uploaded_by_contact_id IS NOT NULL),
  CONSTRAINT chk_files_available   CHECK (status <> 'available' OR (checksum_sha256 IS NOT NULL AND scan_status IN ('clean', 'skipped'))),
  CONSTRAINT chk_files_deleted     CHECK (status <> 'deleted' OR deleted_at IS NOT NULL)
);
COMMENT ON TABLE  files IS 'Registry of files kept in Supabase Storage (ROOT). object_path must start with the organization id (checked here and by the storage policy). A file starts pending, becomes available once uploaded and virus-scanned clean, and can be quarantined or deleted (soft). Metadata is immutable. Storage use counts against the plan limit max_storage_mb.';
COMMENT ON COLUMN files.entity_type IS 'The record the file belongs to (optional). It must exist in the same organization.';
CREATE INDEX idx_files_org_status ON files (organization_id, status);
CREATE INDEX idx_files_entity     ON files (organization_id, entity_type, entity_id) WHERE deleted_at IS NULL;

CREATE OR REPLACE FUNCTION fn_file_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_ok     BOOLEAN;
  v_table  TEXT;
  v_limit  NUMERIC;
  v_used   BIGINT;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'pending' THEN
      RAISE EXCEPTION 'A new file starts pending' USING ERRCODE = 'PT422';
    END IF;

    IF NEW.entity_type IS NOT NULL THEN
      v_table := CASE NEW.entity_type
        WHEN 'project' THEN 'projects' WHEN 'vendor' THEN 'vendors' WHEN 'bid_package' THEN 'bid_packages'
        WHEN 'bid_submission' THEN 'bid_submissions' WHEN 'contract' THEN 'contracts'
        WHEN 'change_order' THEN 'change_orders' WHEN 'milestone' THEN 'milestones'
        WHEN 'invoice' THEN 'invoices' WHEN 'payment' THEN 'payments'
        WHEN 'opportunity' THEN 'opportunities' WHEN 'punch_list_item' THEN 'punch_list_items' END;
      EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE id = $1 AND organization_id = $2)', v_table)
        INTO v_ok USING NEW.entity_id, NEW.organization_id;
      IF NOT v_ok THEN
        RAISE EXCEPTION 'The % does not exist in this organization', NEW.entity_type USING ERRCODE = 'PT422';
      END IF;
    END IF;

    v_limit := public.fn_plan_limit(NEW.organization_id, 'max_storage_mb');
    IF v_limit IS NOT NULL THEN
      PERFORM pg_advisory_xact_lock(hashtextextended(NEW.organization_id::text || ':storage', 0));
      SELECT COALESCE(SUM(size_bytes), 0) INTO v_used
        FROM public.files WHERE organization_id = NEW.organization_id AND status <> 'deleted';
      IF v_used + NEW.size_bytes > v_limit * 1024 * 1024 THEN
        RAISE EXCEPTION 'Plan storage limit reached: the current plan allows % MB', v_limit::bigint
          USING ERRCODE = 'PT402';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE: identity and metadata are fixed
  IF NEW.bucket <> OLD.bucket OR NEW.object_path <> OLD.object_path OR NEW.original_name <> OLD.original_name
     OR NEW.mime_type <> OLD.mime_type OR NEW.size_bytes <> OLD.size_bytes OR NEW.purpose <> OLD.purpose
     OR NEW.entity_type IS DISTINCT FROM OLD.entity_type OR NEW.entity_id IS DISTINCT FROM OLD.entity_id
     OR (OLD.checksum_sha256 IS NOT NULL AND NEW.checksum_sha256 IS DISTINCT FROM OLD.checksum_sha256) THEN
    RAISE EXCEPTION 'File metadata cannot be edited' USING ERRCODE = 'PT409';
  END IF;

  IF NEW.status <> OLD.status THEN
    IF OLD.status = 'deleted' THEN
      RAISE EXCEPTION 'A deleted file cannot come back' USING ERRCODE = 'PT409';
    END IF;
    IF NOT ((OLD.status = 'pending'     AND NEW.status IN ('available', 'quarantined', 'deleted'))
         OR (OLD.status = 'available'   AND NEW.status IN ('quarantined', 'deleted'))
         OR (OLD.status = 'quarantined' AND NEW.status IN ('available', 'deleted'))) THEN
      RAISE EXCEPTION 'A file cannot go from % to %', OLD.status, NEW.status USING ERRCODE = 'PT409';
    END IF;
    IF NEW.status = 'available' THEN NEW.available_at := COALESCE(NEW.available_at, NOW()); END IF;
    IF NEW.status = 'deleted'   THEN NEW.deleted_at   := COALESCE(NEW.deleted_at, NOW());   END IF;
  END IF;
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON files
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_uploaded_by_contact_id
  BEFORE INSERT OR UPDATE OF organization_id, uploaded_by_contact_id ON files
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('vendor_contacts', 'uploaded_by_contact_id');
CREATE TRIGGER trg_02_file_rules BEFORE INSERT OR UPDATE ON files
  FOR EACH ROW EXECUTE FUNCTION fn_file_rules();
CREATE TRIGGER trg_03_org_member_uploaded_by
  BEFORE INSERT OR UPDATE OF uploaded_by ON files
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('uploaded_by');
CREATE TRIGGER trg_block_delete BEFORE DELETE ON files
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();
CREATE TRIGGER trg_09_audit AFTER INSERT OR UPDATE OR DELETE ON files
  FOR EACH ROW EXECUTE FUNCTION fn_audit_row_change('file', '');

-- Canonical object path: <organization id>/<purpose>/<yyyy>/<mm>/<uuid>-<safe file name>
CREATE OR REPLACE FUNCTION fn_storage_path(p_organization_id UUID, p_purpose TEXT, p_filename TEXT)
RETURNS TEXT AS $$
  SELECT p_organization_id::text || '/' || p_purpose || '/' || to_char(NOW(), 'YYYY/MM') || '/'
         || gen_random_uuid()::text || '-'
         || left(COALESCE(NULLIF(trim(both '._-' from regexp_replace(COALESCE(p_filename, ''), '[^A-Za-z0-9._-]+', '_', 'g')), ''), 'file'), 120);
$$ LANGUAGE sql VOLATILE;

-- 1. Backend registers the file and gets the path to create a signed upload URL.
CREATE OR REPLACE FUNCTION fn_register_file(
  p_organization_id UUID, p_purpose TEXT, p_filename TEXT, p_mime_type TEXT, p_size_bytes BIGINT,
  p_entity_type TEXT DEFAULT NULL, p_entity_id UUID DEFAULT NULL,
  p_uploaded_by UUID DEFAULT NULL, p_uploaded_by_contact_id UUID DEFAULT NULL, p_bucket TEXT DEFAULT 'documents'
)
RETURNS SETOF files AS $$
DECLARE
  v_row files;
BEGIN
  IF p_organization_id IS NULL THEN
    RAISE EXCEPTION 'An organization is required' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO files (organization_id, bucket, object_path, original_name, mime_type, size_bytes, purpose,
                     entity_type, entity_id, uploaded_by, uploaded_by_contact_id)
  VALUES (p_organization_id, p_bucket, fn_storage_path(p_organization_id, p_purpose, p_filename),
          p_filename, p_mime_type, p_size_bytes, p_purpose, p_entity_type, p_entity_id,
          p_uploaded_by, p_uploaded_by_contact_id)
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

-- 2. After the upload and the virus scan: clean / skipped -> available, infected -> quarantined.
CREATE OR REPLACE FUNCTION fn_complete_file_upload(
  p_organization_id UUID, p_file_id UUID, p_checksum_sha256 TEXT, p_scan_status TEXT
)
RETURNS SETOF files AS $$
DECLARE
  v_row files;
BEGIN
  PERFORM fn_assert_in_org('files', p_file_id, p_organization_id);
  IF p_scan_status NOT IN ('clean', 'infected', 'skipped') THEN
    RAISE EXCEPTION 'Scan status must be clean, infected or skipped' USING ERRCODE = 'PT422';
  END IF;
  UPDATE files
     SET checksum_sha256 = lower(p_checksum_sha256), scan_status = p_scan_status,
         status = CASE WHEN p_scan_status = 'infected' THEN 'quarantined' ELSE 'available' END
   WHERE id = p_file_id AND status = 'pending'
   RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Only a pending file can be completed' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_delete_file(p_organization_id UUID, p_file_id UUID)
RETURNS SETOF files AS $$
DECLARE
  v_row files;
BEGIN
  PERFORM fn_assert_in_org('files', p_file_id, p_organization_id);
  UPDATE files SET status = 'deleted' WHERE id = p_file_id AND status <> 'deleted' RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'The file is already deleted' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION fn_register_file(UUID, TEXT, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, UUID, TEXT) IS 'Step 1 of an upload: registers a pending file and returns its object_path for the signed upload URL.';
COMMENT ON FUNCTION fn_complete_file_upload(UUID, UUID, TEXT, TEXT) IS 'Step 2 of an upload: stores the checksum and scan result; clean or skipped makes the file available, infected quarantines it.';

REVOKE ALL ON FUNCTION fn_storage_path(UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_register_file(UUID, TEXT, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_complete_file_upload(UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_delete_file(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_storage_path(UUID, TEXT, TEXT), fn_register_file(UUID, TEXT, TEXT, TEXT, BIGINT, TEXT, UUID, UUID, UUID, TEXT),
      fn_complete_file_upload(UUID, UUID, TEXT, TEXT), fn_delete_file(UUID, UUID) TO service_role;


-- ----------------------------------------------------------------------------
-- 14.4  SCHEDULED REMINDERS
-- ----------------------------------------------------------------------------
-- A reminder queue the backend drains. pg_cron fills it (fn_enqueue_reminders);
-- a worker claims due rows (fn_claim_due_reminders), sends the email and reports
-- back (fn_complete_reminder). Per organization: automated_reminders plan feature,
-- the reminders_enabled setting, reminder_days_before, payment and defect-liability
-- warning days. Bid milestones keep their own alerts (milestone_alerts).

CREATE TABLE reminders (
  id                           UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id              UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  kind                         VARCHAR(30)   NOT NULL
                                             CHECK (kind IN ('bid_deadline', 'payment_due', 'payment_overdue',
                                                    'defect_liability_ending', 'trial_ending')),
  recipient_type               VARCHAR(15)   NOT NULL CHECK (recipient_type IN ('user', 'vendor_contact')),
  recipient_user_id            UUID          REFERENCES users(id) ON DELETE RESTRICT,
  recipient_vendor_contact_id  UUID          REFERENCES vendor_contacts(id) ON DELETE RESTRICT,
  entity_type                  VARCHAR(30)   NOT NULL,
  entity_id                    UUID          NOT NULL,
  channel                      VARCHAR(8)    NOT NULL DEFAULT 'email' CHECK (channel IN ('email', 'in_app', 'both')),
  due_at                       TIMESTAMPTZ   NOT NULL,
  status                       VARCHAR(12)   NOT NULL DEFAULT 'pending'
                                             CHECK (status IN ('pending', 'processing', 'sent', 'failed', 'cancelled')),
  attempts                     INTEGER       NOT NULL DEFAULT 0 CHECK (attempts >= 0),
  max_attempts                 INTEGER       NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 20),
  locked_at                    TIMESTAMPTZ,
  last_error                   TEXT,
  sent_at                      TIMESTAMPTZ,
  email_log_id                 UUID          REFERENCES email_log(id) ON DELETE SET NULL,
  dedupe_key                   VARCHAR(200)  NOT NULL CHECK (btrim(dedupe_key) <> ''),
  payload                      JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
  created_at                   TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at                   TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_reminders_dedupe UNIQUE (organization_id, dedupe_key),
  CONSTRAINT chk_reminders_recipient CHECK (
       (recipient_type = 'user'           AND recipient_user_id IS NOT NULL AND recipient_vendor_contact_id IS NULL)
    OR (recipient_type = 'vendor_contact' AND recipient_vendor_contact_id IS NOT NULL AND recipient_user_id IS NULL))
);
COMMENT ON TABLE  reminders IS 'Reminder queue (ROOT). One row per recipient and occasion; dedupe_key makes enqueueing repeatable. pending -> processing (claimed by a worker) -> sent, or back to pending with a retry delay, or failed after max_attempts; cancelled when the reminder no longer applies (bid answered, invoice paid ...). Administrators can read it.';
COMMENT ON COLUMN reminders.dedupe_key IS 'Unique per organization, e.g. bid_deadline:<invitation>:<days before>.';
CREATE INDEX idx_reminders_queue ON reminders (due_at) WHERE status IN ('pending', 'processing');
CREATE INDEX idx_reminders_org   ON reminders (organization_id, created_at DESC);

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON reminders
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_recipient_contact
  BEFORE INSERT OR UPDATE OF organization_id, recipient_vendor_contact_id ON reminders
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('vendor_contacts', 'recipient_vendor_contact_id');
CREATE TRIGGER trg_01_org_same_email_log
  BEFORE INSERT OR UPDATE OF organization_id, email_log_id ON reminders
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('email_log', 'email_log_id');
CREATE TRIGGER trg_03_org_member_recipient_user
  BEFORE INSERT OR UPDATE OF recipient_user_id ON reminders
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('recipient_user_id');
CREATE TRIGGER trg_reminders_updated_at BEFORE UPDATE ON reminders
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();


-- Does the occasion still apply? Checked when a reminder is claimed.
CREATE OR REPLACE FUNCTION fn_reminder_is_relevant(r reminders)
RETURNS BOOLEAN AS $$
DECLARE
  v_ok BOOLEAN := FALSE;
BEGIN
  IF r.kind = 'bid_deadline' THEN
    SELECT (bi.status IN ('sent', 'opened') AND bp.status = 'open' AND bp.deadline > NOW()) INTO v_ok
      FROM public.bid_invitations bi JOIN public.bid_packages bp ON bp.id = bi.bid_package_id
     WHERE bi.id = r.entity_id;
  ELSIF r.kind IN ('payment_due', 'payment_overdue') THEN
    SELECT (i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL) INTO v_ok
      FROM public.invoices i WHERE i.id = r.entity_id;
  ELSIF r.kind = 'defect_liability_ending' THEN
    SELECT (k.status = 'open') INTO v_ok FROM public.contract_closeout k WHERE k.id = r.entity_id;
  ELSIF r.kind = 'trial_ending' THEN
    SELECT (s.status = 'trialing' AND s.trial_ends_at > NOW()) INTO v_ok FROM public.subscriptions s WHERE s.id = r.entity_id;
  END IF;
  RETURN COALESCE(v_ok, FALSE);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Fill the queue. Idempotent: run every 15 minutes.
--   bid_deadline     vendor contacts of open invitations, N days before the deadline for each N
--                    in reminder_days_before (a missed reminder older than a day is not sent late)
--   payment_due      finance / admin members, approved invoices due within payment_due_warning_days
--   payment_overdue  the same people, weekly while an approved invoice is overdue
--   defect_liability_ending   administrators, defect_liability_warning_days before the period ends
--   trial_ending     administrators, 3 days before a trial ends (always on, billing notice)
CREATE OR REPLACE FUNCTION fn_enqueue_reminders()
RETURNS INTEGER AS $$
DECLARE
  v_total INTEGER := 0;
  v_n     INTEGER;
BEGIN
  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_vendor_contact_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT bi.organization_id, 'bid_deadline', 'vendor_contact', bi.vendor_contact_id, 'bid_invitation', bi.id,
         bp.deadline - make_interval(days => d.n), 'bid_deadline:' || bi.id || ':' || d.n,
         jsonb_build_object('days_before', d.n, 'deadline', bp.deadline, 'bid_package_id', bp.id)
    FROM bid_invitations bi
    JOIN bid_packages bp ON bp.id = bi.bid_package_id AND bp.status = 'open'
    JOIN organization_settings s ON s.organization_id = bi.organization_id AND s.reminders_enabled
    CROSS JOIN LATERAL unnest(s.reminder_days_before) AS d(n)
   WHERE bi.status IN ('sent', 'opened') AND bi.vendor_contact_id IS NOT NULL
     AND bp.deadline > NOW()
     AND bp.deadline - make_interval(days => d.n) <= NOW()
     AND bp.deadline - make_interval(days => d.n) >  NOW() - INTERVAL '1 day'
     AND fn_org_has_feature(bi.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT i.organization_id, 'payment_due', 'user', m.user_id, 'invoice', i.id, NOW(),
         'payment_due:' || i.id || ':' || m.user_id,
         jsonb_build_object('invoice_number', i.invoice_number, 'due_date', i.due_date,
                            'amount', i.approved_payable_amount, 'currency', i.currency)
    FROM invoices i
    JOIN organization_settings s ON s.organization_id = i.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = i.organization_id AND m.is_active
                      AND (m.role = 'admin' OR 'finance' = ANY (COALESCE(m.invoice_approval_stages, ARRAY[]::text[])))
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL AND i.due_date IS NOT NULL
     AND i.due_date BETWEEN fn_org_today(i.organization_id) AND fn_org_today(i.organization_id) + s.payment_due_warning_days
     AND fn_org_has_feature(i.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT i.organization_id, 'payment_overdue', 'user', m.user_id, 'invoice', i.id, NOW(),
         'payment_overdue:' || i.id || ':' || m.user_id || ':' || to_char(fn_org_today(i.organization_id), 'IYYY-IW'),
         jsonb_build_object('invoice_number', i.invoice_number, 'due_date', i.due_date,
                            'days_overdue', fn_org_today(i.organization_id) - i.due_date,
                            'amount', i.approved_payable_amount, 'currency', i.currency)
    FROM invoices i
    JOIN organization_settings s ON s.organization_id = i.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = i.organization_id AND m.is_active
                      AND (m.role = 'admin' OR 'finance' = ANY (COALESCE(m.invoice_approval_stages, ARRAY[]::text[])))
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL AND i.due_date IS NOT NULL
     AND i.due_date < fn_org_today(i.organization_id)
     AND fn_org_has_feature(i.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT k.organization_id, 'defect_liability_ending', 'user', m.user_id, 'contract_closeout', k.id, NOW(),
         'defect_liability_ending:' || k.id || ':' || m.user_id,
         jsonb_build_object('contract_id', k.contract_id, 'ends_on', k.defect_liability_end_date)
    FROM contract_closeout k
    JOIN organization_settings s ON s.organization_id = k.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = k.organization_id AND m.is_active AND m.role = 'admin'
   WHERE k.status = 'open' AND k.defect_liability_end_date IS NOT NULL
     AND k.defect_liability_end_date BETWEEN fn_org_today(k.organization_id)
                                         AND fn_org_today(k.organization_id) + s.defect_liability_warning_days
     AND fn_org_has_feature(k.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, channel, dedupe_key, payload)
  SELECT sub.organization_id, 'trial_ending', 'user', m.user_id, 'subscription', sub.id, NOW(), 'both',
         'trial_ending:' || sub.id || ':' || m.user_id,
         jsonb_build_object('trial_ends_at', sub.trial_ends_at)
    FROM subscriptions sub
    JOIN memberships m ON m.organization_id = sub.organization_id AND m.is_active AND m.role = 'admin'
   WHERE sub.status = 'trialing' AND sub.trial_ends_at > NOW() AND sub.trial_ends_at <= NOW() + INTERVAL '3 days'
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  RETURN v_total;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Worker step 1: claim due reminders (safe with several workers at once).
-- A reminder that no longer applies is cancelled instead of returned.
CREATE OR REPLACE FUNCTION fn_claim_due_reminders(p_limit INTEGER DEFAULT 50)
RETURNS TABLE (reminder_id UUID, organization_id UUID, organization_name TEXT, organization_timezone TEXT,
               kind TEXT, channel TEXT, recipient_type TEXT, recipient_email TEXT, recipient_name TEXT,
               entity_type TEXT, entity_id UUID, payload JSONB, attempts INTEGER) AS $$
#variable_conflict use_column
DECLARE
  r       reminders;
  v_email TEXT;
  v_name  TEXT;
BEGIN
  -- a worker that died while sending: give up after max_attempts
  UPDATE reminders SET status = 'failed', last_error = COALESCE(last_error, 'worker did not report back')
   WHERE status = 'processing' AND locked_at < NOW() - INTERVAL '10 minutes' AND attempts >= max_attempts;

  FOR r IN
    WITH c AS (
      SELECT x.id FROM reminders x
       WHERE (x.status = 'pending' AND x.due_at <= NOW())
          OR (x.status = 'processing' AND x.locked_at < NOW() - INTERVAL '10 minutes')
       ORDER BY x.due_at
       LIMIT GREATEST(p_limit, 1)
       FOR UPDATE SKIP LOCKED)
    UPDATE reminders u SET status = 'processing', locked_at = NOW(), attempts = u.attempts + 1
      FROM c WHERE u.id = c.id
    RETURNING u.*
  LOOP
    IF NOT fn_reminder_is_relevant(r) THEN
      UPDATE reminders SET status = 'cancelled', last_error = 'no longer relevant', locked_at = NULL WHERE id = r.id;
      CONTINUE;
    END IF;

    IF r.recipient_type = 'user' THEN
      SELECT u.email, u.full_name INTO v_email, v_name FROM users u WHERE u.id = r.recipient_user_id AND u.is_active;
    ELSE
      SELECT vc.email, vc.full_name INTO v_email, v_name FROM vendor_contacts vc WHERE vc.id = r.recipient_vendor_contact_id;
    END IF;
    IF v_email IS NULL THEN
      UPDATE reminders SET status = 'cancelled', last_error = 'recipient has no email address', locked_at = NULL WHERE id = r.id;
      CONTINUE;
    END IF;

    RETURN QUERY
    SELECT r.id, r.organization_id, o.name::text, o.timezone::text, r.kind::text, r.channel::text,
           r.recipient_type::text, v_email, v_name, r.entity_type::text, r.entity_id, r.payload, r.attempts
      FROM organizations o WHERE o.id = r.organization_id;
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Worker step 2: report the result. Failure retries with a growing delay.
CREATE OR REPLACE FUNCTION fn_complete_reminder(
  p_reminder_id UUID, p_success BOOLEAN, p_error TEXT DEFAULT NULL, p_email_log_id UUID DEFAULT NULL
)
RETURNS SETOF reminders AS $$
DECLARE
  r reminders;
BEGIN
  SELECT * INTO r FROM reminders WHERE id = p_reminder_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Reminder not found' USING ERRCODE = 'PT404';
  END IF;
  IF r.status <> 'processing' THEN
    RAISE EXCEPTION 'The reminder is not being processed (status: %)', r.status USING ERRCODE = 'PT409';
  END IF;

  IF p_success THEN
    UPDATE reminders SET status = 'sent', sent_at = NOW(), locked_at = NULL, last_error = NULL,
           email_log_id = COALESCE(p_email_log_id, email_log_id)
     WHERE id = r.id RETURNING * INTO r;
    IF r.recipient_type = 'user' AND r.channel IN ('in_app', 'both') THEN
      INSERT INTO notifications (organization_id, user_id, title, message, notification_type, reference_type, reference_id)
      VALUES (r.organization_id, r.recipient_user_id,
              CASE r.kind WHEN 'payment_due' THEN 'Payment due soon' WHEN 'payment_overdue' THEN 'Payment overdue'
                          WHEN 'defect_liability_ending' THEN 'Defect liability period ending'
                          WHEN 'trial_ending' THEN 'Your trial is ending' ELSE 'Reminder' END,
              CASE r.kind
                WHEN 'payment_due'     THEN 'Invoice ' || COALESCE(r.payload ->> 'invoice_number', '') || ' is due on ' || COALESCE(r.payload ->> 'due_date', '')
                WHEN 'payment_overdue' THEN 'Invoice ' || COALESCE(r.payload ->> 'invoice_number', '') || ' is ' || COALESCE(r.payload ->> 'days_overdue', '') || ' day(s) overdue'
                WHEN 'defect_liability_ending' THEN 'A defect liability period ends on ' || COALESCE(r.payload ->> 'ends_on', '')
                WHEN 'trial_ending'    THEN 'Your trial ends on ' || COALESCE(left(r.payload ->> 'trial_ends_at', 10), '')
                ELSE r.kind END,
              'reminder', r.entity_type, r.entity_id);
    END IF;
  ELSIF r.attempts >= r.max_attempts THEN
    UPDATE reminders SET status = 'failed', locked_at = NULL, last_error = left(COALESCE(p_error, 'send failed'), 1000)
     WHERE id = r.id RETURNING * INTO r;
  ELSE
    UPDATE reminders SET status = 'pending', locked_at = NULL, last_error = left(COALESCE(p_error, 'send failed'), 1000),
           due_at = NOW() + make_interval(mins => r.attempts * r.attempts)
     WHERE id = r.id RETURNING * INTO r;
  END IF;
  RETURN NEXT r;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_purge_reminders(p_older_than_days INTEGER DEFAULT 90)
RETURNS INTEGER AS $$
DECLARE
  v_n INTEGER;
BEGIN
  DELETE FROM reminders WHERE status IN ('sent', 'failed', 'cancelled')
     AND updated_at < NOW() - make_interval(days => p_older_than_days);
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_reminder_is_relevant(reminders) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_enqueue_reminders() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_claim_due_reminders(INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_complete_reminder(UUID, BOOLEAN, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_purge_reminders(INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_reminder_is_relevant(reminders), fn_enqueue_reminders(), fn_claim_due_reminders(INTEGER),
      fn_complete_reminder(UUID, BOOLEAN, TEXT, UUID), fn_purge_reminders(INTEGER) TO service_role;


-- Background jobs. With pg_cron installed (Supabase: Database > Extensions) this
-- registers the schedules; without it nothing happens and the backend can call
-- the same functions from its own scheduler.
--   enqueue-reminders   every 15 minutes      expire-trials        hourly
--   expire-invitations  hourly                purge-idempotency    daily 03:00 UTC
--   purge-reminders     weekly                purge-billing-payloads  daily 03:30 UTC
CREATE OR REPLACE FUNCTION fn_schedule_background_jobs()
RETURNS INTEGER AS $$
DECLARE
  v_n INTEGER := 0;
  j   RECORD;
BEGIN
  IF to_regnamespace('cron') IS NULL THEN
    RAISE NOTICE 'pg_cron is not installed: schedule these functions from the backend instead';
    RETURN 0;
  END IF;
  FOR j IN SELECT * FROM (VALUES
      ('enqueue-reminders',      '*/15 * * * *', 'SELECT public.fn_enqueue_reminders()'),
      ('expire-trials',          '5 * * * *',    'SELECT public.fn_expire_trials()'),
      ('expire-invitations',     '10 * * * *',   'SELECT public.fn_expire_invitations()'),
      ('purge-idempotency',      '0 3 * * *',    'SELECT public.fn_purge_idempotency_keys()'),
      ('purge-billing-payloads', '30 3 * * *',   'SELECT public.fn_purge_billing_payloads(90)'),
      ('purge-reminders',        '0 4 * * 0',    'SELECT public.fn_purge_reminders(90)')
    ) AS t(name, schedule, command) LOOP
    EXECUTE format('SELECT cron.schedule(%L, %L, %L)', j.name, j.schedule, j.command);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql;
REVOKE ALL ON FUNCTION fn_schedule_background_jobs() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_schedule_background_jobs() TO service_role;


-- ----------------------------------------------------------------------------
-- 14.5  BILLING PROVIDER (Stripe / Paddle)
-- ----------------------------------------------------------------------------
-- Already in the schema: plans, subscriptions, billing_events, billing_webhook_inbox.
-- Added: the provider's invoices, and the functions the webhook handler calls so
-- that subscription state changes in one place and a replayed event changes nothing.
--   1. fn_record_billing_webhook   store the event (first time only)
--   2. fn_sync_subscription        apply the subscription it describes
--      fn_record_billing_invoice   store the provider invoice it describes
--   3. fn_complete_billing_webhook mark the event processed / ignored / failed

CREATE TABLE billing_invoices (
  id                        UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id           UUID           NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  subscription_id           UUID           REFERENCES subscriptions(id) ON DELETE SET NULL,
  billing_provider          VARCHAR(10)    NOT NULL CHECK (billing_provider IN ('stripe', 'paddle')),
  provider_invoice_id       VARCHAR(255)   NOT NULL CHECK (btrim(provider_invoice_id) <> ''),
  status                    VARCHAR(15)    NOT NULL CHECK (status IN ('draft', 'open', 'paid', 'void', 'uncollectible')),
  currency                  CHAR(3)        NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  amount_due                DECIMAL(15,2)  NOT NULL CHECK (amount_due >= 0),
  amount_paid               DECIMAL(15,2)  NOT NULL DEFAULT 0 CHECK (amount_paid >= 0),
  tax_amount                DECIMAL(15,2)  NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  period_start              TIMESTAMPTZ,
  period_end                TIMESTAMPTZ,
  hosted_invoice_url        TEXT,
  invoice_pdf_url           TEXT,
  issued_at                 TIMESTAMPTZ,
  due_at                    TIMESTAMPTZ,
  paid_at                   TIMESTAMPTZ,
  created_at                TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
  updated_at                TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_billing_invoices_provider UNIQUE (billing_provider, provider_invoice_id),
  CONSTRAINT chk_billing_invoices_paid CHECK (status <> 'paid' OR paid_at IS NOT NULL)
);
COMMENT ON TABLE billing_invoices IS 'The subscription invoices the billing provider issues to an organization (ROOT, a copy of the provider record). Written only by the webhook handler through fn_record_billing_invoice; organization administrators can read them.';
CREATE INDEX idx_billing_invoices_org ON billing_invoices (organization_id, issued_at DESC);

CREATE OR REPLACE FUNCTION fn_billing_invoice_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.status = 'paid' AND NEW.status NOT IN ('paid', 'void') THEN
    RAISE EXCEPTION 'A paid billing invoice can only stay paid or be voided' USING ERRCODE = 'PT409';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.status = 'void' AND NEW.status <> 'void' THEN
    RAISE EXCEPTION 'A void billing invoice is final' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON billing_invoices
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_subscription_id
  BEFORE INSERT OR UPDATE OF organization_id, subscription_id ON billing_invoices
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_same_org('subscriptions', 'subscription_id');
CREATE TRIGGER trg_02_billing_invoice_rules BEFORE INSERT OR UPDATE ON billing_invoices
  FOR EACH ROW EXECUTE FUNCTION fn_billing_invoice_rules();
CREATE TRIGGER trg_billing_invoices_updated_at BEFORE UPDATE ON billing_invoices
  FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at();
CREATE TRIGGER trg_block_delete BEFORE DELETE ON billing_invoices
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


CREATE OR REPLACE FUNCTION fn_record_billing_webhook(p_provider TEXT, p_event_id TEXT, p_event_type TEXT, p_payload JSONB)
RETURNS TABLE (is_new BOOLEAN, inbox_id UUID, inbox_status TEXT) AS $$
DECLARE
  v_id UUID;
BEGIN
  INSERT INTO billing_webhook_inbox (billing_provider, provider_event_id, event_type, payload)
  VALUES (p_provider, p_event_id, p_event_type, p_payload)
  ON CONFLICT (billing_provider, provider_event_id) DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NOT NULL THEN
    RETURN QUERY SELECT TRUE, v_id, 'received'::text;
  ELSE
    RETURN QUERY SELECT FALSE, w.id, w.status::text FROM billing_webhook_inbox w
                  WHERE w.billing_provider = p_provider AND w.provider_event_id = p_event_id;
  END IF;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_complete_billing_webhook(
  p_provider TEXT, p_event_id TEXT, p_status TEXT, p_organization_id UUID DEFAULT NULL, p_error TEXT DEFAULT NULL
)
RETURNS VOID AS $$
BEGIN
  IF p_status NOT IN ('processed', 'ignored', 'failed') THEN
    RAISE EXCEPTION 'Status must be processed, ignored or failed' USING ERRCODE = 'PT422';
  END IF;
  UPDATE billing_webhook_inbox
     SET status = p_status, matched_organization_id = COALESCE(p_organization_id, matched_organization_id),
         error = left(p_error, 2000), processed_at = NOW()
   WHERE billing_provider = p_provider AND provider_event_id = p_event_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Webhook event not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql;

-- Apply a provider subscription. The first sync of an organization links the
-- provider subscription to its existing trial row; later syncs find it by the
-- provider subscription id (the organization is then optional).
CREATE OR REPLACE FUNCTION fn_sync_subscription(
  p_provider TEXT, p_provider_subscription_id TEXT, p_provider_customer_id TEXT, p_organization_id UUID,
  p_plan_code TEXT, p_status TEXT, p_interval TEXT,
  p_period_start TIMESTAMPTZ, p_period_end TIMESTAMPTZ,
  p_cancel_at_period_end BOOLEAN DEFAULT FALSE, p_trial_ends_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS SETOF subscriptions AS $$
DECLARE
  v_plan UUID;
  v_sub  subscriptions;
BEGIN
  IF p_provider NOT IN ('stripe', 'paddle') THEN
    RAISE EXCEPTION 'Unsupported billing provider %', p_provider USING ERRCODE = 'PT422';
  END IF;
  IF p_provider_subscription_id IS NULL OR btrim(p_provider_subscription_id) = '' THEN
    RAISE EXCEPTION 'A provider subscription id is required' USING ERRCODE = 'PT422';
  END IF;
  SELECT id INTO v_plan FROM plans WHERE code = p_plan_code;
  IF v_plan IS NULL THEN
    RAISE EXCEPTION 'Unknown plan %', p_plan_code USING ERRCODE = 'PT422';
  END IF;

  SELECT * INTO v_sub FROM subscriptions
   WHERE billing_provider = p_provider AND provider_subscription_id = p_provider_subscription_id FOR UPDATE;
  IF v_sub.id IS NOT NULL THEN
    IF p_organization_id IS NOT NULL AND v_sub.organization_id <> p_organization_id THEN
      RAISE EXCEPTION 'The provider subscription belongs to a different organization' USING ERRCODE = 'PT409';
    END IF;
  ELSE
    IF p_organization_id IS NULL THEN
      RAISE EXCEPTION 'Unknown provider subscription: the organization is needed for the first sync' USING ERRCODE = 'PT404';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM organizations WHERE id = p_organization_id AND deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Organization not found' USING ERRCODE = 'PT404';
    END IF;
    SELECT * INTO v_sub FROM subscriptions
     WHERE organization_id = p_organization_id AND status IN ('trialing', 'active', 'past_due', 'paused') FOR UPDATE;
    IF v_sub.id IS NOT NULL AND v_sub.provider_subscription_id IS NOT NULL THEN
      RAISE EXCEPTION 'The organization already has a different provider subscription' USING ERRCODE = 'PT409';
    END IF;
  END IF;

  IF v_sub.id IS NOT NULL THEN
    UPDATE subscriptions
       SET plan_id = v_plan, status = p_status, billing_interval = p_interval, billing_provider = p_provider,
           provider_customer_id = COALESCE(p_provider_customer_id, provider_customer_id),
           provider_subscription_id = p_provider_subscription_id,
           trial_ends_at = p_trial_ends_at, current_period_start = p_period_start, current_period_end = p_period_end,
           cancel_at_period_end = COALESCE(p_cancel_at_period_end, FALSE),
           canceled_at = CASE WHEN p_status = 'canceled' THEN COALESCE(canceled_at, NOW()) ELSE NULL END
     WHERE id = v_sub.id RETURNING * INTO v_sub;
  ELSE
    INSERT INTO subscriptions (organization_id, plan_id, status, billing_interval, billing_provider,
                               provider_customer_id, provider_subscription_id, trial_ends_at,
                               current_period_start, current_period_end, cancel_at_period_end, canceled_at)
    VALUES (p_organization_id, v_plan, p_status, p_interval, p_provider, p_provider_customer_id,
            p_provider_subscription_id, p_trial_ends_at, p_period_start, p_period_end,
            COALESCE(p_cancel_at_period_end, FALSE), CASE WHEN p_status = 'canceled' THEN NOW() END)
    RETURNING * INTO v_sub;
  END IF;
  RETURN NEXT v_sub;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_record_billing_invoice(
  p_provider TEXT, p_provider_invoice_id TEXT, p_organization_id UUID, p_provider_subscription_id TEXT,
  p_status TEXT, p_currency TEXT, p_amount_due NUMERIC, p_amount_paid NUMERIC, p_tax_amount NUMERIC,
  p_period_start TIMESTAMPTZ DEFAULT NULL, p_period_end TIMESTAMPTZ DEFAULT NULL,
  p_hosted_invoice_url TEXT DEFAULT NULL, p_invoice_pdf_url TEXT DEFAULT NULL,
  p_issued_at TIMESTAMPTZ DEFAULT NULL, p_due_at TIMESTAMPTZ DEFAULT NULL, p_paid_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS SETOF billing_invoices AS $$
DECLARE
  v_sub UUID;
  v_row billing_invoices;
BEGIN
  IF p_organization_id IS NULL THEN
    RAISE EXCEPTION 'An organization is required' USING ERRCODE = 'PT422';
  END IF;
  IF p_provider_subscription_id IS NOT NULL THEN
    SELECT id INTO v_sub FROM subscriptions
     WHERE organization_id = p_organization_id AND billing_provider = p_provider
       AND provider_subscription_id = p_provider_subscription_id;
  END IF;

  SELECT * INTO v_row FROM billing_invoices WHERE billing_provider = p_provider AND provider_invoice_id = p_provider_invoice_id FOR UPDATE;
  IF v_row.id IS NOT NULL THEN
    IF v_row.organization_id <> p_organization_id THEN
      RAISE EXCEPTION 'The billing invoice belongs to a different organization' USING ERRCODE = 'PT409';
    END IF;
    UPDATE billing_invoices
       SET subscription_id = COALESCE(v_sub, subscription_id), status = p_status, currency = p_currency,
           amount_due = p_amount_due, amount_paid = COALESCE(p_amount_paid, 0), tax_amount = COALESCE(p_tax_amount, 0),
           period_start = COALESCE(p_period_start, period_start), period_end = COALESCE(p_period_end, period_end),
           hosted_invoice_url = COALESCE(p_hosted_invoice_url, hosted_invoice_url),
           invoice_pdf_url = COALESCE(p_invoice_pdf_url, invoice_pdf_url),
           issued_at = COALESCE(p_issued_at, issued_at), due_at = COALESCE(p_due_at, due_at),
           paid_at = COALESCE(p_paid_at, paid_at)
     WHERE id = v_row.id RETURNING * INTO v_row;
  ELSE
    INSERT INTO billing_invoices (organization_id, subscription_id, billing_provider, provider_invoice_id, status,
                                  currency, amount_due, amount_paid, tax_amount, period_start, period_end,
                                  hosted_invoice_url, invoice_pdf_url, issued_at, due_at, paid_at)
    VALUES (p_organization_id, v_sub, p_provider, p_provider_invoice_id, p_status, p_currency, p_amount_due,
            COALESCE(p_amount_paid, 0), COALESCE(p_tax_amount, 0), p_period_start, p_period_end,
            p_hosted_invoice_url, p_invoice_pdf_url, p_issued_at, p_due_at, p_paid_at)
    RETURNING * INTO v_row;
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

-- Trials that ended without a provider subscription pause the organization
-- (data kept, not entitled). Run hourly.
CREATE OR REPLACE FUNCTION fn_expire_trials()
RETURNS INTEGER AS $$
DECLARE
  v_n INTEGER;
BEGIN
  UPDATE subscriptions SET status = 'paused'
   WHERE status = 'trialing' AND trial_ends_at IS NOT NULL AND trial_ends_at <= NOW()
     AND provider_subscription_id IS NULL;
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_record_billing_webhook(TEXT, TEXT, TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_complete_billing_webhook(TEXT, TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_sync_subscription(TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_record_billing_invoice(TEXT, TEXT, UUID, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, NUMERIC, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_expire_trials() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_record_billing_webhook(TEXT, TEXT, TEXT, JSONB),
      fn_complete_billing_webhook(TEXT, TEXT, TEXT, UUID, TEXT),
      fn_sync_subscription(TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, BOOLEAN, TIMESTAMPTZ),
      fn_record_billing_invoice(TEXT, TEXT, UUID, TEXT, TEXT, TEXT, NUMERIC, NUMERIC, NUMERIC, TIMESTAMPTZ, TIMESTAMPTZ, TEXT, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ),
      fn_expire_trials() TO service_role;


-- ----------------------------------------------------------------------------
-- 14.6  AI REVIEW
-- ----------------------------------------------------------------------------
-- The database stores what the AI said and what a person decided. The AI only
-- advises: nothing in this section writes to an approval, invoice, award or
-- contract. A review is requested (queued) by a user, run by the backend, and
-- completed with a summary, a risk level, a recommendation and findings. A
-- person then accepts, overrides or dismisses it. Needs the ai_review plan
-- feature, the organization switch, and stays within max_ai_reviews_per_month.

CREATE TABLE ai_reviews (
  id                UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID           NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  review_type       VARCHAR(20)    NOT NULL
                                   CHECK (review_type IN ('feasibility', 'bid_comparison', 'invoice', 'change_order',
                                                          'cash_flow', 'execution_risk')),
  entity_type       VARCHAR(25)    NOT NULL
                                   CHECK (entity_type IN ('feasibility_scenario', 'bid_package', 'invoice', 'change_order', 'project')),
  entity_id         UUID           NOT NULL,
  status            VARCHAR(10)    NOT NULL DEFAULT 'queued'
                                   CHECK (status IN ('queued', 'running', 'completed', 'failed', 'cancelled')),
  requested_by      UUID           NOT NULL REFERENCES users(id) ON DELETE RESTRICT,
  model             VARCHAR(100),
  prompt_version    VARCHAR(50),
  input_hash        CHAR(64)       CHECK (input_hash ~ '^[0-9a-f]{64}$'),
  summary           TEXT,
  risk_level        VARCHAR(10)    CHECK (risk_level IN ('low', 'medium', 'high', 'critical')),
  recommendation    TEXT,
  tokens_input      INTEGER        CHECK (tokens_input >= 0),
  tokens_output     INTEGER        CHECK (tokens_output >= 0),
  cost_usd          NUMERIC(10,4)  CHECK (cost_usd >= 0),
  started_at        TIMESTAMPTZ,
  completed_at      TIMESTAMPTZ,
  error             TEXT,
  decision          VARCHAR(10)    NOT NULL DEFAULT 'pending' CHECK (decision IN ('pending', 'accepted', 'overridden', 'dismissed')),
  decided_by        UUID           REFERENCES users(id) ON DELETE RESTRICT,
  decided_at        TIMESTAMPTZ,
  decision_notes    TEXT,
  created_at        TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
  updated_at        TIMESTAMPTZ    NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_ai_reviews_pair CHECK (
       (review_type = 'feasibility'    AND entity_type = 'feasibility_scenario')
    OR (review_type = 'bid_comparison' AND entity_type = 'bid_package')
    OR (review_type = 'invoice'        AND entity_type = 'invoice')
    OR (review_type = 'change_order'   AND entity_type = 'change_order')
    OR (review_type IN ('cash_flow', 'execution_risk') AND entity_type = 'project')),
  CONSTRAINT chk_ai_reviews_completed CHECK (status <> 'completed' OR (summary IS NOT NULL AND risk_level IS NOT NULL AND completed_at IS NOT NULL)),
  CONSTRAINT chk_ai_reviews_decision  CHECK (decision = 'pending' OR (status = 'completed' AND decided_by IS NOT NULL AND decided_at IS NOT NULL)),
  CONSTRAINT chk_ai_reviews_override  CHECK (decision NOT IN ('overridden', 'dismissed') OR btrim(COALESCE(decision_notes, '')) <> '')
);
COMMENT ON TABLE ai_reviews IS 'An AI review of a feasibility scenario, bid package, invoice, change order or project (ROOT). The AI recommends, a person decides: decision starts pending and is set once, by a member, to accepted, overridden or dismissed (the last two need a reason). Results are frozen once completed; only the decision can still be recorded. Nothing here changes approvals or business records.';
COMMENT ON COLUMN ai_reviews.input_hash IS 'SHA-256 of the data the model saw, so a later change to the record shows the review is stale.';
CREATE INDEX idx_ai_reviews_org     ON ai_reviews (organization_id, created_at DESC);
CREATE INDEX idx_ai_reviews_entity  ON ai_reviews (organization_id, entity_type, entity_id, created_at DESC);
CREATE UNIQUE INDEX uq_ai_reviews_in_flight ON ai_reviews (organization_id, review_type, entity_id) WHERE status IN ('queued', 'running');

CREATE OR REPLACE FUNCTION fn_ai_review_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_ok    BOOLEAN;
  v_table TEXT;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'queued' OR NEW.decision <> 'pending' THEN
      RAISE EXCEPTION 'A new AI review starts queued with no decision' USING ERRCODE = 'PT422';
    END IF;
    v_table := CASE NEW.entity_type WHEN 'feasibility_scenario' THEN 'feasibility_scenarios' WHEN 'bid_package' THEN 'bid_packages'
                 WHEN 'invoice' THEN 'invoices' WHEN 'change_order' THEN 'change_orders' ELSE 'projects' END;
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM public.%I WHERE id = $1 AND organization_id = $2)', v_table)
      INTO v_ok USING NEW.entity_id, NEW.organization_id;
    IF NOT v_ok THEN
      RAISE EXCEPTION 'The % does not exist in this organization', NEW.entity_type USING ERRCODE = 'PT422';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.review_type <> OLD.review_type OR NEW.entity_type <> OLD.entity_type OR NEW.entity_id <> OLD.entity_id
     OR NEW.requested_by <> OLD.requested_by THEN
    RAISE EXCEPTION 'What was reviewed and who asked cannot change' USING ERRCODE = 'PT409';
  END IF;

  IF NEW.status <> OLD.status AND NOT (
       (OLD.status = 'queued'  AND NEW.status IN ('running', 'cancelled', 'failed'))
    OR (OLD.status = 'running' AND NEW.status IN ('completed', 'failed'))) THEN
    RAISE EXCEPTION 'An AI review cannot go from % to %', OLD.status, NEW.status USING ERRCODE = 'PT409';
  END IF;

  IF OLD.status IN ('completed', 'failed', 'cancelled') AND (
        NEW.model IS DISTINCT FROM OLD.model OR NEW.prompt_version IS DISTINCT FROM OLD.prompt_version
     OR NEW.input_hash IS DISTINCT FROM OLD.input_hash OR NEW.summary IS DISTINCT FROM OLD.summary
     OR NEW.risk_level IS DISTINCT FROM OLD.risk_level OR NEW.recommendation IS DISTINCT FROM OLD.recommendation
     OR NEW.tokens_input IS DISTINCT FROM OLD.tokens_input OR NEW.tokens_output IS DISTINCT FROM OLD.tokens_output
     OR NEW.cost_usd IS DISTINCT FROM OLD.cost_usd OR NEW.error IS DISTINCT FROM OLD.error) THEN
    RAISE EXCEPTION 'A finished AI review cannot be edited' USING ERRCODE = 'PT409';
  END IF;

  IF NEW.decision IS DISTINCT FROM OLD.decision OR NEW.decided_by IS DISTINCT FROM OLD.decided_by THEN
    IF OLD.decision <> 'pending' THEN
      RAISE EXCEPTION 'The decision has already been recorded' USING ERRCODE = 'PT409';
    END IF;
    IF OLD.status <> 'completed' OR NEW.status <> 'completed' THEN
      RAISE EXCEPTION 'Only a completed AI review can be decided' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON ai_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_ai_review_rules BEFORE INSERT OR UPDATE ON ai_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_ai_review_rules();
CREATE TRIGGER trg_03_org_member_requested_by
  BEFORE INSERT OR UPDATE OF requested_by ON ai_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('requested_by');
CREATE TRIGGER trg_03_org_member_decided_by
  BEFORE INSERT OR UPDATE OF decided_by ON ai_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('decided_by');
CREATE TRIGGER trg_block_delete BEFORE DELETE ON ai_reviews
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


CREATE TABLE ai_review_findings (
  id                UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id   UUID          NOT NULL REFERENCES organizations(id) ON DELETE RESTRICT,
  review_id         UUID          NOT NULL REFERENCES ai_reviews(id)    ON DELETE RESTRICT,
  category          VARCHAR(60)   NOT NULL CHECK (category ~ '^[a-z0-9_]+$'),
  severity          VARCHAR(10)   NOT NULL CHECK (severity IN ('info', 'low', 'medium', 'high', 'critical')),
  message           TEXT          NOT NULL CHECK (btrim(message) <> ''),
  evidence          JSONB         NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(evidence) = 'object'),
  suggested_action  TEXT,
  status            VARCHAR(12)   NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'acknowledged', 'dismissed', 'resolved')),
  handled_by        UUID          REFERENCES users(id) ON DELETE RESTRICT,
  handled_at        TIMESTAMPTZ,
  handling_notes    TEXT,
  created_at        TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at        TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_ai_findings_handled   CHECK (status = 'open' OR (handled_by IS NOT NULL AND handled_at IS NOT NULL)),
  CONSTRAINT chk_ai_findings_dismissed CHECK (status <> 'dismissed' OR btrim(COALESCE(handling_notes, '')) <> '')
);
COMMENT ON TABLE ai_review_findings IS 'The individual issues an AI review raised (missing scope, unusually low price, duplicate invoice, low contingency ...). CHILD of ai_reviews. The finding text is fixed; a person works through its status: open -> acknowledged / resolved / dismissed (dismissing needs a reason).';
CREATE INDEX idx_ai_findings_review ON ai_review_findings (review_id);
CREATE INDEX idx_ai_findings_open   ON ai_review_findings (organization_id, severity) WHERE status = 'open';

CREATE OR REPLACE FUNCTION fn_ai_finding_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'open' THEN
      RAISE EXCEPTION 'A new finding starts open' USING ERRCODE = 'PT422';
    END IF;
    RETURN NEW;
  END IF;
  IF NEW.review_id <> OLD.review_id OR NEW.category <> OLD.category OR NEW.severity <> OLD.severity
     OR NEW.message <> OLD.message OR NEW.evidence <> OLD.evidence
     OR NEW.suggested_action IS DISTINCT FROM OLD.suggested_action THEN
    RAISE EXCEPTION 'A finding cannot be edited, only handled' USING ERRCODE = 'PT409';
  END IF;
  IF NEW.status <> OLD.status AND NOT (
       (OLD.status = 'open'         AND NEW.status IN ('acknowledged', 'dismissed', 'resolved'))
    OR (OLD.status = 'acknowledged' AND NEW.status IN ('dismissed', 'resolved'))) THEN
    RAISE EXCEPTION 'A finding cannot go from % to %', OLD.status, NEW.status USING ERRCODE = 'PT409';
  END IF;
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;
CREATE TRIGGER trg_00_org_inherit
  BEFORE INSERT OR UPDATE OF organization_id, review_id ON ai_review_findings
  FOR EACH ROW EXECUTE FUNCTION fn_inherit_organization('ai_reviews', 'review_id');
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON ai_review_findings
  FOR EACH ROW EXECUTE FUNCTION fn_freeze_organization_id();
CREATE TRIGGER trg_02_ai_finding_rules BEFORE INSERT OR UPDATE ON ai_review_findings
  FOR EACH ROW EXECUTE FUNCTION fn_ai_finding_rules();
CREATE TRIGGER trg_03_org_member_handled_by
  BEFORE INSERT OR UPDATE OF handled_by ON ai_review_findings
  FOR EACH ROW EXECUTE FUNCTION fn_enforce_member('handled_by');
CREATE TRIGGER trg_block_delete BEFORE DELETE ON ai_review_findings
  FOR EACH ROW EXECUTE FUNCTION fn_block_hard_delete();


-- 1. A user asks for a review (queued). Refused when the plan does not include AI
--    review, the organization has switched it off, the monthly quota is used up,
--    or the same review is already queued or running.
CREATE OR REPLACE FUNCTION fn_request_ai_review(
  p_organization_id UUID, p_review_type TEXT, p_entity_type TEXT, p_entity_id UUID, p_requested_by UUID
)
RETURNS SETOF ai_reviews AS $$
DECLARE
  v_limit NUMERIC;
  v_used  BIGINT;
  v_row   ai_reviews;
BEGIN
  IF p_entity_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM fn_assert_in_org(
    CASE p_entity_type WHEN 'feasibility_scenario' THEN 'feasibility_scenarios' WHEN 'bid_package' THEN 'bid_packages'
                       WHEN 'invoice' THEN 'invoices' WHEN 'change_order' THEN 'change_orders'
                       WHEN 'project' THEN 'projects' ELSE 'unsupported' END,
    p_entity_id, p_organization_id);

  IF NOT COALESCE((SELECT ai_review_enabled FROM organization_settings WHERE organization_id = p_organization_id), FALSE) THEN
    RAISE EXCEPTION 'AI review is switched off for this organization' USING ERRCODE = 'PT403';
  END IF;
  IF NOT fn_org_has_feature(p_organization_id, 'ai_review') THEN
    RAISE EXCEPTION 'AI review is not included in the current plan' USING ERRCODE = 'PT402';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(p_organization_id::text || ':ai_review', 0));
  v_limit := fn_plan_limit(p_organization_id, 'max_ai_reviews_per_month');
  IF v_limit IS NOT NULL THEN
    SELECT COUNT(*) INTO v_used FROM ai_reviews
     WHERE organization_id = p_organization_id AND status NOT IN ('failed', 'cancelled')
       AND created_at >= (date_trunc('month', NOW() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC');
    IF v_used >= v_limit THEN
      RAISE EXCEPTION 'Plan limit reached: the current plan allows % AI reviews a month', v_limit::bigint USING ERRCODE = 'PT402';
    END IF;
  END IF;

  IF EXISTS (SELECT 1 FROM ai_reviews WHERE organization_id = p_organization_id AND review_type = p_review_type
                AND entity_id = p_entity_id AND status IN ('queued', 'running')) THEN
    RAISE EXCEPTION 'This review is already queued or running' USING ERRCODE = 'PT409';
  END IF;

  INSERT INTO ai_reviews (organization_id, review_type, entity_type, entity_id, requested_by)
  VALUES (p_organization_id, p_review_type, p_entity_type, p_entity_id, p_requested_by)
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_start_ai_review(p_organization_id UUID, p_review_id UUID)
RETURNS SETOF ai_reviews AS $$
DECLARE
  v_row ai_reviews;
BEGIN
  PERFORM fn_assert_in_org('ai_reviews', p_review_id, p_organization_id);
  UPDATE ai_reviews SET status = 'running', started_at = NOW() WHERE id = p_review_id AND status = 'queued' RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Only a queued review can be started' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

-- 2. The backend stores the result. p_findings = JSON array of
--    {category, severity, message, evidence?, suggested_action?}
CREATE OR REPLACE FUNCTION fn_complete_ai_review(
  p_organization_id UUID, p_review_id UUID, p_summary TEXT, p_risk_level TEXT, p_recommendation TEXT,
  p_findings JSONB, p_model TEXT, p_prompt_version TEXT, p_input_hash TEXT,
  p_tokens_input INTEGER DEFAULT NULL, p_tokens_output INTEGER DEFAULT NULL, p_cost_usd NUMERIC DEFAULT NULL
)
RETURNS SETOF ai_reviews AS $$
DECLARE
  v_row ai_reviews;
  f     JSONB;
BEGIN
  PERFORM fn_assert_in_org('ai_reviews', p_review_id, p_organization_id);
  IF p_findings IS NULL OR jsonb_typeof(p_findings) <> 'array' THEN
    RAISE EXCEPTION 'Findings must be a JSON array' USING ERRCODE = 'PT422';
  END IF;
  PERFORM 1 FROM ai_reviews WHERE id = p_review_id AND status = 'running' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Only a running review can be completed' USING ERRCODE = 'PT409';
  END IF;

  FOR f IN SELECT * FROM jsonb_array_elements(p_findings) LOOP
    INSERT INTO ai_review_findings (organization_id, review_id, category, severity, message, evidence, suggested_action)
    VALUES (p_organization_id, p_review_id, f ->> 'category', f ->> 'severity', f ->> 'message',
            COALESCE(f -> 'evidence', '{}'::jsonb), f ->> 'suggested_action');
  END LOOP;

  UPDATE ai_reviews
     SET status = 'completed', summary = p_summary, risk_level = p_risk_level, recommendation = p_recommendation,
         model = p_model, prompt_version = p_prompt_version, input_hash = lower(p_input_hash),
         tokens_input = p_tokens_input, tokens_output = p_tokens_output, cost_usd = p_cost_usd,
         completed_at = NOW()
   WHERE id = p_review_id RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_fail_ai_review(p_organization_id UUID, p_review_id UUID, p_error TEXT)
RETURNS SETOF ai_reviews AS $$
DECLARE
  v_row ai_reviews;
BEGIN
  PERFORM fn_assert_in_org('ai_reviews', p_review_id, p_organization_id);
  UPDATE ai_reviews SET status = 'failed', error = left(COALESCE(p_error, 'unknown error'), 2000), completed_at = NOW()
   WHERE id = p_review_id AND status IN ('queued', 'running') RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Only a queued or running review can fail' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

-- 3. A person decides. The AI never does.
CREATE OR REPLACE FUNCTION fn_decide_ai_review(
  p_organization_id UUID, p_review_id UUID, p_decision TEXT, p_notes TEXT, p_decided_by UUID
)
RETURNS SETOF ai_reviews AS $$
DECLARE
  v_row ai_reviews;
BEGIN
  PERFORM fn_assert_in_org('ai_reviews', p_review_id, p_organization_id);
  IF p_decision NOT IN ('accepted', 'overridden', 'dismissed') THEN
    RAISE EXCEPTION 'Decision must be accepted, overridden or dismissed' USING ERRCODE = 'PT422';
  END IF;
  UPDATE ai_reviews SET decision = p_decision, decision_notes = p_notes, decided_by = p_decided_by, decided_at = NOW()
   WHERE id = p_review_id RETURNING * INTO v_row;
  PERFORM fn_write_audit(p_organization_id, 'ai_review.decided', 'ai_review', p_review_id,
          jsonb_build_object('decision', p_decision, 'review_type', v_row.review_type, 'decided_by', p_decided_by));
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_handle_ai_finding(
  p_organization_id UUID, p_finding_id UUID, p_status TEXT, p_notes TEXT, p_handled_by UUID
)
RETURNS SETOF ai_review_findings AS $$
DECLARE
  v_row ai_review_findings;
BEGIN
  PERFORM fn_assert_in_org('ai_review_findings', p_finding_id, p_organization_id);
  IF p_status NOT IN ('acknowledged', 'dismissed', 'resolved') THEN
    RAISE EXCEPTION 'Status must be acknowledged, dismissed or resolved' USING ERRCODE = 'PT422';
  END IF;
  UPDATE ai_review_findings SET status = p_status, handling_notes = p_notes, handled_by = p_handled_by, handled_at = NOW()
   WHERE id = p_finding_id RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql;

COMMENT ON FUNCTION fn_request_ai_review(UUID, TEXT, TEXT, UUID, UUID) IS 'Queues an AI review. Refused when the plan lacks ai_review, the organization switched it off, the monthly quota is used, or the same review is already in flight.';
COMMENT ON FUNCTION fn_decide_ai_review(UUID, UUID, TEXT, TEXT, UUID) IS 'Records the human decision on a completed AI review (accepted, overridden or dismissed; the last two need a reason). The AI never decides.';

CREATE OR REPLACE VIEW v_ai_review_overview
WITH (security_invoker = true) AS
SELECT r.organization_id, r.id AS review_id, r.review_type, r.entity_type, r.entity_id, r.status, r.risk_level,
       r.decision, r.requested_by, r.created_at, r.completed_at, r.model, r.cost_usd,
       COUNT(f.id)                                                   AS findings,
       COUNT(f.id) FILTER (WHERE f.status = 'open')                  AS open_findings,
       COUNT(f.id) FILTER (WHERE f.status = 'open' AND f.severity IN ('high', 'critical')) AS open_high_findings
  FROM ai_reviews r
  LEFT JOIN ai_review_findings f ON f.review_id = r.id
 GROUP BY r.id;
COMMENT ON VIEW v_ai_review_overview IS 'One row per AI review with finding counts (all, open, open high / critical) and the human decision. Filter by organization_id.';

REVOKE ALL ON FUNCTION fn_request_ai_review(UUID, TEXT, TEXT, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_start_ai_review(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_complete_ai_review(UUID, UUID, TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, INTEGER, INTEGER, NUMERIC) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_fail_ai_review(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_decide_ai_review(UUID, UUID, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION fn_handle_ai_finding(UUID, UUID, TEXT, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION fn_request_ai_review(UUID, TEXT, TEXT, UUID, UUID), fn_start_ai_review(UUID, UUID),
      fn_complete_ai_review(UUID, UUID, TEXT, TEXT, TEXT, JSONB, TEXT, TEXT, TEXT, INTEGER, INTEGER, NUMERIC),
      fn_fail_ai_review(UUID, UUID, TEXT), fn_decide_ai_review(UUID, UUID, TEXT, TEXT, UUID),
      fn_handle_ai_finding(UUID, UUID, TEXT, TEXT, UUID) TO service_role;


-- ----------------------------------------------------------------------------
-- 14.7  USAGE VIEW, ROW-LEVEL SECURITY AND PRIVILEGES FOR SECTION 14
-- ----------------------------------------------------------------------------

-- What an organization uses against its plan (settings page, upgrade prompts).
CREATE OR REPLACE VIEW v_organization_usage
WITH (security_invoker = true) AS
SELECT e.organization_id, e.plan_code, e.subscription_status, e.is_entitled,
       e.active_members, e.active_projects, e.vendors,
       (SELECT COALESCE(SUM(f.size_bytes), 0) FROM files f
         WHERE f.organization_id = e.organization_id AND f.status <> 'deleted')          AS storage_bytes,
       (SELECT COUNT(*) FROM ai_reviews a
         WHERE a.organization_id = e.organization_id AND a.status NOT IN ('failed', 'cancelled')
           AND a.created_at >= (date_trunc('month', NOW() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC')) AS ai_reviews_this_month,
       e.limits, e.features
  FROM v_organization_entitlements e;
COMMENT ON VIEW v_organization_usage IS 'Members, projects, vendors, storage and AI reviews used this month, next to the plan limits and features. Visible to organization administrators and the backend.';

-- Members read: files, AI reviews and findings. Administrators read: audit log,
-- reminders, billing invoices. A user reads their own context and events.
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['files', 'ai_reviews', 'ai_review_findings'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY org_read ON %I FOR SELECT TO authenticated USING (organization_id IN (SELECT fn_user_org_ids()))', t);
  END LOOP;
  FOREACH t IN ARRAY ARRAY['audit_log', 'reminders', 'billing_invoices'] LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('CREATE POLICY admin_read ON %I FOR SELECT TO authenticated USING (organization_id IN (SELECT fn_user_admin_org_ids()))', t);
  END LOOP;
END $$;

ALTER TABLE user_organization_context ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_read ON user_organization_context FOR SELECT TO authenticated USING (user_id = auth.uid());
ALTER TABLE auth_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY own_or_admin_read ON auth_events FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR organization_id IN (SELECT fn_user_admin_org_ids()));
ALTER TABLE idempotency_keys ENABLE ROW LEVEL SECURITY;   -- no client policy: backend only

REVOKE ALL ON user_organization_context, auth_events, audit_log, idempotency_keys, files, reminders,
              billing_invoices, ai_reviews, ai_review_findings,
              v_my_organizations, v_backend_rpc_catalog, v_ai_review_overview, v_organization_usage
  FROM anon;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON user_organization_context, auth_events, audit_log, idempotency_keys,
              files, reminders, billing_invoices, ai_reviews, ai_review_findings FROM authenticated;
REVOKE ALL ON idempotency_keys, v_backend_rpc_catalog FROM authenticated;
GRANT SELECT ON user_organization_context, auth_events, audit_log, files, reminders, billing_invoices,
                ai_reviews, ai_review_findings, v_my_organizations, v_ai_review_overview, v_organization_usage
  TO authenticated;

GRANT SELECT, INSERT, UPDATE ON user_organization_context, files, reminders, billing_invoices,
                                ai_reviews, ai_review_findings, idempotency_keys TO service_role;
GRANT SELECT, INSERT ON auth_events, audit_log TO service_role;
GRANT SELECT ON v_my_organizations, v_backend_rpc_catalog, v_ai_review_overview, v_organization_usage TO service_role;

-- Supabase Storage: private bucket + read policy keyed on the organization id
-- in the first folder of the object path. Uploads and downloads of signed URLs
-- are created by the backend. Skipped when the storage schema is not present.
DO $$
BEGIN
  IF to_regclass('storage.objects') IS NOT NULL AND to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public) VALUES ('documents', 'documents', FALSE)
    ON CONFLICT (id) DO NOTHING;
    BEGIN
      DROP POLICY IF EXISTS documents_org_read ON storage.objects;
      CREATE POLICY documents_org_read ON storage.objects FOR SELECT TO authenticated
        USING (bucket_id = 'documents'
               AND (storage.foldername(name))[1] IN (SELECT o::text FROM public.fn_user_org_ids() AS o));
    EXCEPTION WHEN insufficient_privilege THEN
      RAISE NOTICE 'Could not create the storage policy: run it from the Supabase SQL editor as postgres';
    END;
  ELSE
    RAISE NOTICE 'storage schema not found: skipping the documents bucket and its policy';
  END IF;
END $$;

-- Register the background jobs when pg_cron is available (no-op otherwise).
SELECT fn_schedule_background_jobs();

-- ============================================================================
-- DEPLOYMENT NOTES
-- ============================================================================
--  1. Run this file on an EMPTY database (new installs). To convert an existing
--     single-tenant database, use a migration that: creates the tenancy tables and
--     the first organization; adds organization_id with the first organization's
--     id as a constant DEFAULT (no row rewrite, so the append-only milestone_events
--     trigger is not hit) and then drops the default; builds memberships from
--     users.role; swaps the global contract_number, contract_signers.email and
--     holidays.holiday_date uniqueness for the per-organization constraints; seeds
--     organization_counters above the highest existing contract number; then
--     installs triggers, RLS and the new functions.
--  2. Set the first organization's timezone to match the previous hardcoded
--     behaviour. New organizations default to UTC.
--  3. SIGNATURES THAT CHANGED (the backend must be updated):
--       business-day functions  fn_is_business_day / fn_add_business_days /
--                               fn_business_days_between: organization_id first
--       fn_create_holiday_range: organization_id first
--       ALL RPCs now take p_organization_id as the FIRST argument and assert that
--       every id belongs to it: fn_create_award, fn_create_bid_package_with_
--       invitations, fn_cancel_bid_package, fn_create_milestone,
--       transition_milestone, fn_record_milestone_response,
--       fn_mark_contract_complete.
--     New RPC: fn_create_organization (organization + first admin, atomically).
--  4. CLIENTS ARE READ-ONLY. If the frontend currently writes directly to any table
--     (insert/update/delete via the Supabase client), move that write into the
--     backend before cutover. `select *` on magic_link_tokens,
--     milestone_checkin_tokens and organization_invitations is denied by design:
--     select named columns.
--  5. Root-table inserts must supply organization_id: projects, vendors,
--     bid_templates, contract_signers, holidays, notifications, email_log,
--     organization_invitations. It cannot be changed afterwards.
--  6. User references (created_by, uploaded_by, awarded_by, ...) must be ACTIVE
--     members of the row's organization: the database rejects anyone else. Add the
--     membership before creating records on that user's behalf.
--  7. Sign-up never chooses a role: users.role is always 'project_manager', and the
--     real role is set in memberships by the backend (invitation acceptance).
--  8. An organization must always keep one active admin (last-admin guard).
--  9. Storage: new uploads should be prefixed with the organization_id; existing
--     paths keep working.
-- 10. v4.2 added: organization_settings, invoices / invoice_approvals / payments,
--     plans / subscriptions / billing_events, v_contract_financials,
--     v_organization_entitlements and fn_org_has_room. plans are seeded with
--     PLACEHOLDER limits and no prices: set them before enabling billing.
-- 11. v4.3 (Section 11) adds, and the backend must adopt:
--       WRITE PATHS: approve / reject invoices ONLY through fn_decide_invoice (it
--         records the decision and moves the status atomically; direct status
--         updates are rejected). Set contract amounts after execution ONLY through
--         fn_create_change_order / fn_decide_change_order. Certify a completed
--         milestone through fn_certify_milestone BEFORE the vendor can invoice it.
--       BEHAVIOUR CHANGES: a progress/final invoice needs a certified milestone and
--         cannot exceed its certified amount; retention must equal the contract
--         retention_rate; a new invoice must start as 'submitted'; finance approval
--         needs the 'finance' stage (admins hold all stages; project managers hold
--         'pm' unless memberships.invoice_approval_stages says otherwise);
--         payments and invoices cannot be deleted (service_role DELETE revoked).
--       SWITCHES (organization_settings): require_milestone_certification,
--         enforce_invoice_terms, invoice_distinct_approvers,
--         require_verified_bank_account. Data imports of historical invoices set
--         app.invoice_import = 'on' for the transaction.
--       SUBSCRIPTIONS: every new organization gets a trial subscription on the plan
--         flagged is_default_trial (placeholder: 'pro'). Existing organizations
--         without a live subscription get an ACTIVE manual Enterprise subscription;
--         review these rows. Plan limits are enforced by triggers (error PT402).
--       WEBHOOKS: write provider events to billing_webhook_inbox first; copy to
--         billing_events once the organization is known. Run
--         fn_purge_billing_payloads on a schedule.
--       Still NOT in this schema: advances, per-organization role definitions beyond
--         admin / project_manager, and project-level settings overrides.
-- 12. v4.4 (Section 12) adds budgets and cost codes:
--       cost_codes are seeded (ten top-level codes) for every new organization.
--       A project has one budget: edit its lines while draft, approve with
--       fn_approve_budget (freezes original amounts), then change it only through
--       fn_transfer_budget / fn_adjust_budget (append-only budget_adjustments).
--       Link each contract to its budget lines in contract_budget_allocations
--       (they reserve budget from draft and commit it at execution). With
--       organization_settings.budget_control_mode = 'block' (default) an
--       allocation above a line's revised budget is rejected.
--       Read the position from v_budget_line_status and v_project_financials.
--       Contracts with no allocation show up as unallocated_commitment.
-- 13. v4.5 (Section 13) completes the product flow:
--       FEASIBILITY: opportunities -> feasibility_scenarios (base, best, worst,
--         delayed, higher cost ... created with fn_derive_scenario) -> results in
--         v_feasibility_metrics (cost, GDV, profit, margin, ROI, NPV, IRR, break-even,
--         funding / equity / debt, peak cash, viability) -> go / no-go with
--         fn_decide_opportunity (development, finance, executive; executive needs an
--         administrator) -> fn_convert_opportunity creates the project and a DRAFT
--         budget from the base scenario (cost codes 01-05, 07-09).
--       FUNDING AND CASH FLOW: funding_sources and funding_draws (draws capped at the
--         committed amount), project_cash_entries (income, other spend, debt
--         repayment, planned or actual). v_project_cash_flow adds vendor payments and
--         approved payables falling due, and shows closing cash and the funding gap.
--       ACCOUNTING EXPORT: set cost_codes.gl_account, then fn_create_accounting_export
--         (invoices or payments for a period; an item is in one live batch) and read
--         v_accounting_export_lines. fn_void_accounting_export frees the items.
--       FX: add exchange_rates (append-only); fn_fx_rate / fn_convert_amount;
--         v_contract_financials_base reports contracts in the organization currency.
--       CLOSEOUT: punch_list_items, contract_closeout (manual confirmations) and
--         fn_contract_closeout_checks / fn_close_contract (12 conditions, incl. retention
--         released and all invoices paid); fn_seed_project_closeout, then
--         fn_close_project (documents accepted, owner acceptance, contracts closed out).
--         lessons_learned, vendors.standing and vendor_performance_reviews.criteria_scores
--         record the vendor and lessons outcomes.
--       FINAL AUDIT AND BENCHMARKS (per organization, never across tenants):
--         v_project_final_audit, v_project_benchmarks, v_trade_cost_benchmarks,
--         v_cycle_time_benchmarks.
--       Section 13.0 also fixes a v4.4 privilege gap: vendor_bank_accounts.secret_ref
--         is no longer readable by clients, and anon holds no privileges on any table.
--       Backend RPCs to call (all take p_organization_id first, service_role only):
--         fn_derive_scenario, fn_decide_opportunity, fn_convert_opportunity,
--         fn_create_accounting_export, fn_void_accounting_export, fn_close_contract,
--         fn_seed_project_closeout, fn_close_project, fn_fx_rate, fn_convert_amount.
-- 14. v4.6 (Section 14) puts the application-layer foundations in the database:
--       SIGN-IN AND ORGANIZATION CONTEXT: sign-in itself is Supabase Auth. After it, call
--         fn_my_organizations, then fn_resolve_organization_context(user, requested org) on
--         EVERY request (role, approval stages, plan, entitlement; PT422 = ask the user to
--         pick an organization). fn_set_active_organization remembers the choice.
--         Invitations: fn_create_invitation (backend generates the token, only its hash is
--         stored), fn_accept_invitation, fn_revoke_invitation, fn_expire_invitations.
--         auth_events records sign-ins, failures and organization switches.
--       BACKEND CALL LAYER: start each transaction with fn_set_request_context(org, user,
--         request id). The audit trigger then logs every change to the key tables to
--         audit_log with the actor (secrets such as token hashes and vault references are
--         left out); fn_write_audit logs business events. Send an idempotency key with each
--         mutating RPC (fn_idempotency_begin / _complete) so retries are safe.
--         v_backend_rpc_catalog lists everything the backend can call.
--       FILE STORAGE: fn_register_file returns an object_path (always <organization id>/...)
--         for the signed upload URL; after upload and virus scan call fn_complete_file_upload
--         (clean -> available, infected -> quarantined); fn_delete_file soft-deletes. The
--         plan limit max_storage_mb is enforced. A private "documents" bucket and a read
--         policy on storage.objects are created when the Supabase storage schema exists.
--       SCHEDULED REMINDERS: enable pg_cron and fn_schedule_background_jobs registers the
--         jobs (it is called at the end of this file and can be called again). A worker
--         loop: fn_claim_due_reminders -> send the email -> fn_complete_reminder (retries
--         with backoff). Kinds: bid_deadline, payment_due, payment_overdue,
--         defect_liability_ending, trial_ending. Controlled per organization by
--         reminders_enabled, reminder_days_before, payment_due_warning_days and
--         defect_liability_warning_days, and by the automated_reminders plan feature.
--         Without pg_cron call fn_enqueue_reminders, fn_expire_trials, fn_expire_invitations,
--         fn_purge_idempotency_keys, fn_purge_billing_payloads and fn_purge_reminders from
--         the backend scheduler.
--       BILLING PROVIDER: the webhook handler calls fn_record_billing_webhook (first time
--         only), then fn_sync_subscription and / or fn_record_billing_invoice, then
--         fn_complete_billing_webhook. The first sync links the provider subscription to
--         the organization trial row. fn_expire_trials pauses ended trials with no provider
--         subscription. fn_org_has_feature tells whether the plan includes a feature.
--       AI REVIEW: fn_request_ai_review (needs the ai_review plan feature, the
--         ai_review_enabled setting and the monthly quota max_ai_reviews_per_month) ->
--         fn_start_ai_review -> fn_complete_ai_review (summary, risk level, recommendation,
--         findings, tokens and cost) -> a person records fn_decide_ai_review (accepted,
--         overridden or dismissed; the last two need a reason) and works the findings with
--         fn_handle_ai_finding. The AI never approves anything: no AI function writes to
--         invoices, approvals, awards or contracts.
--       USAGE: v_organization_usage shows members, projects, vendors, storage and AI use
--         beside the plan limits. Placeholders still to set before launch: plan limits
--         (max_storage_mb, max_ai_reviews_per_month, members, projects, vendors), trial
--         length and plan prices.
-- ============================================================================
-- END OF SCHEMA
-- ============================================================================
