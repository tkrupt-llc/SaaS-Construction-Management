import { useMemo, useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BudgetDetail, type BudgetLine, type Organization, type ProjectDetail } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { useCostTypes, useProjectBudget, useProjectCostCodes, useProjectWbs } from "../lib/queries";
import { Card, Detail, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { ProjectBudgetChanges } from "./ProjectBudgetChanges";
import { ProjectBudgetLedger } from "./ProjectBudgetLedger";
import { ProjectBudgetPackages } from "./ProjectBudgetPackages";
import { ProjectBudgetSnapshots } from "./ProjectBudgetSnapshots";

type Panel = { kind: "add" } | { kind: "line"; id: string } | null;
type Mutate = (detail?: BudgetDetail) => void;

/** Task 7.5: the project's budget. Editors build a draft and submit it for approval;
 *  the team sees it once approved. */
export function ProjectBudgetTab({ project, organization, token }: {
  project: ProjectDetail; organization: Organization; token: string;
}) {
  const queryClient = useQueryClient();
  const query = useProjectBudget(token, organization.id, project.id);
  const [panel, setPanel] = useState<Panel>(null);
  const refresh: Mutate = () => {
    queryClient.invalidateQueries({ queryKey: ["project-budget", organization.id, project.id] });
    queryClient.invalidateQueries({ queryKey: ["budget-health", organization.id] });
  };
  const start = useMutation({
    mutationFn: async () => { await api.post(`/projects/${project.id}/budget`, null, { headers: authHeaders(token) }); },
    onSuccess: () => refresh(),
  });
  const submit = useMutation({
    mutationFn: async () => { await api.post(`/projects/${project.id}/budget/submit`, null, { headers: authHeaders(token) }); },
    onSuccess: () => refresh(),
  });

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading budget…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const { budget, lines, totals, can_edit: canEdit } = query.data;

  if (!budget || !totals) {
    return (
      <Card flush>
        <div className="padded stack">
          <EmptyState title={canEdit ? "No budget yet" : "No budget published yet"}
            description={canEdit ? "Start a budget from your cost codes, then submit it for approval."
              : "The budget appears here once it's approved."} />
          {canEdit && (
            <div className="center-row">
              <button type="button" className="btn btn-primary" disabled={start.isPending} onClick={() => start.mutate()}>
                {start.isPending ? <><Spinner />Starting…</> : "Start budget"}
              </button>
            </div>
          )}
          {start.isError && <Notice>{getApiError(start.error)}</Notice>}
        </div>
      </Card>
    );
  }

  const editable = canEdit && budget.status === "draft" && !budget.in_review;
  const money = (amount: number) => formatMoney(amount, budget.currency ?? organization.currency);
  const line = panel?.kind === "line" ? lines.find((l) => l.id === panel.id) ?? null : null;
  const chip = budget.status === "approved" ? <StatusChip tone="green">Approved</StatusChip>
    : budget.in_review ? <StatusChip tone="amber">In review</StatusChip> : <StatusChip tone="grey">Draft</StatusChip>;

  return (
    <div className="stack-lg">
      <Card flush title={<span className="cell-title">Budget {chip}</span>}
        description={budget.in_review ? "Waiting for approval. It can't be changed until a decision is made."
          : budget.status === "approved"
            ? `Approved and published to the project team.${lines.some((l) => l.is_contingency) ? ` Contingency left: ${money(totals.contingency_left)}.` : ""}`
            : "Only people who can edit this project see the draft."}
        actions={(editable || (canEdit && budget.status === "approved")) && (
          <span className="btn-row">
            <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "add" })}>
              <Icon name="plus" size={16} />Add lines
            </button>
            {editable && (
              <button type="button" className="btn btn-primary" disabled={submit.isPending || totals.budget <= 0}
                title={totals.budget <= 0 ? "Add at least one line with an amount first" : undefined}
                onClick={() => submit.mutate()}>
                {submit.isPending ? <><Spinner />Submitting…</> : "Submit for approval"}
              </button>
            )}
            {editable && totals.budget <= 0 && <span className="field-hint">Add amounts to submit</span>}
          </span>
        )}>
        {submit.isError && <div className="padded"><Notice>{getApiError(submit.error)}</Notice></div>}
        {lines.length === 0
          ? <EmptyState title="No lines yet" description="Add lines from your cost codes. Phase, work breakdown and cost type are optional." />
          : <BudgetTable lines={lines} totals={totals} money={money} open={(id) => setPanel({ kind: "line", id })} />}
      </Card>
      {budget.status === "approved" && (
        <ProjectBudgetPackages project={project} organizationId={organization.id} token={token} money={money}
          version={lines.map((l) => `${l.id}:${l.revised_amount}:${l.committed_cost}`).join()} />
      )}
      {budget.status === "approved" && (
        <ProjectBudgetChanges project={project} organizationId={organization.id} token={token} lines={lines} canEdit={canEdit}
          money={money} onChanged={refresh} />
      )}
      {budget.status === "approved" && (
        <ProjectBudgetLedger project={project} organizationId={organization.id} token={token} money={money}
          version={lines.map((l) => `${l.id}:${l.revised_amount}`).join()} />
      )}
      {budget.status === "approved" && (
        <ProjectBudgetSnapshots project={project} organizationId={organization.id} token={token} canEdit={canEdit}
          lines={lines} totals={totals} money={money} />
      )}
      <AddLinesPanel key={panel?.kind === "add" ? "add-open" : "add"} open={panel?.kind === "add"} project={project}
        organizationId={organization.id} token={token} existing={lines} zeroOnly={budget.status === "approved"}
        onClose={() => setPanel(null)} onSaved={refresh} />
      <LinePanel key={line?.id ?? "line"} open={!!line} line={line} editable={editable} canForecast={canEdit && budget.status === "approved"} canEdit={canEdit && !budget.in_review}
        money={money} project={project} organizationId={organization.id} token={token} onClose={() => setPanel(null)} onSaved={refresh} />
    </div>
  );
}

