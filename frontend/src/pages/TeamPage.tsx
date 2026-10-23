import { useMemo, useRef, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Invitation, type Organization, type OrganizationMember, type Role } from "../lib/api";
import { formatDate } from "../lib/format";
import { useMembers, usePendingInvitations, useRoles } from "../lib/queries";
import { Avatar, Card, EmptyState, Field, Icon, Notice, RoleBadge, SelectField, Spinner } from "../components/ui";

export function TeamPage({ organization, token, canInvite, canManageMembers }: {
  organization: Organization; token: string; canInvite: boolean; canManageMembers: boolean;
}) {
  const [created, setCreated] = useState<Invitation | null>(null);
  const roles = useRoles(token, organization.id).data ?? [];
  const roleNames = useMemo(() => new Map(roles.map((role) => [role.key, role.name])), [roles]);
  return (
    <div className="stack-lg">
      {canInvite
        ? <InviteCard organizationId={organization.id} token={token} roles={roles}
            myPermissions={organization.membership.permissions} created={created} onCreated={setCreated} />
        : <Notice tone="info">Inviting people needs the “Invite members” permission.</Notice>}
      <MembersCard organizationId={organization.id} token={token} currentUserId={organization.membership.user_id}
        canManage={canManageMembers} roles={roles} myPermissions={organization.membership.permissions} />
      {canInvite && (
        <InvitationsCard organizationId={organization.id} token={token} roleNames={roleNames}
          onRevoked={(id) => setCreated((current) => current?.id === id ? null : current)} />
      )}
    </div>
  );
}

