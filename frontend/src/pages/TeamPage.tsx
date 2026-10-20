import { useRef, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Invitation, type Organization } from "../lib/api";
import { formatDate } from "../lib/format";
import { useMembers, usePendingInvitations } from "../lib/queries";
import { Avatar, Card, EmptyState, Field, Icon, Notice, RoleBadge, SelectField, Spinner } from "../components/ui";

type Role = "project_manager" | "admin";

export function TeamPage({ organization, token, isAdmin }: { organization: Organization; token: string; isAdmin: boolean }) {
  const [created, setCreated] = useState<Invitation | null>(null);
  return (
    <div className="stack-lg">
      {isAdmin
        ? <InviteCard organizationId={organization.id} token={token} created={created} onCreated={setCreated} />
        : <Notice tone="info">Only organization admins can invite or remove people.</Notice>}
      <MembersCard organizationId={organization.id} token={token} currentUserId={organization.membership.user_id} />
      {isAdmin && (
        <InvitationsCard organizationId={organization.id} token={token}
          onRevoked={(id) => setCreated((current) => current?.id === id ? null : current)} />
      )}
    </div>
  );
}

function InviteCard({ organizationId, token, created, onCreated }: {
  organizationId: string; token: string; created: Invitation | null; onCreated: (invitation: Invitation) => void;
}) {
  const queryClient = useQueryClient();
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<Role>("project_manager");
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
        <SelectField label="Role" value={role} onChange={(e) => setRole(e.target.value as Role)}>
          <option value="project_manager">Project manager</option>
          <option value="admin">Admin</option>
        </SelectField>
        <button type="submit" className="btn btn-primary" disabled={mutation.isPending}>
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

function MembersCard({ organizationId, token, currentUserId }: { organizationId: string; token: string; currentUserId: string }) {
  const query = useMembers(token, organizationId);
  return (
    <Card title={<>Members{query.isSuccess && <span className="count">{query.data.length}</span>}</>} flush>
      {query.isLoading && <div className="inline-loading padded"><Spinner />Loading members…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {query.isSuccess && query.data.length === 0 && <EmptyState title="No active members" />}
      {query.isSuccess && query.data.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Name</th><th>Role</th><th className="col-date">Joined</th></tr></thead>
            <tbody>
              {query.data.map((member) => (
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
                  <td><RoleBadge role={member.role} /></td>
                  <td className="col-date cell-meta">{formatDate(member.joined_at)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}

function InvitationsCard({ organizationId, token, onRevoked }: { organizationId: string; token: string; onRevoked: (id: string) => void }) {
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
                    <td><RoleBadge role={item.role} /></td>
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
