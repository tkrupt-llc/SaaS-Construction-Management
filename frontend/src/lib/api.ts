import axios from "axios";
import { supabase } from "./supabase";

export const api = axios.create({
  baseURL: import.meta.env.VITE_API_BASE_URL || "/api",
});

api.interceptors.request.use(async (config) => {
  // The access token held by a component can expire during a long session.
  // Ask Supabase for its current session before sending protected requests.
  if (config.headers.Authorization && supabase) {
    const { data } = await supabase.auth.getSession();
    if (data.session) config.headers.Authorization = `Bearer ${data.session.access_token}`;
  }
  return config;
});

// The backend refuses a request whose sign-in is older than the organization
// allows. The app listens for this and signs the user out.
export const SESSION_EXPIRED_EVENT = "app:session-expired";

api.interceptors.response.use(undefined, (error) => {
  if (getApiErrorCode(error) === "session_expired") window.dispatchEvent(new Event(SESSION_EXPIRED_EVENT));
  return Promise.reject(error);
});

export type Membership = {
  user_id: string;
  role: string;
  role_name: string;
  is_active: boolean;
  permissions: string[];
};

export type CompanyType = "developer" | "contractor" | "both";

/** Which steps of Home's Get started list are done. */
export type SetupProgress = Record<"hidden" | "profile" | "cost_codes" | "approvals" | "vendors" | "team" | "project", boolean>;

export type Organization = {
  id: string;
  name: string;
  legal_name: string | null;
  slug: string;
  timezone: string;
  fiscal_year_start_month: number;
  locale: string;
  currency: string;
  company_type: CompanyType;
  /** Null until the first-login setup is finished or skipped. */
  setup_done_at: string | null;
  membership: Membership;
};

export type MyOrganization = {
  organization_id: string;
  name: string;
  slug: string;
  role: string;
  role_name: string;
  is_active: boolean;
};

export type OrganizationUpdate = Pick<
  Organization,
  "name" | "legal_name" | "slug" | "timezone" | "fiscal_year_start_month" | "locale" | "currency"
>;

export type Invitation = {
  id: string;
  email: string;
  role: string;
  expires_at: string;
  token: string;
};

export type PendingInvitation = Omit<Invitation, "token"> & {
  status: "pending";
  created_at: string;
};

export type OrganizationMember = {
  user_id: string;
  email: string;
  full_name: string;
  role: string;
  role_name: string;
  joined_at: string;
};

export function authHeaders(token: string) {
  return { Authorization: `Bearer ${token}` };
}

export function getApiError(error: unknown): string {
  if (axios.isAxiosError(error)) {
    const detail = error.response?.data?.detail;
    if (typeof detail === "string") return detail;
    // Sign-in policy errors carry { code, message }.
    if (detail && typeof detail === "object" && typeof detail.message === "string") return detail.message;
    // Pydantic prefixes custom validator messages with "Value error, ".
    if (Array.isArray(detail)) return detail.map((item) => String(item.msg).replace(/^Value error, /, "")).join(" ");
    if (!error.response) return "Could not reach the API. Is the backend running?";
  }
  return error instanceof Error ? error.message : "Something went wrong. Please try again.";
}

/** "mfa_required" or "session_expired" when the organization's sign-in policy refused the request. */
export function getApiErrorCode(error: unknown): string | undefined {
  if (!axios.isAxiosError(error)) return undefined;
  const detail = error.response?.data?.detail;
  return detail && typeof detail === "object" && typeof detail.code === "string" ? detail.code : undefined;
}

export type SecurityPolicy = {
  require_mfa: boolean;
  session_max_hours: number | null;
  /** When the caller's own sign-in ends under the policy; null without a limit. */
  session_expires_at: string | null;
  /** Whether the caller's current session passed an authenticator check. */
  mfa_verified: boolean;
};

export type SettingLevel = "organization" | "project" | "contract";

