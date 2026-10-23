import { useQuery } from "@tanstack/react-query";
import {
  api, authHeaders,
  type MyOrganization, type OrganizationMember, type PendingInvitation, type Permission, type Role,
} from "./api";

// Organization-scoped data is keyed by organization id, so switching the
// active organization never shows another organization's cached rows.

export function useMembers(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["members", organizationId],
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

export function useRoles(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["roles", organizationId],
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

export function useMyOrganizations(token: string) {
  return useQuery({
    queryKey: ["my-organizations"],
    queryFn: async () => (await api.get<MyOrganization[]>("/organizations", { headers: authHeaders(token) })).data,
  });
}
