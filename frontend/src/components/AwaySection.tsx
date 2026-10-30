import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization } from "../lib/api";
import { useDelegations, useMembers } from "../lib/queries";
import { formatDate } from "../lib/format";
import { Notice, Spinner, StatusChip } from "./ui";

/** Time away for one person: who approves for them, and when. Used on My account
 *  (yourself) and on a member's panel in Team (for those who manage approvals). */
export function AwaySection({ organization, token, userId, self, canViewMembers }: {
  organization: Organization; token: string; userId: string; self: boolean; canViewMembers: boolean;
}) {
  const queryClient = useQueryClient();
  const delegations = (useDelegations(token, organization.id).data ?? []).filter((d) => d.user_id === userId);
  const members = (useMembers(token, organization.id, canViewMembers).data ?? []).filter((m) => m.user_id !== userId);
  const [startsOn, setStartsOn] = useState("");
  const [endsOn, setEndsOn] = useState("");
  const [delegate, setDelegate] = useState("");

  const refresh = () => {
    queryClient.invalidateQueries({ queryKey: ["delegations", organization.id] });
    queryClient.invalidateQueries({ queryKey: ["approvals", organization.id] });
  };
  const create = useMutation({
    mutationFn: async () => (await api.post("/approvals/delegations", {
      user_id: self ? null : userId, delegate_user_id: delegate, starts_on: startsOn, ends_on: endsOn,
    }, { headers: authHeaders(token) })).data,
    onSuccess: () => { setStartsOn(""); setEndsOn(""); setDelegate(""); refresh(); },
  });
  const cancel = useMutation({
    mutationFn: async (id: string) => { await api.delete(`/approvals/delegations/${id}`, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });

  return (
    <div className="stack">
      {delegations.map((d) => (
        <div key={d.id} className="setting-row">
          <p className="setting-text">
            {d.active && <StatusChip tone="amber">Away now</StatusChip>}{" "}
            {formatDate(d.starts_on)} to {formatDate(d.ends_on)}: {d.delegate_name} approves {self ? "for you" : "for them"}.
          </p>
          <div className="setting-actions">
            <button type="button" className="btn btn-danger-ghost" disabled={cancel.isPending} onClick={() => cancel.mutate(d.id)}>
              Cancel
            </button>
          </div>
        </div>
      ))}
      {canViewMembers ? (
        <form className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); create.mutate(); }}>
          <fieldset className="chain-step-fields" disabled={create.isPending}>
            <label className="field">
              <span className="field-label">First day away</span>
              <input className="input" type="date" required value={startsOn} onChange={(e) => setStartsOn(e.target.value)} />
            </label>
            <label className="field">
              <span className="field-label">Last day away</span>
              <input className="input" type="date" required min={startsOn || undefined} value={endsOn}
                onChange={(e) => setEndsOn(e.target.value)} />
            </label>
            <label className="field">
              <span className="field-label">Approvals go to</span>
              <select className="input select" required value={delegate} onChange={(e) => setDelegate(e.target.value)}>
                <option value="" disabled>Choose a member</option>
                {members.map((m) => <option key={m.user_id} value={m.user_id}>{m.full_name || m.email}</option>)}
              </select>
            </label>
          </fieldset>
          {create.isError && <Notice>{getApiError(create.error)}</Notice>}
          <div className="decision-actions">
            <button type="submit" className="btn btn-secondary" disabled={create.isPending || !startsOn || !endsOn || !delegate}>
              {create.isPending ? <><Spinner />Saving…</> : "Set time away"}
            </button>
          </div>
        </form>
      ) : (
        <p className="form-note">Choosing who approves for you needs the View members permission. Ask an admin to set it up.</p>
      )}
      {cancel.isError && <Notice>{getApiError(cancel.error)}</Notice>}
    </div>
  );
}