/** A registered setting with its effective value at the requested level. */
export type SettingView = {
  key: string;
  module: string;
  label: string;
  description: string;
  value_type: "boolean" | "integer" | "number" | "text" | "choice";
  default_value: unknown;
  nullable: boolean;
  min_value: number | null;
  max_value: number | null;
  choices: { value: unknown; label: string }[] | null;
  allowed_levels: SettingLevel[];
  edit_permission: string;
  /** The level these values were read at. */
  level: SettingLevel;
  value: unknown;
  /** Where the effective value comes from. */
  source: "platform" | "plan" | SettingLevel;
  can_edit: boolean;
};

export type MemberMfa = {
  user_id: string;
  email: string;
  full_name: string;
  mfa_enabled: boolean;
};

export type Role = {
  id: string;
  key: string;
  name: string;
  description: string | null;
  is_system: boolean;
  permissions: string[];
  member_count: number;
};

export type Permission = {
  key: string;
  module: string;
  label: string;
  description: string;
};

export type ApprovalAction = "partial_approved" | "amount_adjusted" | "clarification_requested" | "on_hold";
export type ApprovalDecision = "approved" | "rejected" | "hold_released" | ApprovalAction;

export type ApprovalDayType = "business" | "calendar";

export type ApprovalStepRule = {
  position: number;
  name: string;
  approver_role: string | null;
  approver_user_id: string | null;
  /** Whoever holds this project role on the request's project. */
  approver_project_role_id: string | null;
  /** The step is needed only when the amount is above applies_above and at most
   *  applies_up_to; null = no limit on that side. */
  applies_above: number | null;
  applies_up_to: number | null;
  allowed_actions: ApprovalAction[];
  /** Days to complete the step once it is current; null = no time limit. */
  due_days: number | null;
  due_day_type: ApprovalDayType | null;
  /** Approvals the step needs: 1 to 10, or 0 for everyone who holds the role. */
  approvals_needed: number;
  approver_label: string;
  /** A named approver who is no longer an active member. */
  approver_inactive: boolean;
};

/** An approval process with the chain that applies to it. */
export type ApprovalProcessRules = {
  key: string;
  label: string;
  description: string;
  has_amount: boolean;
  /** The optional actions this process's steps may allow. */
  actions: ApprovalAction[];
  source: "organization" | "project";
  updated_at: string | null;
  updated_by: string | null;
  steps: ApprovalStepRule[];
  can_edit: boolean;
};

export type ApprovalStatus = "pending" | "on_hold" | "approved" | "rejected" | "revision_requested" | "cancelled";

export type ApprovalRequestRow = {
  id: string;
  process_key: string;
  process_label: string;
  subject_id: string;
  project_id: string | null;
  title: string;
  requested_amount: number | null;
  current_amount: number | null;
  status: ApprovalStatus;
  current_position: number | null;
  awaiting_clarification: boolean;
  submitted_by: string;
  submitted_by_name: string;
  submitted_at: string;
  finished_at: string | null;
  current_step: string | null;
  current_approver: string | null;
  /** The current step's last day (ISO date); null without a time limit. */
  due_on: string | null;
  /** Days past due_on; 0 when not late. */
  overdue_days: number;
  /** The clock is stopped: on hold, or waiting for a clarification answer. */
  paused: boolean;
};

export type BudgetLineMove = { id: string; label: string; before?: number; after?: number };

