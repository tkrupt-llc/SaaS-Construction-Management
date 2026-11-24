import { useQuery } from "@tanstack/react-query";
import {
  api, authHeaders, type AppNotification, type BudgetDetail, type BudgetHealthRow, type ProjectTax, type TaxCodeRow, type TradeRow, type VendorRow, type ApprovalProcessRules, type ApprovalRequest, type Delegation, type Holiday, type ApprovalRequestRow, type MemberMfa, type MyOrganization, type OrganizationMember, type PendingInvitation, type Permission, type Role, type ProjectDetail, type ProjectRole, type ProjectRow, type ProjectStatus, type ProjectType, type SecurityPolicy, type SettingView, type CostCodeRow, type CostTypeRow, type ProjectCostCodeRow, type WbsItemRow,
} from "./api";
import { supabase } from "./supabase";

// Organization-scoped data is keyed by organization id, so switching the
// active organization never shows another organization's cached rows.

export function useMembers(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["members", organizationId],
    enabled,
    queryFn: async () => (await api.get<OrganizationMember[]>("/organizations/members", { headers: authHeaders(token) })).data,
  });
}

export function usePendingInvitations(token: string, organizationId: string, enabled: boolean) {
  return useQuery({
    queryKey: ["invitations", organizationId],
    enabled,
    queryFn: async () => (await api.get<PendingInvitation[]>("/invitations", { headers: authHeaders(token) })).data,
  });
}

export function useRoles(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["roles", organizationId],
    enabled,
    queryFn: async () => (await api.get<Role[]>("/roles", { headers: authHeaders(token) })).data,
  });
}

export function usePermissionCatalog(token: string) {
  return useQuery({
    queryKey: ["permission-catalog"],
    queryFn: async () => (await api.get<Permission[]>("/permissions", { headers: authHeaders(token) })).data,
    staleTime: 10 * 60_000,
  });
}

export function useSecurityPolicy(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["security", organizationId],
    queryFn: async () => (await api.get<SecurityPolicy>("/organizations/security", { headers: authHeaders(token) })).data,
  });
}

/** The settings registry with effective values at the organization level, or a
 *  project's or contract's when its id is given. */
export function useSettings(token: string, organizationId: string, scope: { projectId?: string; contractId?: string } = {}) {
  return useQuery({
    queryKey: ["settings", organizationId, scope.projectId ?? null, scope.contractId ?? null],
    queryFn: async () => (await api.get<SettingView[]>("/settings", {
      headers: authHeaders(token), params: { project_id: scope.projectId, contract_id: scope.contractId },
    })).data,
  });
}

export function useMemberMfa(token: string, organizationId: string, enabled: boolean) {
  return useQuery({
    queryKey: ["member-mfa", organizationId],
    enabled,
    queryFn: async () => (await api.get<MemberMfa[]>("/organizations/security/members", { headers: authHeaders(token) })).data,
  });
}

/** The signed-in user's verified authenticator, from Supabase Auth (null when none). */
export function useMyAuthenticator(userId: string) {
  return useQuery({
    queryKey: ["mfa-factor", userId],
    queryFn: async () => {
      const { data, error } = await supabase!.auth.mfa.listFactors();
      if (error) throw error;
      return data.totp[0] ?? null;
    },
  });
}

export function useMyOrganizations(token: string) {
  return useQuery({
    queryKey: ["my-organizations"],
    queryFn: async () => (await api.get<MyOrganization[]>("/organizations", { headers: authHeaders(token) })).data,
  });
}

/** The organization's rules, or a project's (its overrides, else the organization's) when projectId is given. */
export function useApprovalRules(token: string, organizationId: string, projectId?: string) {
  return useQuery({
    queryKey: ["approval-rules", organizationId, projectId ?? null],
    queryFn: async () => (await api.get<ApprovalProcessRules[]>("/approvals/rules", {
      headers: authHeaders(token), params: { project_id: projectId },
    })).data,
  });
}

/** "inbox": waiting on me; "submitted": mine; "open" / "finished": everyone's (approvals.manage). */
export function useApprovalRequests(token: string, organizationId: string, list: "inbox" | "submitted" | "open" | "finished",
  enabled = true) {
  return useQuery({
    queryKey: ["approvals", organizationId, list],
    enabled,
    queryFn: async () => {
      const url = list === "inbox" || list === "submitted" ? `/approvals/${list}` : "/approvals/requests";
      const params = list === "open" || list === "finished" ? { status: list } : undefined;
      return (await api.get<ApprovalRequestRow[]>(url, { headers: authHeaders(token), params })).data;
    },
  });
}

export function useApprovalRequest(token: string, organizationId: string, id: string | null) {
  return useQuery({
    queryKey: ["approval", organizationId, id],
    enabled: !!id,
    queryFn: async () => (await api.get<ApprovalRequest>(`/approvals/requests/${id}`, { headers: authHeaders(token) })).data,
  });
}

