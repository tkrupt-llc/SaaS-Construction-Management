import { useMemo, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type MemberMfa, type Organization } from "../lib/api";
import { useMemberMfa, useSecurityPolicy } from "../lib/queries";
import { Avatar, PageHeader, StatusChip } from "../components/ui";
import { DataGrid, type GridColumn } from "../components/DataGrid";
import { SettingsForm, type SettingAdjust } from "../components/SettingsForm";

/** Registry modules shown on this page; other modules appear under Organization settings. */
export const SECURITY_MODULES = ["Security", "Vendor links"];

/** Organization-wide sign-in settings, generated from the settings registry
 *  (modules Security and Vendor links), and members' two-factor status. Shown
 *  only to roles with security.manage; each person's own two-factor setup is on
 *  the My account page. */
export function SecurityPage({ organization, token, userId, onOpenAccount }: {
  organization: Organization; token: string; userId: string; onOpenAccount: () => void;
}) {
  const policy = useSecurityPolicy(token, organization.id).data;
  // Turning MFA on requires the administrator's own sign-in to have used it.
  const adjust: SettingAdjust = (setting, draft) => {
    if (setting.key !== "security.require_mfa" || setting.value === true || policy?.mfa_verified !== false) return undefined;
    return {
      disabled: draft !== true,
      note: <>First turn on two-factor authentication for your own account and verify it, in{" "}
        <button type="button" className="link-btn" onClick={onOpenAccount}>My account</button>.</>,
    };
  };
  return (
    <>
      <PageHeader title="Security" description="Sign-in policy for everyone in your organization." />
      <div className="stack-lg">
        <SettingsForm organizationId={organization.id} token={token} modules={SECURITY_MODULES} adjust={adjust} />
        <MembersCard organizationId={organization.id} token={token} userId={userId} />
      </div>
    </>
  );
}

function MembersCard({ organizationId, token, userId }: { organizationId: string; token: string; userId: string }) {
  const queryClient = useQueryClient();
  const query = useMemberMfa(token, organizationId, true);
  const [confirmReset, setConfirmReset] = useState<string | null>(null);
  const reset = useMutation({
    mutationFn: async (memberId: string) => {
      await api.delete(`/organizations/members/${memberId}/mfa`, { headers: authHeaders(token) });
    },
    onSuccess: () => {
      setConfirmReset(null);
      queryClient.invalidateQueries({ queryKey: ["member-mfa", organizationId] });
    },
  });
  const members = query.data ?? [];
  const enabled = members.filter((member) => member.mfa_enabled).length;

  const columns = useMemo<GridColumn<MemberMfa>[]>(() => [
    {
      id: "name", header: "Name", value: (m) => m.full_name || m.email,
      cell: (m) => (
        <div className="person">
          <Avatar name={m.full_name || m.email} size="sm" />
          <div className="person-text">
            <span className="cell-title">{m.full_name || m.email}{m.user_id === userId && <span className="you">You</span>}</span>
            <span className="cell-meta">{m.email}</span>
          </div>
        </div>
      ),
    },
    {
      id: "mfa", header: "Two-factor", value: (m) => (m.mfa_enabled ? "On" : "Off"),
      cell: (m) => (m.mfa_enabled ? <StatusChip tone="green">On</StatusChip> : <StatusChip tone="amber">Off</StatusChip>),
    },
    {
      id: "actions", header: "", align: "right", width: "180px",
      cell: (m) => {
        if (!m.mfa_enabled || m.user_id === userId) return null;
        const busy = reset.isPending && reset.variables === m.user_id;
        return confirmReset === m.user_id
          ? <span className="confirm-pair">
              <button type="button" className="btn btn-danger-ghost btn-sm" disabled={busy} onClick={() => reset.mutate(m.user_id)}>
                {busy ? "Resetting…" : "Confirm"}
              </button>
              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setConfirmReset(null)}>Cancel</button>
            </span>
          : <button type="button" className="btn btn-danger-ghost btn-sm" disabled={reset.isPending} onClick={() => setConfirmReset(m.user_id)}>Reset</button>;
      },
    },
  ], [userId, confirmReset, reset]);

  return (
    <DataGrid title={<>Members{query.isSuccess && <span className="count">{enabled} of {members.length} protected</span>}</>}
      description="Reset two-factor authentication for a member who lost access to their authenticator app."
      data={members} columns={columns} getRowId={(m) => m.user_id} searchText={(m) => `${m.full_name} ${m.email}`}
      searchPlaceholder="Search name or email" itemLabel="members" exportName="member-two-factor"
      loading={query.isLoading} error={query.isError ? getApiError(query.error) : reset.isError ? getApiError(reset.error) : undefined}
      emptyTitle="No active members" initialSort={{ id: "name" }} />
  );
}