/** What a request is about; before and after only while it is open. */
export type ApprovalSubject = {
  project_name?: string;
  opportunity?: {
    id: string; name: string; type_label: string; location: string | null; estimated_units: number | null; currency: string;
    base: { total_development_cost: number; gross_development_value: number; net_profit: number; margin_pct: number | null;
      irr_pct: number | null; npv: number | null; peak_cash_requirement: number; viability: string } | null;
    scenarios: { name: string; kind: string; net_profit: number | null; margin_pct: number | null; irr_pct: number | null }[];
    checks: { key: string; level: "problem" | "warning"; message: string }[];
  };
  budget_change?: {
    reason: string; source: "client_instruction" | "variation" | "site_change";
    funding: "line" | "contingency" | "additional"; amount: number; schedule_days: number;
    to: BudgetLineMove; from: BudgetLineMove | null; total: { before: number; after: number } | null;
  };
  budget?: { total: number; lines: { id: string; label: string; amount: number; is_contingency: boolean }[] };
  award?: {
    package_name: string; vendor_name: string; amount: number; budget: number; reason: string | null; notify_others: boolean;
    pricing: "lines" | "total"; includes_tax: boolean; exclusions: string | null; start_date: string | null; notes: string | null;
    lines: { id: string; label: string; budget: number; price: number | null }[];
    others: { vendor_name: string; total: number; includes_tax: boolean; complete: boolean }[];
  };
  change_order?: {
    code: string; title: string; description: string | null; amount: number; schedule_days: number;
    contract_number: string; contract_title: string | null; vendor_name: string; original_amount: number;
    contract_amount: number; after: number | null; end_date: string | null;
    lines: { label: string; change: number; budget: number; on_contract: number; after: number | null }[];
  };
  invoice?: {
    invoice_id: string; project_id: string; contract_id: string; code: string; invoice_number: string; invoice_type: string;
    invoice_date: string; due_date: string | null; vendor_name: string; contract_number: string; contract_title: string | null;
    contract_amount: number; retention_rate: number | null; gross: number; retention: number; tax: number; payable: number;
    file_name: string | null; notes: string | null; from: string; billed_before: number;
    lines: { label: string; amount: number; line_amount: number; billable: number; has_milestones: boolean }[];
  };
  schedule?: {
    start: string | null; end: string | null;
    tasks: { id: string; name: string; phase_name: string | null; start_date: string | null; end_date: string | null; baseline_end: string | null }[];
  };
};

export type ApprovalRequest = Omit<ApprovalRequestRow, "current_step" | "current_approver"> & {
  has_amount: boolean;
  subject: ApprovalSubject;
  steps: {
    position: number; name: string; approver_label: string; allowed_actions: ApprovalAction[];
    status: "waiting" | "current" | "approved"; approved_amount: number | null;
    decided_by_name: string | null; decided_at: string | null;
    /** Approvals given at this step, how many it needs, and who gave them. */
    approvals_given: number; approvals_needed: number; approved_by_names: string[];
  }[];
  history: {
    id: string; position: number | null; action: string; amount: number | null; notes: string | null;
    actor_name: string | null; created_at: string;
    /** A delegate's decision: whom they stood in for. */
    on_behalf_of_name: string | null;
    /** A reassigned entry: who the step moved to. */
    assigned_to_name: string | null;
  }[];
  can_decide: boolean;
  allowed_actions: ApprovalAction[];
  /** The most an adjusted approval may set, for the caller's decision; null when they cannot decide. */
  max_amount: number | null;
  /** Why the caller cannot approve right now (rejecting, sending back and holding still work); null = they can. */
  approve_blocked: string | null;
  can_answer: boolean;
  can_cancel: boolean;
  can_reassign: boolean;
};

/** Time away: delegate_user_id approves for user_id from starts_on to ends_on (both included). */
export type Delegation = {
  id: string;
  user_id: string;
  user_name: string;
  delegate_user_id: string;
  delegate_name: string;
  starts_on: string;
  ends_on: string;
  /** Today falls inside the dates. */
  active: boolean;
};

export type AppNotification = {
  id: string;
  title: string;
  message: string | null;
  notification_type: string;
  reference_type: string | null;
  reference_id: string | null;
  is_read: boolean;
  created_at: string;
};

/** A non-working day for business-day deadlines (Task 4.3). */
export type Holiday = { id: string; holiday_date: string; name: string };

// ---------------------------------------------------------------------------
// Projects (Task 7.1)
// ---------------------------------------------------------------------------

export type ProjectStatus = "planning" | "active" | "on_hold" | "completed" | "cancelled";

export type ProjectRow = {
  id: string;
  name: string;
  status: ProjectStatus;
  project_type_id: string | null;
  type_name: string | null;
  current_phase_id: string | null;
  phase_name: string | null;
  start_date: string | null;
  estimated_end_date: string | null;
  archived_at: string | null;
  /** Names of the team members holding a role that manages the project. */
  managers: string[];
};

export type ProjectPhase = { id: string; name: string; position: number };

export type ProjectRoleRef = { id: string; key: string; name: string; manages_project: boolean };