export function useDelegations(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["delegations", organizationId],
    enabled,
    queryFn: async () => (await api.get<Delegation[]>("/approvals/delegations", { headers: authHeaders(token) })).data,
  });
}

export function useNotifications(token: string, organizationId: string, enabled: boolean) {
  return useQuery({
    queryKey: ["notifications", organizationId],
    enabled,
    queryFn: async () => (await api.get<AppNotification[]>("/notifications", { headers: authHeaders(token) })).data,
  });
}

/** Polled every 20 seconds, so new notifications show on the bell without a reload. */
export function useUnreadCount(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["notifications-unread", organizationId],
    refetchInterval: 20_000,
    queryFn: async () => (await api.get<{ count: number }>("/notifications/unread-count", { headers: authHeaders(token) })).data.count,
  });
}

export function useHolidays(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["holidays", organizationId],
    queryFn: async () => (await api.get<Holiday[]>("/organizations/holidays", { headers: authHeaders(token) })).data,
  });
}

export type ProjectFilters = { status?: ProjectStatus | ""; type?: string; archived?: boolean };

/** The projects the caller can see: their teams', or all with View all projects. */
export function useProjects(token: string, organizationId: string, filters: ProjectFilters = {}, enabled = true) {
  return useQuery({
    queryKey: ["projects", organizationId, filters.status || null, filters.type || null, !!filters.archived],
    enabled,
    queryFn: async () => (await api.get<ProjectRow[]>("/projects", {
      headers: authHeaders(token),
      params: { status: filters.status || undefined, type: filters.type || undefined, archived: filters.archived || undefined },
    })).data,
  });
}

export function useProject(token: string, organizationId: string, id: string | null) {
  return useQuery({
    queryKey: ["project", organizationId, id],
    enabled: !!id,
    queryFn: async () => (await api.get<ProjectDetail>(`/projects/${id}`, { headers: authHeaders(token) })).data,
  });
}

export function useProjectTypes(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["project-types", organizationId],
    enabled,
    queryFn: async () => (await api.get<ProjectType[]>("/projects/setup/types", { headers: authHeaders(token) })).data,
  });
}

export function useProjectRoles(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["project-roles", organizationId],
    enabled,
    queryFn: async () => (await api.get<ProjectRole[]>("/projects/setup/roles", { headers: authHeaders(token) })).data,
  });
}

export function useCostCodes(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["cost-codes", organizationId],
    enabled,
    queryFn: async () => (await api.get<CostCodeRow[]>("/cost-codes", { headers: authHeaders(token) })).data,
  });
}

export function useCostTypes(token: string, organizationId: string, enabled = true) {
  return useQuery({
    queryKey: ["cost-types", organizationId],
    enabled,
    queryFn: async () => (await api.get<CostTypeRow[]>("/cost-types", { headers: authHeaders(token) })).data,
  });
}

export function useProjectBudget(token: string, organizationId: string, projectId: string) {
  return useQuery({
    queryKey: ["project-budget", organizationId, projectId],
    queryFn: async () => (await api.get<BudgetDetail>(`/projects/${projectId}/budget`, { headers: authHeaders(token) })).data,
  });
}

export function useBudgetHealth(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["budget-health", organizationId],
    queryFn: async () => (await api.get<BudgetHealthRow[]>("/budget-health", { headers: authHeaders(token) })).data,
  });
}

export function useVendors(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["vendors", organizationId],
    queryFn: async () => (await api.get<VendorRow[]>("/vendors", { headers: authHeaders(token) })).data,
  });
}

export function useTrades(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["trades", organizationId],
    queryFn: async () => (await api.get<TradeRow[]>("/trades", { headers: authHeaders(token) })).data,
  });
}

export function useTaxCodes(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["tax-codes", organizationId],
    queryFn: async () => (await api.get<TaxCodeRow[]>("/tax-codes", { headers: authHeaders(token) })).data,
  });
}

export function useProjectTax(token: string, organizationId: string, projectId: string) {
  return useQuery({
    queryKey: ["project-tax", organizationId, projectId],
    queryFn: async () => (await api.get<ProjectTax>(`/projects/${projectId}/tax`, { headers: authHeaders(token) })).data,
  });
}

export function useProjectCostCodes(token: string, organizationId: string, projectId: string) {
  return useQuery({
    queryKey: ["project-cost-codes", organizationId, projectId],
    queryFn: async () => (await api.get<ProjectCostCodeRow[]>(`/projects/${projectId}/cost-codes`,
      { headers: authHeaders(token) })).data,
  });
}

export function useProjectWbs(token: string, organizationId: string, projectId: string) {
  return useQuery({
    queryKey: ["project-wbs", organizationId, projectId],
    queryFn: async () => (await api.get<WbsItemRow[]>(`/projects/${projectId}/wbs`, { headers: authHeaders(token) })).data,
  });
}