const sum = (rows: BudgetLine[], pick: (l: BudgetLine) => number) => rows.reduce((total, l) => total + pick(l), 0);

function BudgetTable({ lines, totals, money, open }: {
  lines: BudgetLine[]; totals: NonNullable<BudgetDetail["totals"]>; money: (amount: number) => string; open: (id: string) => void;
}) {
  const groups = useMemo(() => {
    const found = new Map<string, { name: string; rows: BudgetLine[] }>();
    for (const l of lines) {
      const group = found.get(l.top_code) ?? { name: l.top_name, rows: [] };
      group.rows.push(l);
      found.set(l.top_code, group);
    }
    return [...found.entries()];
  }, [lines]);
  const cells = (budget: number, committed: number, approved: number, paid: number, forecast: number, remaining: number, variance: number) => (
    <>
      <td className="num">{money(budget)}</td>
      <td className="num">{money(committed)}</td>
      <td className="num">{money(approved)}</td>
      <td className="num">{money(paid)}</td>
      <td className="num">{money(forecast)}</td>
      <td className="num">{money(remaining)}</td>
      <td className={`num${variance < 0 ? " num-negative" : ""}`}>{money(variance)}</td>
    </>
  );
  const row = (rows: BudgetLine[]) => cells(sum(rows, (l) => l.revised_amount), sum(rows, (l) => l.committed_cost),
    sum(rows, (l) => l.approved_cost), sum(rows, (l) => l.paid_cost), sum(rows, (l) => l.forecast_at_completion), sum(rows, (l) => l.uncommitted_budget),
    sum(rows, (l) => l.forecast_variance));

  return (
    <div className="table-wrap">
      <table className="table budget-table">
        <thead>
          <tr>
            <th>Cost code</th><th className="num">Budget</th><th className="num">Committed</th>
            <th className="num" title="Approved vendor invoices, before retention and tax">Approved</th><th className="num">Paid</th>
            <th className="num">Forecast</th><th className="num">Remaining</th><th className="num">Variance</th>
          </tr>
        </thead>
        <tbody>
          {groups.map(([code, group]) => (
            <GroupRows key={code} code={code} name={group.name} rows={group.rows} subtotal={row(group.rows)} line={(l) => row([l])} open={open} />
          ))}
        </tbody>
        <tfoot>
          <tr className="budget-total">
            <td>Project total</td>
            {cells(totals.budget, totals.committed, totals.approved, totals.paid, totals.forecast, totals.remaining, totals.variance)}
          </tr>
        </tfoot>
      </table>
    </div>
  );
}

function GroupRows({ code, name, rows, subtotal, line, open }: {
  code: string; name: string; rows: BudgetLine[]; subtotal: React.ReactNode; line: (l: BudgetLine) => React.ReactNode; open: (id: string) => void;
}) {
  return (
    <>
      <tr className="budget-group"><td><span className="code-num">{code}</span> {name}</td>{subtotal}</tr>
      {rows.map((l) => {
        const detail = [l.phase_name, l.wbs_name, l.cost_type_name].filter(Boolean).join(" · ");
        return (
          <tr key={l.id}>
            <td className="budget-line">
              <button type="button" className="row-link" onClick={() => open(l.id)}>
                <span className="code-num">{l.cost_code}</span> {l.cost_code_name}
              </button>
              {(detail || l.description) && <span className="cell-sub">{[detail, l.description].filter(Boolean).join(" — ")}</span>}
            </td>
            {line(l)}
          </tr>
        );
      })}
    </>
  );
}