export type ProjectTeamMember = { user_id: string; name: string | null; email: string | null; roles: ProjectRoleRef[] };

export type ProjectFields = {
  description: string | null;
  address: string | null;
  city: string | null;
  state: string | null;
  zip_code: string | null;
  client_name: string | null;
  general_contractor_name: string | null;
  construction_manager_name: string | null;
  start_date: string | null;
  estimated_end_date: string | null;
};

export type ProjectDetail = ProjectRow & ProjectFields & {
  phases: ProjectPhase[];
  team: ProjectTeamMember[];
  can_edit: boolean;
};

/** A company's project type, with the phases a new project of the type starts with. */
export type ProjectType = {
  id: string;
  name: string;
  sort_order: number;
  is_active: boolean;
  in_use: boolean;
  phases: ProjectPhase[];
};

/** Who does what on a project. Grants no permissions; manages_project lets holders edit the project. */
export type ProjectRole = {
  id: string;
  key: string;
  name: string;
  manages_project: boolean;
  sort_order: number;
  is_active: boolean;
  in_use: boolean;
};

/** Task 7.2: a company cost code (flat, in tree order: parent, then its children). */
export type CostCodeRow = {
  id: string;
  code: string;
  name: string;
  parent_id: string | null;
  level: number;
  is_active: boolean;
  in_use: boolean;
};

export type BudgetLine = {
  id: string;
  cost_code_id: string;
  cost_code: string;
  cost_code_name: string;
  top_code: string;
  top_name: string;
  phase_id: string | null;
  phase_name: string | null;
  wbs_item_id: string | null;
  wbs_name: string | null;
  cost_type_id: string | null;
  cost_type_name: string | null;
  description: string | null;
  original_amount: number;
  adjustments_total: number;
  revised_amount: number;
  committed_cost: number;
  reserved_budget: number;
  approved_cost: number;
  paid_cost: number;
  uncommitted_budget: number;
  forecast_at_completion: number;
  forecast_variance: number;
  forecast_uncommitted: number | null;
  forecast_note: string | null;
  forecast_updated_at: string | null;
  forecast_updated_by_name: string | null;
  is_contingency: boolean;
};

export type ProjectTask = {
  id: string;
  name: string;
  description: string | null;
  phase_id: string | null;
  phase_name: string | null;
  wbs_item_id: string | null;
  wbs_name: string | null;
  cost_code_id: string | null;
  cost_code: string | null;
  cost_code_name: string | null;
  responsible_user_id: string | null;
  responsible_name: string | null;
  start_date: string | null;
  end_date: string | null;
  baseline_start: string | null;
  baseline_end: string | null;
  slip_days: number | null;
};

export type ProjectSchedule = {
  tasks: ProjectTask[];
  schedule: { status: "none" | "in_review" | "approved"; run_id: string | null; approved_at: string | null };
  can_edit: boolean;
};

export type BudgetChange = {
  id: string;
  number: number;
  title: string;
  reason: string;
  source: "client_instruction" | "variation" | "site_change";
  amount: number;
  schedule_days: number;
  funding: "line" | "contingency" | "additional";
  status: "in_review" | "approved" | "rejected" | "withdrawn";
  run_id: string | null;
  mine: boolean;
  requested_by_name: string;
  created_at: string;
  to_line: { id: string; label: string };
  from_line: { id: string; label: string } | null;
};

export type BudgetDetail = {
  budget: {
    id: string;
    status: "draft" | "approved";
    in_review: boolean;
    run_id: string | null;
    approved_by: string | null;
    approved_at: string | null;
    currency: string | null;
  } | null;
  lines: BudgetLine[];
  totals: { contingency_left: number; budget: number; committed: number; approved: number; paid: number; forecast: number; remaining: number; variance: number } | null;
  can_edit: boolean;
};

export type BudgetHealthRow = {
  project_id: string;
  project_name: string;
  budget: number;
  committed: number;
  percent_committed: number;
  over_budget: boolean;
};