function InviteCard({ organizationId, token, roles, myPermissions, created, onCreated }: {
  organizationId: string; token: string; roles: Role[]; myPermissions: string[];
  created: Invitation | null; onCreated: (invitation: Invitation) => void;
}) {
  const queryClient = useQueryClient();
  const [email, setEmail] = useState("");
  // Only roles the inviter could grant: nobody can give more access than they have.
  const grantable = roles.filter((r) => r.permissions.every((p) => myPermissions.includes(p)));
  const [chosen, setChosen] = useState("");
  const role = chosen || (grantable.find((r) => r.key === "project_manager") ?? grantable[0])?.key || "";
  const mutation = useMutation({
    mutationFn: async () => (await api.post<Invitation>("/invitations", { email, role }, { headers: authHeaders(token) })).data,
    onSuccess: (data) => {
      onCreated(data);
      setEmail("");
      queryClient.invalidateQueries({ queryKey: ["invitations", organizationId] });
    },
  });

  function submit(event: FormEvent) {
    event.preventDefault();
    mutation.mutate();
  }

  return (
    <Card title="Invite a member" description="Invitations are tied to the recipient’s email address and can be used once.">
      <form className="invite-form" onSubmit={submit}>
        <Field label="Email address" type="email" placeholder="teammate@company.com" value={email}
          onChange={(e) => setEmail(e.target.value)} required />
        <SelectField label="Role" value={role} onChange={(e) => setChosen(e.target.value)} disabled={!grantable.length}>
          {grantable.map((r) => <option key={r.key} value={r.key}>{r.name}</option>)}
        </SelectField>
        <button type="submit" className="btn btn-primary" disabled={mutation.isPending || !role}>
          {mutation.isPending ? <><Spinner />Sending…</> : "Create invitation"}
        </button>
      </form>
      {mutation.isError && <div className="mt"><Notice>{getApiError(mutation.error)}</Notice></div>}
      {created && <InviteLink invitation={created} />}
      <p className="footnote">
        <Icon name="info" size={14} />
        Email delivery isn’t connected yet. Copy the invitation link and send it to your teammate directly.
      </p>
    </Card>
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

function MembersCard({ organizationId, token, currentUserId, canManage, roles, myPermissions }: {
  organizationId: string; token: string; currentUserId: string; canManage: boolean; roles: Role[]; myPermissions: string[];
}) {
  const queryClient = useQueryClient();
  const query = useMembers(token, organizationId);
  const [confirmRemove, setConfirmRemove] = useState<string | null>(null);
  const permissionsOf = (key: string) => roles.find((r) => r.key === key)?.permissions ?? [];
  const holdsAll = (permissions: string[]) => permissions.every((p) => myPermissions.includes(p));
  // You can manage someone only if you hold every permission of their role (as the server checks).
  const manageable = (member: OrganizationMember) =>
    canManage && member.user_id !== currentUserId && holdsAll(permissionsOf(member.role));
  const grantable = roles.filter((r) => holdsAll(r.permissions));

  const refresh = () => {
    queryClient.invalidateQueries({ queryKey: ["members", organizationId] });
    queryClient.invalidateQueries({ queryKey: ["roles", organizationId] });
  };
  const changeRole = useMutation({
    mutationFn: async ({ userId, role }: { userId: string; role: string }) =>
      (await api.patch(`/organizations/members/${userId}`, { role }, { headers: authHeaders(token) })).data,
    onSuccess: refresh,
  });
  const remove = useMutation({
    mutationFn: async (userId: string) => { await api.delete(`/organizations/members/${userId}`, { headers: authHeaders(token) }); },
    onSuccess: () => { setConfirmRemove(null); refresh(); },
  });
  const error = changeRole.error ?? remove.error;

  return (
    <Card title={<>Members{query.isSuccess && <span className="count">{query.data.length}</span>}</>} flush>
      {error && <div className="padded"><Notice>{getApiError(error)}</Notice></div>}
      {query.isLoading && <div className="inline-loading padded"><Spinner />Loading members…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {query.isSuccess && query.data.length === 0 && <EmptyState title="No active members" />}
      {query.isSuccess && query.data.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th>Name</th><th>Role</th><th className="col-date">Joined</th>
                {canManage && <th className="col-action"><span className="sr-only">Actions</span></th>}</tr>
            </thead>
            <tbody>
              {query.data.map((member) => {
                const editable = manageable(member);
                const busy = (changeRole.isPending && changeRole.variables?.userId === member.user_id)
                  || (remove.isPending && remove.variables === member.user_id);
                return (
                  <tr key={member.user_id}>
                    <td>
                      <div className="person">
                        <Avatar name={member.full_name || member.email} size="sm" />
                        <div className="person-text">
                          <span className="cell-title">
                            {member.full_name}
                            {member.user_id === currentUserId && <span className="you">You</span>}
                          </span>
                          <span className="cell-meta">{member.email}</span>
                        </div>
                      </div>
                    </td>
                    <td>
                      {editable
                        ? <select className="input input-sm select role-select" aria-label={`Role of ${member.full_name}`}
                            value={member.role} disabled={busy}
                            onChange={(e) => changeRole.mutate({ userId: member.user_id, role: e.target.value })}>
                            {grantable.map((r) => <option key={r.key} value={r.key}>{r.name}</option>)}
                          </select>
                        : <RoleBadge role={member.role} name={member.role_name} />}
                    </td>
                    <td className="col-date cell-meta">{formatDate(member.joined_at)}</td>
                    {canManage && (
                      <td className="col-action">
                        {editable && (confirmRemove === member.user_id
                          ? <span className="confirm-pair">
                              <button type="button" className="btn btn-danger-ghost btn-sm" disabled={busy}
                                onClick={() => remove.mutate(member.user_id)}>{busy ? "Removing…" : "Confirm"}</button>
                              <button type="button" className="btn btn-ghost btn-sm" onClick={() => setConfirmRemove(null)}>Cancel</button>
                            </span>
                          : <button type="button" className="btn btn-danger-ghost btn-sm" disabled={busy}
                              onClick={() => setConfirmRemove(member.user_id)}>Remove</button>)}
                      </td>
                    )}
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}

function InvitationsCard({ organizationId, token, roleNames, onRevoked }: {
  organizationId: string; token: string; roleNames: Map<string, string>; onRevoked: (id: string) => void;
}) {
  const queryClient = useQueryClient();
  const query = usePendingInvitations(token, organizationId, true);
  const revoke = useMutation({
    mutationFn: async (invitationId: string) =>
      (await api.delete<{ id: string; status: string }>(`/invitations/${invitationId}`, { headers: authHeaders(token) })).data,
    onSuccess: (_data, invitationId) => {
      onRevoked(invitationId);
      queryClient.invalidateQueries({ queryKey: ["invitations", organizationId] });
    },
  });

  return (
    <Card title={<>Pending invitations{query.isSuccess && <span className="count">{query.data.length}</span>}</>} flush
      actions={
        <button type="button" className="btn btn-ghost btn-sm" onClick={() => query.refetch()} disabled={query.isFetching}>
          {query.isFetching ? "Refreshing…" : "Refresh"}
        </button>
      }>
      {revoke.isError && <div className="padded"><Notice>{getApiError(revoke.error)}</Notice></div>}
      {query.isLoading && <div className="inline-loading padded"><Spinner />Loading invitations…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {query.isSuccess && query.data.length === 0 && (
        <EmptyState title="No pending invitations" description="Invitations you create appear here until they’re accepted." />
      )}
      {query.isSuccess && query.data.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Email</th><th>Role</th><th className="col-date">Expires</th><th className="col-action"><span className="sr-only">Actions</span></th></tr></thead>
            <tbody>
              {query.data.map((item) => {
                const revoking = revoke.isPending && revoke.variables === item.id;
                return (
                  <tr key={item.id}>
                    <td><span className="cell-title">{item.email}</span></td>
                    <td><RoleBadge role={item.role} name={roleNames.get(item.role) ?? item.role} /></td>
                    <td className="col-date cell-meta">{formatDate(item.expires_at)}</td>
                    <td className="col-action">
                      <button type="button" className="btn btn-danger-ghost btn-sm" disabled={revoke.isPending}
                        onClick={() => revoke.mutate(item.id)}>
                        {revoking ? "Revoking…" : "Revoke"}
                      </button>
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}
