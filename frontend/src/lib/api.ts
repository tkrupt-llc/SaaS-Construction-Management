import axios from "axios";
import { supabase } from "./supabase";

export const api = axios.create({
  baseURL: import.meta.env.VITE_API_BASE_URL || "/api",
  headers: { "Content-Type": "application/json" },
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

export type Organization = {
  id: string;
  name: string;
  legal_name: string | null;
  slug: string;
  timezone: string;
  fiscal_year_start_month: number;
  locale: string;
  currency: string;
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