/** The package's latest award request (Task 8.9). */
export type BidAward = {
  id: string; status: "in_review" | "awarded" | "rejected" | "withdrawn" | "cancelled"; bid_id: string; vendor_id: string;
  vendor_name: string; amount: number; reason: string | null; run_id: string | null; notify_others: boolean;
  requested_at: string; awarded_at: string | null;
};

export type BidPackage = {
  id: string;
  name: string;
  scope: string;
  trade_id: string | null;
  trade_name: string | null;
  deadline: string | null;
  opened_at: string | null;
  /** lines: vendors price each budget line. total: one price for the package. */
  pricing: "lines" | "total";
  bids_received: number;
  status: "draft" | "open" | "closed" | "evaluating" | "awarded" | "cancelled";
  award: BidAward | null;
  budget: number;
  lines: { id: string; label: string; budget: number }[];
  /** addendum_number is set on files issued with an addendum. */
  files: { id: string; file_name: string; file_size: number; addendum_number: string | null }[];
  addenda: BidAddendum[];
  questions: BidQuestion[];
  invitations: {
    id: string; vendor_id: string; vendor_name: string; contact_name: string; email: string;
    status: string; sent_at: string | null; opened_at: string | null; reminder_sent_at: string | null;
    submitted_at: string | null; versions: number;
  }[];
};

export type BidAddendum = { id: string; number: string; title: string; description: string | null; issued_at: string };
/** vendor_name and answered_by are shown to the team only; vendors see answered questions without names. */
export type BidQuestion = {
  id: string; question: string; asked_at: string; answer: string | null; answered_at: string | null;
  vendor_name?: string; answered_by?: string | null; mine?: boolean;
};

/** A bid's content. prices: by budget line id; a line left out was not priced. */
export type BidContent = {
  version: number; submitted_at: string; total: number; exclusions: string | null; notes: string | null;
  start_date: string | null; includes_tax: boolean; prices: Record<string, number>;
  files: { id: string; file_name: string; file_size: number }[];
};

export type BidComparison = {
  opened_at: string; opened_by: string; pricing: "lines" | "total"; award: BidAward | null;
  lines: { id: string; label: string; budget: number }[];
  bids: (BidContent & { id: string; vendor_id: string; vendor_name: string })[];
  no_bid: string[];
};

export type ProjectBids = { can_edit: boolean; packages: BidPackage[] };

export type VendorContact = { id: string; full_name: string; email: string; phone: string | null; is_primary: boolean };

export type VendorRow = {
  id: string;
  company_name: string;
  phone: string | null;
  address: string | null;
  city: string | null;
  state: string | null;
  zip_code: string | null;
  license_number: string | null;
  license_expires_on: string | null;
  insurance_expires_on: string | null;
  rating_performance: number | null;
  rating_quality: number | null;
  rating_payment: number | null;
  rating_note: string | null;
  is_active: boolean;
  trades: { id: string; name: string }[];
  contacts: VendorContact[];
};

/** A starter trade, or the company's own (is_own). */
export type TradeRow = { id: string; name: string; is_own: boolean; is_active: boolean; in_use: boolean };

export type TaxCodeRow = {
  id: string;
  name: string;
  rate: number;
  is_default: boolean;
  is_active: boolean;
  in_use: boolean;
};

export type ProjectTax = {
  tax_code_id: string | null;
  effective: { id: string; name: string; rate: number };
};

export type CostTypeRow = {
  id: string;
  code: string;
  name: string;
  sort_order: number;
  is_active: boolean;
  in_use: boolean;
};

export type ImportRow = { row_number: number; code?: string | null; name: string | null; contact?: string | null;
  action: "add" | "update" | "skip" | "error"; error: string | null; note?: string | null };
export type ImportResult = { rows: ImportRow[]; added: number; updated?: number; skipped?: number; errors: number };

/** A company code as one project sees it: hidden when it or an ancestor is hidden there. */
export type ProjectCostCodeRow = CostCodeRow & { hidden: boolean; hidden_directly: boolean };

/** One item of a project's work breakdown (flat, in tree order). */
export type WbsItemRow = {
  id: string;
  code: string | null;
  name: string;
  parent_id: string | null;
  level: number;
  position: number;
  is_active: boolean;
  in_use: boolean;
};