type Detailed = { phase: string; wbs: string; type: string };

function DetailFields({ project, organizationId, token, value, onChange }: {
  project: ProjectDetail; organizationId: string; token: string; value: Detailed; onChange: (next: Detailed) => void;
}) {
  const wbs = useProjectWbs(token, organizationId, project.id);
  const types = useCostTypes(token, organizationId);
  return (
    <div className="form-grid">
      <SelectField label="Phase (optional)" value={value.phase} onChange={(e) => onChange({ ...value, phase: e.target.value })}>
        <option value="">None</option>
        {project.phases.map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
      </SelectField>
      <SelectField label="Work breakdown (optional)" value={value.wbs} onChange={(e) => onChange({ ...value, wbs: e.target.value })}>
        <option value="">None</option>
        {(wbs.data ?? []).filter((w) => w.is_active || w.id === value.wbs).map((w) => (
          <option key={w.id} value={w.id}>{"  ".repeat(w.level - 1)}{w.name}</option>
        ))}
      </SelectField>
      <SelectField label="Cost type (optional)" value={value.type} onChange={(e) => onChange({ ...value, type: e.target.value })}>
        <option value="">None</option>
        {(types.data ?? []).filter((t) => t.is_active || t.id === value.type).map((t) => <option key={t.id} value={t.id}>{t.name}</option>)}
      </SelectField>
    </div>
  );
}

/** On an approved budget (zeroOnly), new lines start at zero and a change request funds them. */
function AddLinesPanel({ open, project, organizationId, token, existing, zeroOnly, onClose, onSaved }: {
  open: boolean; project: ProjectDetail; organizationId: string; token: string; existing: BudgetLine[]; zeroOnly: boolean;
  onClose: () => void; onSaved: Mutate;
}) {
  const codes = useProjectCostCodes(token, organizationId, project.id);
  const [amounts, setAmounts] = useState<Record<string, string>>({});
  const [detail, setDetail] = useState<Detailed>({ phase: "", wbs: "", type: "" });
  const [search, setSearch] = useState("");
  const usable = (codes.data ?? []).filter((c) => c.is_active && !c.hidden);
  const shown = usable.filter((c) => `${c.code} ${c.name}`.toLowerCase().includes(search.trim().toLowerCase()));
  const chosen = Object.entries(amounts).filter(([, amount]) => amount !== "");
  const save = useMutation({
    mutationFn: async () => {
      await api.post(`/projects/${project.id}/budget/lines`, {
        lines: chosen.map(([id, amount]) => ({
          cost_code_id: id, original_amount: Number(amount), phase_id: detail.phase || null,
          wbs_item_id: detail.wbs || null, cost_type_id: detail.type || null,
        })),
      }, { headers: authHeaders(token) });
    },
    onSuccess: () => { onSaved(); onClose(); },
  });

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title="Add budget lines"
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={save.isPending}>Cancel</button>
          <button type="submit" form="budget-lines-form" className="btn btn-primary" disabled={save.isPending || chosen.length === 0}>
            {save.isPending ? <><Spinner />Adding…</> : chosen.length === 1 ? "Add 1 line" : `Add ${chosen.length} lines`}
          </button>
        </>
      )}>
      <form id="budget-lines-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={save.isPending}>
          <p className="field-hint">
            {zeroOnly
              ? "The budget is approved, so new lines start at zero. Tick the codes you need, then use Request a change to fund them. The options below apply to all of them."
              : "Enter an amount for each code you want. The options below apply to all of them."}
          </p>
          <DetailFields project={project} organizationId={organizationId} token={token} value={detail} onChange={setDetail} />
          <Field label="Find a code" value={search} onChange={(e) => setSearch(e.target.value)} placeholder="Search codes" />
          {codes.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
          {codes.isError && <Notice>{getApiError(codes.error)}</Notice>}
          <ul className="budget-pick">
            {shown.map((c) => (
              <li key={c.id} style={{ paddingLeft: (c.level - 1) * 16 }}>
                <span className="budget-pick-name">
                  <span className="code-num">{c.code}</span> {c.name}
                  {existing.some((l) => l.cost_code_id === c.id) && <span className="cell-sub">Already has a line</span>}
                </span>
                {zeroOnly
                  ? <input type="checkbox" aria-label={`Add ${c.code} ${c.name}`} checked={amounts[c.id] === "0"}
                      onChange={(e) => setAmounts({ ...amounts, [c.id]: e.target.checked ? "0" : "" })} />
                  : <input className="input budget-pick-amount" type="number" inputMode="decimal" min={0} step={0.01}
                      aria-label={`Amount for ${c.code} ${c.name}`} placeholder="0.00" value={amounts[c.id] ?? ""}
                      onChange={(e) => setAmounts({ ...amounts, [c.id]: e.target.value })} />}
              </li>
            ))}
          </ul>
          {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

type HistoryEntry = {
  kind: "original" | "added" | "transfer" | "contingency" | "funding" | "change_order" | "correction" | "forecast";
  at: string; amount: number | null; previous?: number | null; by: string | null; approved_by?: string | null; note: string | null;
};

const HISTORY_LABEL: Record<HistoryEntry["kind"], string> = {
  original: "Original budget", added: "Line added", transfer: "Moved between lines", contingency: "From contingency",
  funding: "Additional funding", change_order: "Change order", correction: "Correction", forecast: "Forecast entry",
};

/** Task 7.8: the line's history, oldest first. */
function LineHistory({ line, project, token, money }: {
  line: BudgetLine; project: ProjectDetail; token: string; money: (amount: number) => string;
}) {
  const query = useQuery({
    queryKey: ["budget-line-history", line.id, line.adjustments_total, line.forecast_updated_at],
    queryFn: async () => (await api.get<HistoryEntry[]>(`/projects/${project.id}/budget/lines/${line.id}/history`,
      { headers: authHeaders(token) })).data,
  });
  const signed = (amount: number) => (amount > 0 ? `+${money(amount)}` : money(amount));
  return (
    <div className="stack-sm">
      <h3>History</h3>
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      <ol className="line-history">
        {query.data?.map((h, i) => (
          <li key={i}>
            <span className="cell-title">
              {HISTORY_LABEL[h.kind] ?? h.kind}
              <span className="line-history-amount">
                {h.amount === null ? "Automatic"
                  : h.kind === "forecast" || h.kind === "original" || h.kind === "added" ? money(h.amount) : signed(h.amount)}
              </span>
            </span>
            {h.note && <span className="cell-sub">{h.note}</span>}
            <span className="cell-sub">
              {formatDate(h.at)}{h.by ? ` · ${h.by}` : ""}{h.approved_by ? ` · approved by ${h.approved_by}` : ""}
            </span>
          </li>
        ))}
      </ol>
    </div>
  );
}

/** Task 7.6: the expected remaining cost on a line of an approved budget. */
function ForecastForm({ line, money, project, token, onDone }: {
  line: BudgetLine; money: (amount: number) => string; project: ProjectDetail; token: string; onDone: () => void;
}) {
  const [amount, setAmount] = useState(line.forecast_uncommitted === null ? "" : String(line.forecast_uncommitted));
  const [note, setNote] = useState(line.forecast_note ?? "");
  const save = useMutation({
    mutationFn: async (next: { amount: number | null; note: string | null }) => {
      await api.put(`/projects/${project.id}/budget/lines/${line.id}/forecast`, next, { headers: authHeaders(token) });
    },
    onSuccess: onDone,
  });
  return (
    <form onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate({ amount: Number(amount), note: note || null }); }}>
      <fieldset className="stack" disabled={save.isPending}>
        <Field label="Expected remaining cost" type="number" inputMode="decimal" min={0} step={0.01} value={amount}
          onChange={(e) => setAmount(e.target.value)} placeholder={String(Math.max(line.uncommitted_budget, 0))} required />
        <p className="field-hint">
          Work not yet under contract. The automatic figure is {money(Math.max(line.uncommitted_budget, 0))}. This doesn't change the approved budget.
        </p>
        <Field label="Note (optional)" value={note} maxLength={500} onChange={(e) => setNote(e.target.value)} />
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={save.isPending || amount === ""}>
            {save.isPending ? <><Spinner />Saving…</> : "Save forecast"}
          </button>
          {line.forecast_uncommitted !== null && (
            <button type="button" className="btn btn-secondary" disabled={save.isPending}
              onClick={() => save.mutate({ amount: null, note: null })}>Use automatic</button>
          )}
        </div>
      </fieldset>
    </form>
  );
}

