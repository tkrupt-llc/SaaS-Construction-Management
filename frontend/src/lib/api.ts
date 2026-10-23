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
    // Pydantic prefixes custom validator messages with "Value error, ".
    if (Array.isArray(detail)) return detail.map((item) => String(item.msg).replace(/^Value error, /, "")).join(" ");
    if (!error.response) return "Could not reach the API. Is the backend running?";
  }
  return error instanceof Error ? error.message : "Something went wrong. Please try again.";
}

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