export type ContractStatus = "draft" | "executed" | "completed" | "terminated";
export type ContractType = "subcontract" | "purchase_order";

export type ContractRow = {
  id: string; contract_number: string; contract_type: ContractType; status: ContractStatus; title: string | null;
  amount: number; currency: string; vendor_id: string; vendor_name: string; package_id: string | null;
  signed_at: string | null; created_at: string; signature_status?: SignatureStatus | null;
  invoice_totals?: InvoiceTotals | null;
};

export type ContractLine = { line_id: string; label: string; budget: number; remaining: number; amount: number; bid: number | null };
export type ContractFile = { id: string; file_name: string; file_size: number; created_at?: string };

export type ContractDetail = ContractRow & {
  scope: string | null; retention_rate: number | null; payment_terms_days: number | null;
  warranty_months: number | null; delay_penalty_per_day: number | null;
  start_date: string | null; end_date: string | null; void_reason: string | null; award_id: string;
  package_name: string | null; pricing: "lines" | "total" | null; can_edit: boolean;
  lines: ContractLine[]; files: ContractFile[]; package_files: ContractFile[]; signature: ContractSignature | null;
  original_amount: number; change_orders: ChangeOrder[];
  /** The vendor's live link to the signed contract, if one was sent. */
  vendor_link: { sent_at: string; opened_at: string | null; contact_name: string; email: string } | null;
  milestones: ContractMilestone[];
  /** What can be billed on each line: done milestones where it has any, else the line's amount. */
  billable: Record<string, number>;
  billing: BillingLine[];
  invoices: ContractInvoice[];
  invoice_totals: InvoiceTotals;
  closeout: ContractCloseout;
};

/** Task 10.3: what stands in the way of closing a contract, and its lien waiver. */
export type ContractCloseout = {
  checks: { key: "signed" | "invoices_decided" | "invoices_paid" | "retention_released" | "change_orders_decided" | "lien_waiver";
    ok: boolean; detail: string | null }[];
  lien_waiver: { name: string; added_at: string; added_by: string | null } | null;
  closed_at: string | null; closed_by: string | null; final_amount: number | null; defect_liability_end_date: string | null;
};

export type FinalAccountLine = { label: string; original_budget: number; final_budget: number; committed: number;
  final_cost: number; paid: number; variance: number };
export type FinalAccountVendor = { vendor: string; contract: string; title: string; status: ContractStatus;
  original_amount: number; final_amount: number; final_cost: number; paid: number; over_original: number };
export type FinalAccountTotals = { original_budget: number; final_budget: number; committed: number; final_cost: number;
  paid: number; variance: number };

/** Task 10.3: a project's closeout. Open: the checks and the final account so far. Closed: the locked final account. */
export type ProjectCloseout = {
  closed: boolean; lines: FinalAccountLine[]; vendors: FinalAccountVendor[]; totals: FinalAccountTotals;
  can_close?: boolean; checks?: { key: "contracts_closed" | "approvals_finished" | "bidding_finished"; count: number }[];
  completion_date?: string; notes?: string | null; closed_at?: string; closed_by?: string | null;
};

/** Phase 9, task 3: per contract line, what is billable, billed so far and what can be billed now. */
export type BillingLine = {
  line_id: string; label: string; amount: number; billable: number; has_milestones: boolean; billed: number; can_bill: number;
};

export type InvoiceStatus = "submitted" | "revision_requested" | "on_hold" | "approved_for_payment" | "rejected" | "cancelled"
  | "partially_paid" | "paid";

export type ContractInvoice = {
  id: string; code: string; invoice_number: string; invoice_type: string; invoice_date: string; due_date: string | null;
  status: InvoiceStatus; submitted_at: string; gross: number; retention: number; tax: number; payable: number; paid: number;
  file_name: string | null; notes: string | null; rejection_reason: string | null;
  lines: { line_id: string; label: string; amount: number }[];
  entered_by?: string | null; submitted_by?: string | null;
  run_id?: string | null; review?: { status: string; step: string | null } | null;
};

export type InvoiceTotals = { billed: number; retention_held: number; releasable: number; paid: number };