function LinePanel({ open, line, editable, canForecast, canEdit, money, project, organizationId, token, onClose, onSaved }: {
  open: boolean; line: BudgetLine | null; editable: boolean; canForecast: boolean; canEdit: boolean; money: (amount: number) => string; project: ProjectDetail;
  organizationId: string; token: string; onClose: () => void; onSaved: Mutate;
}) {
  const [amount, setAmount] = useState(line ? String(line.original_amount) : "");
  const [description, setDescription] = useState(line?.description ?? "");
  const [detail, setDetail] = useState<Detailed>({ phase: line?.phase_id ?? "", wbs: line?.wbs_item_id ?? "", type: line?.cost_type_id ?? "" });
  const done = () => { onSaved(); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      await api.patch(`/projects/${project.id}/budget/lines/${line!.id}`, {
        original_amount: Number(amount), description, phase_id: detail.phase || null, wbs_item_id: detail.wbs || null,
        cost_type_id: detail.type || null,
      }, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/projects/${project.id}/budget/lines/${line!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const contingency = useMutation({
    mutationFn: async (value: boolean) => {
      await api.put(`/projects/${project.id}/budget/lines/${line!.id}/contingency`, { is_contingency: value }, { headers: authHeaders(token) });
    },
    onSuccess: () => onSaved(),
  });
  const busy = save.isPending || remove.isPending;
  if (!line) return <SidePanel open={false} onOpenChange={() => {}} title="Budget line"><span /></SidePanel>;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={`${line.cost_code} ${line.cost_code_name}`}
      footer={editable ? (
        <>
          <button type="button" className="btn btn-danger-ghost" disabled={busy} onClick={() => remove.mutate()}>
            {remove.isPending ? "Removing…" : "Remove line"}
          </button>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="budget-line-form" className="btn btn-primary" disabled={busy || amount === ""}>
            {save.isPending ? <><Spinner />Saving…</> : "Save line"}
          </button>
        </>
      ) : <button type="button" className="btn btn-ghost" onClick={onClose}>Close</button>}>
      <div className="stack">
        {editable && (
          <form id="budget-line-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
            <fieldset className="stack" disabled={busy}>
              <Field label="Amount" type="number" inputMode="decimal" min={0} step={0.01} value={amount}
                onChange={(e) => setAmount(e.target.value)} required />
              <Field label="Description (optional)" value={description} maxLength={500} onChange={(e) => setDescription(e.target.value)} />
              <DetailFields project={project} organizationId={organizationId} token={token} value={detail} onChange={setDetail} />
              {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
            </fieldset>
          </form>
        )}
        {canEdit && (
          <label className="check-inline">
            <input type="checkbox" checked={line.is_contingency} disabled={contingency.isPending}
              onChange={(e) => contingency.mutate(e.target.checked)} />
            This is a contingency line
          </label>
        )}
        {contingency.isError && <Notice>{getApiError(contingency.error)}</Notice>}
        {canForecast && <ForecastForm line={line} money={money} project={project} token={token} onDone={done} />}
        <dl className="details">
          {!editable && <Detail label="Phase" value={line.phase_name ?? "—"} />}
          {!editable && <Detail label="Work breakdown" value={line.wbs_name ?? "—"} />}
          {!editable && <Detail label="Cost type" value={line.cost_type_name ?? "—"} />}
          {!editable && line.description && <Detail label="Description" value={line.description} />}
          {!canEdit && line.is_contingency && <Detail label="Type" value="Contingency" />}
          <Detail label="Original budget" value={money(line.original_amount)} />
          <Detail label="Changes" value={money(line.adjustments_total)} />
          <Detail label="Revised budget" value={money(line.revised_amount)} />
          <Detail label="Committed" value={money(line.committed_cost)} />
          <Detail label="Approved cost" value={money(line.approved_cost)} />
          <Detail label="Paid" value={money(line.paid_cost)} />
          <Detail label="Forecast" value={money(line.forecast_at_completion)} />
          {line.forecast_uncommitted !== null && (
            <Detail label="Expected remaining cost" value={money(line.forecast_uncommitted)} />
          )}
          {line.forecast_updated_at && (
            <Detail label="Forecast entered by" value={`${line.forecast_updated_by_name ?? "—"}, ${formatDate(line.forecast_updated_at)}`} />
          )}
          {line.forecast_note && <Detail label="Forecast note" value={line.forecast_note} />}
          <Detail label="Remaining" value={money(line.uncommitted_budget)} />
          <Detail label="Variance" value={money(line.forecast_variance)} />
        </dl>
        <LineHistory line={line} project={project} token={token} money={money} />
      </div>
    </SidePanel>
  );
}
