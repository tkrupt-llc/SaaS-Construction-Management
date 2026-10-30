import { useEffect, useMemo, useRef, useState, type FormEvent, type ReactNode } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type Invitation, type Organization, type OrganizationMember, type PendingInvitation, type Role,
} from "../lib/api";
import { formatDate } from "../lib/format";
import { useMembers, usePendingInvitations, useRoles } from "../lib/queries";
import { Avatar, Field, Icon, Notice, PageHeader, SelectField, Spinner, StatusChip } from "../components/ui";
import { DataGrid, type GridColumn } from "../components/DataGrid";
import { SidePanel } from "../components/SidePanel";
import { AwaySection } from "../components/AwaySection";
import type { Intent } from "./Workspace";

type Panel = { kind: "invite" } | { kind: "member"; id: string } | null;

export function TeamPage({ organization, token, canInvite, canManageMembers, canManageApprovals, intent, onIntentHandled }: {
  organization: Organization; token: string; canInvite: boolean; canManageMembers: boolean; canManageApprovals: boolean;
  intent: Intent | null; onIntentHandled: () => void;
}) {
  const roles = useRoles(token, organization.id).data ?? [];
  const membersQuery = useMembers(token, organization.id);
  const [panel, setPanel] = useState<Panel>(null);
  const myPermissions = organization.membership.permissions;

  // Opened from the command bar: a member's details, or the invite form.
  useEffect(() => {
    if (!intent) return;
    if (intent.kind === "invite" && canInvite) setPanel({ kind: "invite" });
    if (intent.kind === "member") setPanel({ kind: "member", id: intent.id });
    onIntentHandled();
  }, [intent, canInvite, onIntentHandled]);

  const member = panel?.kind === "member" ? membersQuery.data?.find((m) => m.user_id === panel.id) ?? null : null;

  return (
    <>
      <PageHeader title="Team" description={`People in ${organization.name}, their roles and pending invitations.`}
        actions={canInvite && (
          <button type="button" className="btn btn-primary" onClick={() => setPanel({ kind: "invite" })}>
            <Icon name="plus" size={16} />Invite member
          </button>
        )} />
      <div className="stack-lg">
        <MembersGrid members={membersQuery.data ?? []} loading={membersQuery.isLoading}
          error={membersQuery.isError ? getApiError(membersQuery.error) : undefined}
          currentUserId={organization.membership.user_id} selectedId={member?.user_id ?? null}
          onOpen={(id) => setPanel({ kind: "member", id })} />
        {canInvite && <InvitationsGrid organizationId={organization.id} token={token} roles={roles} />}
      </div>

      <InvitePanel open={panel?.kind === "invite"} onClose={() => setPanel(null)}
        organizationId={organization.id} token={token} roles={roles} myPermissions={myPermissions} />
      <MemberPanel member={member} onClose={() => setPanel(null)} organizationId={organization.id} token={token}
        roles={roles} myPermissions={myPermissions} canManage={canManageMembers}
        currentUserId={organization.membership.user_id}
        away={member && canManageApprovals && member.user_id !== organization.membership.user_id
          ? <AwaySection organization={organization} token={token} userId={member.user_id} self={false} canViewMembers />
          : null} />
    </>
  );
}