export type ContractMilestone = {
  id: string; line_id: string; line_label: string; name: string; due_date: string | null; amount: number;
  done_at: string | null; done_by?: string | null;
  /** Set while the vendor waits for sign-off. */
  requested_at: string | null; requested_by: string | null; request_note: string | null;
  rejected_at: string | null; rejection_reason: string | null; photos: number;
};
export type MilestonePhoto = { id: string; file_name: string; mime_type: string; created_at: string; url: string | null };

export type SignatureStatus = "sent" | "delivered" | "signed" | "completed" | "declined" | "voided";
export type ContractSignature = {
  id: string; status: SignatureStatus; provider: "docusign" | "console"; signer_name: string; signer_email: string;
  vendor_name: string; vendor_email: string; document_name: string; sent_at: string; vendor_signed_at: string | null;
  completed_at: string | null; void_reason: string | null; reminder_days: number | null; expire_days: number | null;
};
export type ContractSigner = { id: string; full_name: string; email: string; title: string | null; is_active: boolean };

export type ChangeOrder = {
  id: string; code: string; title: string; description: string | null; amount: number; schedule_days: number;
  status: "submitted" | "approved" | "rejected" | "cancelled"; run_id: string | null; created_at: string;
  decided_at: string | null; requested_by: string | null; lines: { line_id: string; amount: number; label: string }[];
};

/** Task 10.1: one project's money (approved budget, contracts, invoices) as on the dashboard. */
export type ProjectMoney = {
  has_budget: boolean; original_budget: number; budget: number; committed: number; uncommitted: number;
  in_review: number; in_review_count: number; approved_cost: number; paid: number; payables: number; retention_held: number;
  forecast: number; cost_to_complete: number; variance: number; variance_percent: number; percent_committed: number;
  pending_change_orders: number; pending_change_amount: number; overdue_count: number; overdue_amount: number; late_tasks: number;
};
/** A month of cash out: paid in past months; expected from this month on (paid_so_far: this month's payments). */
export type CashFlowMonth = { month: string; paid: number | null; expected: number | null; paid_so_far: number | null };
export type ProjectDashboard = ProjectMoney & { alert_percent: number; over_alert: boolean; cash_flow: CashFlowMonth[] };
export type PortfolioRow = ProjectMoney & { project_id: string; project_name: string; status: ProjectStatus; over_alert: boolean };
export type Portfolio = { alert_percent: number; currency: string | null; projects: PortfolioRow[]; cash_flow: CashFlowMonth[] };

/** Home: bids closing, vendor documents expiring and late tasks waiting on this member. */
export type OpenItem = { kind: "bid" | "document" | "task" | "milestone" | "follow_up"; id: string; title: string; sub: string; due: string;
  project_id: string | null; project_name: string | null; vendor_id?: string;
  contract_id?: string; amount?: number; currency?: string };
export type MyOpenItems = { projects: Record<string, string>; items: OpenItem[]; today: string };

/** Task 10.2: the project report for a period. Changes, invoices and payments fall in the period; the rest is as of today. */
export type ProjectReport = {
  organization: string; currency: string | null; from: string | null; to: string | null; today: string;
  project: { name: string; status: ProjectStatus; address: string | null; client: string | null; start_date: string | null; end_date: string | null };
  money: ProjectDashboard;
  budget: { cost_code: string; name: string; original: number; changes: number; budget: number; committed: number;
    approved: number; paid: number; forecast: number; variance: number }[];
  contracts: { number: string; title: string | null; vendor: string; status: string; original: number; value: number;
    billed: number; retention_held: number; paid: number; percent_billed: number }[];
  changes: { kind: string; number: string; title: string; amount: number; date: string; detail: string }[];
  invoices: { number: string; vendor_number: string; vendor: string; contract: string; type: string; date: string;
    due_date: string | null; status: string; gross: number; retention: number; tax: number; payable: number; paid: number }[];
  payments: { date: string; vendor: string; invoice: string; contract: string; amount: number; method: string; reference: string | null }[];
  late: { kind: "Task" | "Invoice"; name: string; due: string; days_late: number; amount: number | null }[];
};
