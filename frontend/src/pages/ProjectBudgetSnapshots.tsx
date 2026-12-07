import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BudgetDetail, type BudgetLine, type ProjectDetail } from "../lib/api";
import { formatDateTime } from "../lib/format";
import { Card, EmptyState, Field, Icon, Notice, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

type Totals = NonNullable<BudgetDetail["totals"]>;
type Snapshot = { id: string; name: string; created_at: string; created_by_name: string; totals: Totals; lines?: BudgetLine[] };

const label = (l: BudgetLine) =>
  [`${l.cost_code} ${l.cost_code_name}`, l.phase_name, l.wbs_name, l.cost_type_name].filter(Boolean).join(" · ");

/** Task 7.8: named copies of the approved budget, compared with the budget today. */
export function ProjectBudgetSnapshots({ project, organizationId, token, canEdit, lines, totals, money }: {
  project: ProjectDetail; organizationId: string; token: string; canEdit: boolean; lines: BudgetLine[]; totals: Totals;
  money: (amount: number) => string;
}) {
  const queryClient = useQueryClient();
  const queryKey = ["budget-snapshots", organizationId, project.id];
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<Snapshot[]>(`/projects/${project.id}/budget/snapshots`, { headers: authHeaders(token) })).data,
  });
  const [name, setName] = useState("");
  const [adding, setAdding] = useState(false);
  const [open, setOpen] = useState<string | null>(null);
  const take = useMutation({
    mutationFn: async () => { await api.post(`/projects/${project.id}/budget/snapshots`, { name }, { headers: authHeaders(token) }); },
    onSuccess: () => { setName(""); setAdding(false); queryClient.invalidateQueries({ queryKey }); },
  });
  const rows = query.data ?? [];

  return (
    <Card flush title="Snapshots" description="Save the budget as it is now, for example before sending it to a lender, and compare it later."
      actions={canEdit && (
        <button type="button" className="btn btn-secondary" onClick={() => setAdding(true)}><Icon name="plus" size={16} />Save snapshot</button>
      )}>
      {adding && (
        <SidePanel open center onOpenChange={(next) => { if (!next) setAdding(false); }} title="Save snapshot"
          description="Save the budget as it is now, to compare later.">
        <form className="stack" onSubmit={(event: FormEvent) => { event.preventDefault(); take.mutate(); }}>
          <Field label="Snapshot name" value={name} maxLength={120} placeholder="e.g. Lender submission, March" autoFocus
            onChange={(e) => setName(e.target.value)} />
          <div className="btn-row">
            <button type="button" className="btn btn-ghost" onClick={() => setAdding(false)} disabled={take.isPending}>Cancel</button>
            <button type="submit" className="btn btn-primary" disabled={take.isPending || !name.trim()}>
              {take.isPending ? <><Spinner />Saving…</> : "Save"}
            </button>
          </div>
          {take.isError && <Notice>{getApiError(take.error)}</Notice>}
        </form>
        </SidePanel>
      )}
      {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {query.isSuccess && rows.length === 0 && <EmptyState title="No snapshots yet" description="Saved snapshots appear here." />}
      {rows.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Snapshot</th><th className="num">Budget then</th><th className="num">Budget now</th><th className="num">Difference</th></tr></thead>
            <tbody>
              {rows.map((s) => {
                const diff = totals.budget - s.totals.budget;
                return (
                  <tr key={s.id}>
                    <td>
                      <button type="button" className="row-link" onClick={() => setOpen(s.id)}>{s.name}</button>
                      <span className="cell-sub">{formatDateTime(s.created_at)} · {s.created_by_name}</span>
                    </td>
                    <td className="num">{money(s.totals.budget)}</td>
                    <td className="num">{money(totals.budget)}</td>
                    <td className={`num${diff < 0 ? " num-negative" : ""}`}>{diff === 0 ? "—" : `${diff > 0 ? "+" : ""}${money(diff)}`}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
      <ComparePanel key={open ?? "closed"} snapshotId={open} project={project} token={token} lines={lines} totals={totals}
        money={money} onClose={() => setOpen(null)} />
    </Card>
  );
}

function ComparePanel({ snapshotId, project, token, lines, totals, money, onClose }: {
  snapshotId: string | null; project: ProjectDetail; token: string; lines: BudgetLine[]; totals: Totals;
  money: (amount: number) => string; onClose: () => void;
}) {
  const query = useQuery({
    queryKey: ["budget-snapshot", snapshotId],
    enabled: !!snapshotId,
    queryFn: async () => (await api.get<Snapshot>(`/projects/${project.id}/budget/snapshots/${snapshotId}`, { headers: authHeaders(token) })).data,
  });
  const snap = query.data;
  const then = new Map((snap?.lines ?? []).map((l) => [l.id, l]));
  const now = new Map(lines.map((l) => [l.id, l]));
  const ids = [...new Set([...then.keys(), ...now.keys()])];
  const signed = (amount: number) => (amount === 0 ? "—" : `${amount > 0 ? "+" : ""}${money(amount)}`);

  return (
    <SidePanel wide open={!!snapshotId} onOpenChange={(next) => { if (!next) onClose(); }} title={snap ? `Compare: ${snap.name}` : "Compare"}
      description={snap ? `Saved ${formatDateTime(snap.created_at)} by ${snap.created_by_name}, compared with the budget now.` : undefined}
      footer={<button type="button" className="btn btn-ghost" onClick={onClose}>Close</button>}>
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {snap && (
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th>Cost code</th><th className="num">Budget then</th><th className="num">Budget now</th><th className="num">Change</th><th className="num">Forecast then</th><th className="num">Forecast now</th></tr>
            </thead>
            <tbody>
              {ids.map((id) => {
                const a = then.get(id);
                const b = now.get(id);
                const line = (b ?? a)!;
                return (
                  <tr key={id}>
                    <td>
                      {label(line)}
                      {!a && <> <StatusChip tone="blue">Added since</StatusChip></>}
                      {!b && <> <StatusChip tone="grey">Not in budget now</StatusChip></>}
                    </td>
                    <td className="num">{a ? money(a.revised_amount) : "—"}</td>
                    <td className="num">{b ? money(b.revised_amount) : "—"}</td>
                    <td className="num">{signed((b?.revised_amount ?? 0) - (a?.revised_amount ?? 0))}</td>
                    <td className="num">{a ? money(a.forecast_at_completion) : "—"}</td>
                    <td className="num">{b ? money(b.forecast_at_completion) : "—"}</td>
                  </tr>
                );
              })}
            </tbody>
            <tfoot>
              <tr className="budget-total">
                <td>Project total</td>
                <td className="num">{money(snap.totals.budget)}</td>
                <td className="num">{money(totals.budget)}</td>
                <td className="num">{signed(totals.budget - snap.totals.budget)}</td>
                <td className="num">{money(snap.totals.forecast)}</td>
                <td className="num">{money(totals.forecast)}</td>
              </tr>
            </tfoot>
          </table>
        </div>
      )}
    </SidePanel>
  );
}
