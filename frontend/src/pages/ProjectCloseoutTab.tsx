import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type ProjectCloseout, type ProjectDetail } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Card, Detail, Field, Icon, Notice, Spinner, StatusChip } from "../components/ui";
import { confirmAction } from "../components/Confirm";

/** Task 10.3: close the project once every contract is closed or void; its final account is then locked. */

const day = (iso: string) => formatDate(`${iso.slice(0, 10)}T12:00:00`);
const today = () => {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};
const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;

const CHECK_TEXT: Record<string, (n: number) => string> = {
  contracts_closed: (n) => (n ? `${plural(n, "contract")} still open: close or void them on the Contracts tab` : "Every contract is closed or void"),
  approvals_finished: (n) => (n ? `${plural(n, "approval request")} on this project still in progress` : "No approval requests in progress"),
  bidding_finished: (n) => (n ? `${plural(n, "bid package")} still open for bids` : "No bid package open for bids"),
};

export function ProjectCloseoutTab({ project, organization, token, onClosed }: {
  project: ProjectDetail; organization: Organization; token: string; onClosed: () => void;
}) {
  const queryClient = useQueryClient();
  const key = ["project-closeout", organization.id, project.id];
  const query = useQuery({
    queryKey: key,
    queryFn: async () => (await api.get<ProjectCloseout>(`/projects/${project.id}/closeout`, { headers: authHeaders(token) })).data,
  });
  const [date, setDate] = useState(today());
  const [notes, setNotes] = useState("");
  const close = useMutation({
    mutationFn: async () => (await api.post<ProjectCloseout>(`/projects/${project.id}/close`,
      { completion_date: date, notes }, { headers: authHeaders(token) })).data,
    onSuccess: (data) => { queryClient.setQueryData(key, data); onClosed(); },
  });
  const money = (n: number) => formatMoney(n, organization.currency);

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading closeout…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const c = query.data;

  if (c.closed) {
    return (
      <div className="stack-lg">
        <Card title="Closed" description={`Closed ${c.closed_at ? day(c.closed_at) : ""}${c.closed_by ? ` by ${c.closed_by}` : ""}. The final account below is locked.`}>
          <dl className="details">
            <Detail label="Substantial completion" value={c.completion_date && day(c.completion_date)} />
            <Detail label="Notes" value={c.notes && <span className="pre-line">{c.notes}</span>} />
          </dl>
        </Card>
        <FinalAccount c={c} money={money} />
      </div>
    );
  }

  const blocked = (c.checks ?? []).some((x) => x.count > 0);
  const reason = !c.can_close ? "Only the project's managers can close it." : blocked ? "Finish the items marked above first." : null;
  const submit = async (e: FormEvent) => {
    e.preventDefault();
    if (await confirmAction(`Close ${project.name}?`, {
      detail: "Its final account is locked and the project becomes read-only. This can't be undone.", confirm: "Close project", danger: true,
    })) close.mutate();
  };
  return (
    <div className="stack-lg">
      <Card title="Close the project" description="Once everything is settled, record the substantial completion date and close the project.">
        <form className="stack" onSubmit={submit}>
          <ul className="checklist">
            {(c.checks ?? []).map((x) => (
              <li key={x.key} className={x.count === 0 ? "done" : ""}>
                <span className="check-circle">{x.count === 0 && <Icon name="check" size={12} />}</span>
                <div className="checklist-text"><span className="checklist-title">{CHECK_TEXT[x.key]?.(x.count) ?? x.key}</span></div>
              </li>
            ))}
          </ul>
          {c.can_close && (
            <>
              <div className="form-grid">
                <Field label="Substantial completion date" type="date" value={date} max={today()} required onChange={(e) => setDate(e.target.value)} />
              </div>
              <label className="field">
                <span className="field-label">Notes (optional)</span>
                <textarea className="input textarea" rows={3} maxLength={4000} value={notes} onChange={(e) => setNotes(e.target.value)}
                  placeholder="Handover details, anything left with the owner" />
              </label>
            </>
          )}
          {close.isError && <Notice>{getApiError(close.error)}</Notice>}
          <div className="btn-row">
            {c.can_close && (
              <button type="submit" className="btn btn-primary" disabled={!!reason || !date || close.isPending}>
                {close.isPending ? <><Spinner />Closing…</> : "Close project"}
              </button>
            )}
            {reason && <span className="field-hint">{reason}</span>}
          </div>
        </form>
      </Card>
      <FinalAccount c={c} money={money} draft />
    </div>
  );
}

function FinalAccount({ c, money, draft }: { c: ProjectCloseout; money: (n: number) => string; draft?: boolean }) {
  const t = c.totals;
  const diff = (n: number) => (n >= 0 ? money(n) : <span className="text-danger">−{money(-n)}</span>);
  return (
    <>
      <Card title={draft ? "Final account so far" : "Final account"} flush
        description={draft ? "What is locked when the project closes. Final cost is the approved invoices." : "Locked when the project closed."}>
        <div className="padded">
          <dl className="details">
            <Detail label="Original budget" value={money(t.original_budget)} />
            <Detail label="Final budget" value={money(t.final_budget)} />
            <Detail label="Final cost" value={money(t.final_cost)} />
            <Detail label="Paid" value={money(t.paid)} />
            <Detail label={t.variance >= 0 ? "Under budget" : "Over budget"} value={money(Math.abs(t.variance))} />
          </dl>
        </div>
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th>Budget line</th><th className="num">Original budget</th><th className="num">Final budget</th>
                <th className="num">Final cost</th><th className="num">Paid</th><th className="num">Under (over)</th></tr>
            </thead>
            <tbody>
              {c.lines.length === 0 && <tr><td colSpan={6} className="field-hint">No approved budget.</td></tr>}
              {c.lines.map((l, i) => (
                <tr key={i}>
                  <td>{l.label}</td>
                  <td className="num">{money(l.original_budget)}</td>
                  <td className="num">{money(l.final_budget)}</td>
                  <td className="num">{money(l.final_cost)}</td>
                  <td className="num">{money(l.paid)}</td>
                  <td className="num">{diff(l.variance)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </Card>
      <Card title="By vendor" flush description="Each signed contract: what it started at, what it ended at, and what was billed.">
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th>Vendor</th><th className="num">Original contract</th><th className="num">Final contract</th>
                <th className="num">Final cost</th><th>Result</th></tr>
            </thead>
            <tbody>
              {c.vendors.length === 0 && <tr><td colSpan={5} className="field-hint">No signed contracts.</td></tr>}
              {c.vendors.map((v) => (
                <tr key={v.contract}>
                  <td>{v.vendor}<span className="cell-sub">{v.contract} · {v.title}</span></td>
                  <td className="num">{money(v.original_amount)}</td>
                  <td className="num">{money(v.final_amount)}</td>
                  <td className="num">{money(v.final_cost)}</td>
                  <td>{v.over_original > 0
                    ? <StatusChip tone="red">{money(v.over_original)} over</StatusChip>
                    : <StatusChip tone="green">On budget</StatusChip>}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </Card>
    </>
  );
}
