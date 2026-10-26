import { useEffect, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type SecurityPolicy } from "../lib/api";
import { useMemberMfa, useSecurityPolicy } from "../lib/queries";
import { Avatar, Badge, Card, EmptyState, Notice, SelectField, Spinner } from "../components/ui";

const SESSION_OPTIONS: { hours: number | null; label: string }[] = [
  { hours: null, label: "No limit" },
  { hours: 8, label: "8 hours" },
  { hours: 12, label: "12 hours" },
  { hours: 24, label: "1 day" },
  { hours: 72, label: "3 days" },
  { hours: 168, label: "7 days" },
  { hours: 336, label: "14 days" },
  { hours: 720, label: "30 days" },
];

/** Organization-wide sign-in settings. Shown only to roles with security.manage;
 *  each person's own two-factor setup is on the My account page. */
export function SecurityPage({ organization, token, userId, onOpenAccount }: {
  organization: Organization; token: string; userId: string; onOpenAccount: () => void;
}) {
  const policyQuery = useSecurityPolicy(token, organization.id);
  if (policyQuery.isLoading) return <div className="inline-loading"><Spinner />Loading…</div>;
  if (policyQuery.isError) return <Notice>{getApiError(policyQuery.error)}</Notice>;
  const policy = policyQuery.data!;
  return (
    <div className="stack-lg">
      <PolicyCard organizationId={organization.id} token={token} policy={policy} onOpenAccount={onOpenAccount} />
      <MembersCard organizationId={organization.id} token={token} userId={userId} />
    </div>
  );
}

function PolicyCard({ organizationId, token, policy, onOpenAccount }: {
  organizationId: string; token: string; policy: SecurityPolicy; onOpenAccount: () => void;
}) {
  const queryClient = useQueryClient();
  const [requireMfa, setRequireMfa] = useState(policy.require_mfa);
  const [hours, setHours] = useState(policy.session_max_hours);
  const [saved, setSaved] = useState(false);
  useEffect(() => {
    setRequireMfa(policy.require_mfa);
    setHours(policy.session_max_hours);
  }, [policy.require_mfa, policy.session_max_hours]);

  const mutation = useMutation({
    mutationFn: async () => (await api.put<SecurityPolicy>("/organizations/security",
      { require_mfa: requireMfa, session_max_hours: hours }, { headers: authHeaders(token) })).data,
    onSuccess: (data) => {
      queryClient.setQueryData(["security", organizationId], data);
      queryClient.invalidateQueries({ queryKey: ["organization"] });
      setSaved(true);
    },
  });

  const dirty = requireMfa !== policy.require_mfa || hours !== policy.session_max_hours;
  // Turning MFA on requires the administrator's own sign-in to have used it.
  const cannotRequire = !policy.require_mfa && !policy.mfa_verified;
  const options = SESSION_OPTIONS.some((option) => option.hours === policy.session_max_hours)
    ? SESSION_OPTIONS
    : [...SESSION_OPTIONS, { hours: policy.session_max_hours, label: `${policy.session_max_hours} hours` }];

  function submit(event: FormEvent) {
    event.preventDefault();
    setSaved(false);
    mutation.mutate();
  }

  return (
    <form onSubmit={submit}>
      <Card title="Sign-in policy" description="Applies to every member of this organization."
        footer={(
          <>
            <div className="card-footer-status">
              {mutation.isError && <span className="text-danger">{getApiError(mutation.error)}</span>}
              {saved && !dirty && <span className="text-success">Changes saved.</span>}
            </div>
            {dirty && (
              <button type="button" className="btn btn-ghost" disabled={mutation.isPending}
                onClick={() => { setRequireMfa(policy.require_mfa); setHours(policy.session_max_hours); }}>Discard</button>
            )}
            <button type="submit" className="btn btn-primary" disabled={!dirty || mutation.isPending}>
              {mutation.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        <fieldset className="stack" disabled={mutation.isPending}>
          <label className={`perm-item${cannotRequire ? " disabled" : ""}`}>
            <input type="checkbox" checked={requireMfa} disabled={cannotRequire}
              onChange={(e) => { setRequireMfa(e.target.checked); setSaved(false); }} />
            <span className="perm-text">
              <span className="perm-label">Require two-factor authentication</span>
              <span className="perm-description">
                {cannotRequire
                  ? <>First turn on two-factor authentication for your own account and verify it, in{" "}
                      <button type="button" className="link-btn" onClick={onOpenAccount}>My account</button>.</>
                  : "Members must enter a code from an authenticator app to use this organization. Anyone without one is asked to set it up at their next sign-in."}
              </span>
            </span>
          </label>
          <div className="form-grid">
            <SelectField label="Session length" value={hours === null ? "" : String(hours)}
              onChange={(e) => { setHours(e.target.value === "" ? null : Number(e.target.value)); setSaved(false); }}
              hint="How long a sign-in lasts before members must sign in again.">
              {options.map((option) => (
                <option key={option.label} value={option.hours === null ? "" : String(option.hours)}>{option.label}</option>
              ))}
            </SelectField>
          </div>
        </fieldset>
      </Card>
    </form>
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
  const enabled = query.data?.filter((member) => member.mfa_enabled).length ?? 0;

  return (
    <Card title={<>Members{query.isSuccess && <span className="count">{enabled} of {query.data.length} protected</span>}</>}
      description="Reset two-factor authentication for a member who lost access to their authenticator app." flush>
      {reset.isError && <div className="padded"><Notice>{getApiError(reset.error)}</Notice></div>}
      {query.isLoading && <div className="inline-loading padded"><Spinner />Loading members…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {query.isSuccess && query.data.length === 0 && <EmptyState title="No active members" />}
      {query.isSuccess && query.data.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th>Name</th><th>Two-factor</th><th className="col-action"><span className="sr-only">Actions</span></th></tr>
            </thead>
            <tbody>
              {query.data.map((member) => {
                const busy = reset.isPending && reset.variables === member.user_id;
                return (
                  <tr key={member.user_id}>
                    <td>
                      <div className="person">
                        <Avatar name={member.full_name || member.email} size="sm" />
                        <div className="person-text">
                          <span className="cell-title">
                            {member.full_name || member.email}
                            {member.user_id === userId && <span className="you">You</span>}
                          </span>
                          <span className="cell-meta">{member.email}</span>
                        </div>
                      </div>
                    </td>
                    <td>{member.mfa_enabled ? <Badge tone="success">On</Badge> : <Badge>Off</Badge>}</td>
                    <td className="col-action">
                      {member.mfa_enabled && member.user_id !== userId && (confirmReset === member.user_id
                        ? <span className="confirm-pair">
                            <button type="button" className="btn btn-danger-ghost btn-sm" disabled={busy}
                              onClick={() => reset.mutate(member.user_id)}>{busy ? "Resetting…" : "Confirm"}</button>
                            <button type="button" className="btn btn-ghost btn-sm" onClick={() => setConfirmReset(null)}>Cancel</button>
                          </span>
                        : <button type="button" className="btn btn-danger-ghost btn-sm" disabled={busy}
                            onClick={() => setConfirmReset(member.user_id)}>Reset</button>)}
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
