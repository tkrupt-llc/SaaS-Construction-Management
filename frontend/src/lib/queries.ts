import { useQuery } from "@tanstack/react-query";
import {
  api, authHeaders,
  type MyOrganization, type NumberingFormat, type OrganizationMember, type PendingInvitation,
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

export function useNumbering(token: string, organizationId: string) {
  return useQuery({
    queryKey: ["numbering", organizationId],
    queryFn: async () => (await api.get<NumberingFormat[]>("/organizations/numbering", { headers: authHeaders(token) })).data,
  });
}

export function useMyOrganizations(token: string) {
  return useQuery({
    queryKey: ["my-organizations"],
    queryFn: async () => (await api.get<MyOrganization[]>("/organizations", { headers: authHeaders(token) })).data,
  });
}