function MembersGrid({ members, loading, error, currentUserId, selectedId, onOpen }: {
  members: OrganizationMember[]; loading: boolean; error?: string; currentUserId: string;
  selectedId: string | null; onOpen: (id: string) => void;
}) {
  const [role, setRole] = useState("all");
  const roleNames = useMemo(() => [...new Set(members.map((m) => m.role_name))].sort(), [members]);
  const shown = role === "all" ? members : members.filter((m) => m.role_name === role);

  const columns = useMemo<GridColumn<OrganizationMember>[]>(() => [
    {
      id: "name", header: "Name", value: (m) => m.full_name || m.email,
      cell: (m) => (
        <div className="person">
          <Avatar name={m.full_name || m.email} size="sm" />
          <div className="person-text">
            <span className="cell-title">
              <button type="button" className="row-link" onClick={() => onOpen(m.user_id)}>{m.full_name || m.email}</button>
              {m.user_id === currentUserId && <span className="you">You</span>}
            </span>
            <span className="cell-meta">{m.email}</span>
          </div>
        </div>
      ),
    },
    { id: "role", header: "Role", value: (m) => m.role_name },
    { id: "status", header: "Status", value: () => "Active", cell: () => <StatusChip tone="green">Active</StatusChip>, sortable: false },
    { id: "joined", header: "Joined", value: (m) => m.joined_at, exportValue: (m) => formatDate(m.joined_at), cell: (m) => <span className="cell-meta">{formatDate(m.joined_at)}</span> },
  ], [currentUserId, onOpen]);

  return (
    <DataGrid title="Members" data={shown} columns={columns} getRowId={(m) => m.user_id}
      searchText={(m) => `${m.full_name} ${m.email} ${m.role_name}`} searchPlaceholder="Search name or email" itemLabel="members" exportName="members" loading={loading} error={error}
      emptyTitle="No active members" selectedId={selectedId} initialSort={{ id: "name" }}
      filters={roleNames.length > 1 && (
        <label className="grid-filter">
          <span>Role</span>
          <select className="input input-sm select" value={role} onChange={(e) => setRole(e.target.value)}>
            <option value="all">All roles</option>
            {roleNames.map((name) => <option key={name} value={name}>{name}</option>)}
          </select>
        </label>
      )} />
  );
}

function MemberPanel({ member, onClose, organizationId, token, roles, myPermissions, canManage, currentUserId, away }: {
  member: OrganizationMember | null; onClose: () => void; organizationId: string; token: string; roles: Role[];
  myPermissions: string[]; canManage: boolean; currentUserId: string;
  /** Their time away, for those who manage approvals. */
  away: ReactNode;
}) {
  const queryClient = useQueryClient();
  const [role, setRole] = useState("");
  const [confirmRemove, setConfirmRemove] = useState(false);
  useEffect(() => { setRole(member?.role ?? ""); setConfirmRemove(false); }, [member?.user_id, member?.role]);

  const holdsAll = (permissions: string[]) => permissions.every((p) => myPermissions.includes(p));
  const permissionsOf = (key: string) => roles.find((r) => r.key === key)?.permissions ?? [];
  // You can manage someone only if you hold every permission of their role (as the server checks).
  const manageable = !!member && canManage && member.user_id !== currentUserId && holdsAll(permissionsOf(member.role));
  const grantable = roles.filter((r) => holdsAll(r.permissions));

  const refresh = () => {
    queryClient.invalidateQueries({ queryKey: ["members", organizationId] });
    queryClient.invalidateQueries({ queryKey: ["roles", organizationId] });
  };
  const save = useMutation({
    mutationFn: async () => (await api.patch(`/organizations/members/${member!.user_id}`, { role }, { headers: authHeaders(token) })).data,
    onSuccess: refresh,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/organizations/members/${member!.user_id}`, { headers: authHeaders(token) }); },
    onSuccess: () => { refresh(); onClose(); },
  });
  const busy = save.isPending || remove.isPending;
  const error = save.error ?? remove.error;

  return (
    <SidePanel open={!!member} onOpenChange={(open) => { if (!open) { save.reset(); remove.reset(); onClose(); } }}
      title={member?.full_name || member?.email || "Member"} description={member?.email}
      footer={manageable && (
        <>
          {confirmRemove
            ? <button type="button" className="btn btn-danger-ghost" disabled={busy} onClick={() => remove.mutate()}>
                {remove.isPending ? "Removing…" : "Confirm removal"}
              </button>
            : <button type="button" className="btn btn-danger-ghost" disabled={busy} onClick={() => setConfirmRemove(true)}>Remove from organization</button>}
          <span className="grid-spacer" />
          <button type="submit" form="member-form" className="btn btn-primary" disabled={busy || role === member?.role}>
            {save.isPending ? <><Spinner />Saving…</> : "Save"}
          </button>
        </>
      )}>
      {member && (
        <form id="member-form" className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
          <div className="panel-chips"><StatusChip tone="green">Active</StatusChip></div>
          <dl className="details">
            <div className="details-row"><dt>Email</dt><dd>{member.email}</dd></div>
            <div className="details-row"><dt>Role</dt><dd>{member.role_name}</dd></div>
            <div className="details-row"><dt>Joined</dt><dd>{formatDate(member.joined_at)}</dd></div>
          </dl>
          {manageable && (
            <SelectField label="Change role" value={role} onChange={(e) => setRole(e.target.value)} disabled={busy}>
              {grantable.map((r) => <option key={r.key} value={r.key}>{r.name}</option>)}
            </SelectField>
          )}
          {save.isSuccess && role === member.role && <Notice tone="success">Role updated.</Notice>}
          {error && <Notice>{getApiError(error)}</Notice>}
        </form>
      )}
      {member && away && (
        <div>
          <h3 className="panel-section-title">Time away</h3>
          {away}
        </div>
      )}
    </SidePanel>
  );
}

function InvitePanel({ open, onClose, organizationId, token, roles, myPermissions }: {
  open: boolean; onClose: () => void; organizationId: string; token: string; roles: Role[]; myPermissions: string[];
}) {
  const queryClient = useQueryClient();
  const [email, setEmail] = useState("");
  const [chosen, setChosen] = useState("");
  // Only roles the inviter could grant: nobody can give more access than they have.
  const grantable = roles.filter((r) => r.permissions.every((p) => myPermissions.includes(p)));
  const role = chosen || (grantable.find((r) => r.key === "project_manager") ?? grantable[0])?.key || "";
  const mutation = useMutation({
    mutationFn: async () => (await api.post<Invitation>("/invitations", { email, role }, { headers: authHeaders(token) })).data,
    onSuccess: () => {
      setEmail("");
      queryClient.invalidateQueries({ queryKey: ["invitations", organizationId] });
    },
  });
  const created = mutation.data;

  function close() {
    mutation.reset();
    setEmail("");
    setChosen("");
    onClose();
  }

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) close(); }} title="Invite a member"
      description="The invitation is tied to the recipient’s email address and can be used once."
      footer={created
        ? <>
            <button type="button" className="btn btn-ghost" onClick={() => mutation.reset()}>Invite another</button>
            <button type="button" className="btn btn-primary" onClick={close}>Done</button>
          </>
        : <>
            <button type="button" className="btn btn-ghost" onClick={close} disabled={mutation.isPending}>Cancel</button>
            <button type="submit" form="invite-form" className="btn btn-primary" disabled={mutation.isPending || !role || !email}>
              {mutation.isPending ? <><Spinner />Sending…</> : "Create invitation"}
            </button>
          </>}>
      {created
        ? <InviteLink invitation={created} />
        : <form id="invite-form" className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); mutation.mutate(); }}>
            <Field label="Email address" type="email" placeholder="teammate@company.com" value={email}
              onChange={(e) => setEmail(e.target.value)} required autoFocus />
            <SelectField label="Role" value={role} onChange={(e) => setChosen(e.target.value)} disabled={!grantable.length}>
              {grantable.map((r) => <option key={r.key} value={r.key}>{r.name}</option>)}
            </SelectField>
            {mutation.isError && <Notice>{getApiError(mutation.error)}</Notice>}
            <p className="footnote">
              <Icon name="info" size={14} />
              Email delivery isn’t connected yet. After creating the invitation, copy its link and send it to your teammate.
            </p>
          </form>}
    </SidePanel>
  );
}

function InviteLink({ invitation }: { invitation: Invitation }) {
  const [copied, setCopied] = useState(false);
  const inputRef = useRef<HTMLInputElement>(null);
  const link = `${location.origin}/?invite=${encodeURIComponent(invitation.token)}`;

  async function copy() {
    try {
      await navigator.clipboard.writeText(link);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 1800);
    } catch {
      inputRef.current?.select();
    }
  }

  return (
    <div className="invite-link">
      <div className="invite-link-heading">
        <Icon name="check" />
        <span>Invitation created for <strong>{invitation.email}</strong>. It expires {formatDate(invitation.expires_at)}.</span>
      </div>
      <div className="copy-field">
        <input ref={inputRef} className="input mono" value={link} readOnly aria-label="Invitation link" onFocus={(e) => e.target.select()} />
        <button type="button" className="btn btn-secondary" onClick={copy}>
          <Icon name={copied ? "check" : "copy"} />{copied ? "Copied" : "Copy link"}
        </button>
      </div>
    </div>
  );
}

// An invitation counts as expiring soon in its last two days.
const EXPIRING_MS = 2 * 24 * 60 * 60 * 1000;

function InvitationsGrid({ organizationId, token, roles }: { organizationId: string; token: string; roles: Role[] }) {
  const queryClient = useQueryClient();
  const query = usePendingInvitations(token, organizationId, true);
  const [confirmRevoke, setConfirmRevoke] = useState<string | null>(null);
  const roleNames = useMemo(() => new Map(roles.map((r) => [r.key, r.name])), [roles]);
  const revoke = useMutation({
    mutationFn: async (invitationId: string) =>
      (await api.delete(`/invitations/${invitationId}`, { headers: authHeaders(token) })).data,
    onSuccess: () => {
      setConfirmRevoke(null);
      queryClient.invalidateQueries({ queryKey: ["invitations", organizationId] });
    },
  });

  const columns = useMemo<GridColumn<PendingInvitation>[]>(() => [
    { id: "email", header: "Email", value: (i) => i.email, cell: (i) => <span className="cell-title">{i.email}</span> },
    { id: "role", header: "Role", value: (i) => roleNames.get(i.role) ?? i.role },
    {
      id: "status", header: "Status", sortable: false,
      value: (i) => (new Date(i.expires_at).getTime() - Date.now() < EXPIRING_MS ? "Expires soon" : "Pending"),
      cell: (i) => (new Date(i.expires_at).getTime() - Date.now() < EXPIRING_MS
        ? <StatusChip tone="amber">Expires soon</StatusChip>
        : <StatusChip tone="blue">Pending</StatusChip>),
    },
    { id: "expires", header: "Expires", value: (i) => i.expires_at, exportValue: (i) => formatDate(i.expires_at), cell: (i) => <span className="cell-meta">{formatDate(i.expires_at)}</span> },
    {
      id: "actions", header: "", align: "right", width: "180px",
      cell: (i) => {
        const busy = revoke.isPending && revoke.variables === i.id;
        return confirmRevoke === i.id
          ? <span className="confirm-pair">
              <button type="button" className="btn btn-danger-ghost btn-sm" disabled={busy} onClick={() => revoke.mutate(i.id)}>
                {busy ? "Revoking…" : "Confirm"}
              </button>
              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setConfirmRevoke(null)}>Cancel</button>
            </span>
          : <button type="button" className="btn btn-danger-ghost btn-sm" disabled={revoke.isPending} onClick={() => setConfirmRevoke(i.id)}>Revoke</button>;
      },
    },
  ], [roleNames, confirmRevoke, revoke]);

  return (
    <DataGrid title="Pending invitations" data={query.data ?? []} columns={columns} getRowId={(i) => i.id}
      searchPlaceholder="Search email" itemLabel="invitations" exportName="invitations" loading={query.isLoading}
      error={query.isError ? getApiError(query.error) : revoke.isError ? getApiError(revoke.error) : undefined}
      emptyTitle="No pending invitations" emptyDescription="Invitations you create appear here until they’re accepted."
      initialSort={{ id: "expires" }} />
  );
}
