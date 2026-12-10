import { useState, type FormEvent, type ReactNode } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type ProjectDetail } from "../lib/api";
import { MONTHS, formatMoney } from "../lib/format";
import { Badge, Card, Field, Notice, SelectField, Spinner, StatusChip, type ChipTone } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { confirmAction } from "../components/Confirm";

/** The funding plan: where the project's money comes from, when it arrives, and its cash month by month. */

type SourceType = keyof typeof SOURCE_TYPES;
type SourceStatus = keyof typeof SOURCE_STATUS;
type Category = keyof typeof CATEGORIES;
type Draw = { id: string; month: string; amount: number; received: boolean; phase_id: string | null; notes: string | null; late: boolean };
type Source = {
  id: string; source_type: SourceType; name: string; amount: number; interest_rate_pct: number | null; status: SourceStatus;
  notes: string | null; draws: Draw[];
};
type Entry = { id: string; category: Category; month: string; amount: number; done: boolean; description: string | null; late: boolean };
type CashMonth = {
  month: string; opening: number; funding: number; income: number; cost: number; repayment: number; closing: number; past: boolean;
};
type Funding = {
  this_month: string; months: CashMonth[]; cost: number; undated_cost: number; funding_total: number; can_edit: boolean;
  budget_approved: boolean; sources: Source[]; entries: Entry[]; feasibility: { equity: number; debt: number } | null;
};
type Panel =
  | { kind: "source"; source?: Source }
  | { kind: "draw"; source: Source; draw?: Draw; receive?: boolean }
  | { kind: "entry"; entry?: Entry; settle?: boolean };
type Send = { method: "post" | "put" | "delete"; path: string; body?: unknown };

const SOURCE_TYPES = {
  sponsor_equity: "Sponsor equity", investor_equity: "Investor equity", bank_loan: "Bank loan",
  construction_financing: "Construction financing", mezzanine: "Mezzanine financing", presales: "Pre-sales proceeds",
  government_incentive: "Government incentive", joint_venture: "Joint-venture funding",
} as const;
const LOANS: SourceType[] = ["bank_loan", "construction_financing", "mezzanine"];
const SOURCE_STATUS = { proposed: "Proposed", committed: "Committed", closed: "Closed" } as const;
const STATUS_TONE: Record<SourceStatus, ChipTone> = { proposed: "amber", committed: "green", closed: "grey" };
const CATEGORIES = {
  sales_income: "Sales income", rental_income: "Rental income", other_income: "Other income",
  expenditure: "Cost outside contracts", debt_repayment: "Loan repayment",
} as const;
const isIncome = (c: Category) => c.endsWith("_income");

const monthName = (m: string) => `${MONTHS[Number(m.slice(5, 7)) - 1].slice(0, 3)} ${m.slice(0, 4)}`;
const addMonths = (m: string, n: number) => {
  const i = Number(m.slice(0, 4)) * 12 + Number(m.slice(5, 7)) - 1 + n;
  return `${Math.floor(i / 12)}-${String((i % 12) + 1).padStart(2, "0")}`;
};

export function ProjectFundingTab({ project, organization, token }: { project: ProjectDetail; organization: Organization; token: string }) {
  const queryClient = useQueryClient();
  const key = ["project-funding", organization.id, project.id];
  const base = `/projects/${project.id}/funding`;
  const query = useQuery({
    queryKey: key,
    queryFn: async () => (await api.get<Funding>(base, { headers: authHeaders(token) })).data,
    // Invoices and payments recorded elsewhere change the forecast.
    staleTime: 0,
  });
  const [panel, setPanel] = useState<Panel | null>(null);
  const send = useMutation({
    mutationFn: async ({ method, path, body }: Send) =>
      (await api.request<Funding>({ method, url: base + path, data: body, headers: authHeaders(token) })).data,
    onSuccess: (data) => { queryClient.setQueryData(key, data); setPanel(null); },
  });
  const start = useMutation({
    mutationFn: async (sources: { source_type: SourceType; name: string; amount: number }[]) => {
      for (const s of sources) await api.post(`${base}/sources`, { ...s, status: "proposed" }, { headers: authHeaders(token) });
    },
    onSettled: () => queryClient.invalidateQueries({ queryKey: key }),
  });
  const open = (p: Panel) => { send.reset(); setPanel(p); };
  const remove = async (title: string, path: string, detail?: string) => {
    if (await confirmAction(title, { detail, confirm: "Remove", danger: true })) send.mutate({ method: "delete", path });
  };

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading funding…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const d = query.data;
  const money = (n: number) => formatMoney(n, organization.currency);
  const gap = d.cost - d.funding_total;
  const ahead = d.months.filter((m) => !m.past);
  const lowest = ahead.reduce((a, b) => (b.closing < a.closing ? b : a));
  const phaseName = (id: string | null) => project.phases.find((p) => p.id === id)?.name;
  const feas = d.sources.length === 0 ? d.feasibility : null;
  const starters = feas ? [
    { source_type: "sponsor_equity" as const, name: "Equity", amount: Number(feas.equity) },
    { source_type: "bank_loan" as const, name: "Loan", amount: Number(feas.debt) },
  ].filter((s) => s.amount > 0) : [];

  return (
    <div className="stack-lg">
      {send.isError && !panel && <Notice>{getApiError(send.error)}</Notice>}
      {start.isError && <Notice>{getApiError(start.error)}</Notice>}
      <div className="money-tiles">
        <Tile label="Project cost" value={money(d.cost)} sub={d.budget_approved ? "Budget forecast" : "Draft budget"} />
        <Tile label="Funding" value={money(d.funding_total)} sub={`${d.sources.length} source${d.sources.length === 1 ? "" : "s"}`} />
        <Tile label={gap > 0 ? "Still to find" : "Funding to spare"} value={money(Math.abs(gap))} danger={gap > 0} />
        <Tile label="Lowest cash ahead" value={money(lowest.closing)} danger={lowest.closing < 0} sub={monthName(lowest.month)} />
      </div>
      <Highlights d={d} money={money} lowest={lowest} />

      <Card title="Cash month by month" description="Cash left at the end of each month. Costs without a date are spread evenly to the planned end date.">
        <CashChart months={d.months} money={money} />
      </Card>
      <Card flush title="Forecast">
        <div className="table-wrap table-tall">
          <table className="table">
            <thead><tr><th>Month</th><th className="num">Opening</th><th className="num">Funding</th><th className="num">Income</th>
              <th className="num">Costs</th><th className="num">Repayments</th><th className="num">Net</th><th className="num">Closing</th></tr></thead>
            <tbody>
              {d.months.map((m) => {
                const net = m.closing - m.opening;
                return (
                  <tr key={m.month}>
                    <td>{monthName(m.month)} {m.month === d.this_month && <Badge tone="primary">Now</Badge>}</td>
                    <td className="num">{money(m.opening)}</td><td className="num">{money(m.funding)}</td>
                    <td className="num">{money(m.income)}</td><td className="num">{money(m.cost)}</td>
                    <td className="num">{money(m.repayment)}</td>
                    <td className={`num${net < 0 ? " danger" : ""}`}>{money(net)}</td>
                    <td className={`num${m.closing < 0 ? " danger" : ""}`}><strong>{money(m.closing)}</strong></td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      </Card>

      <Card flush title="Funding sources" description="Who is paying for the project, and the month each payment is due."
        actions={d.can_edit && <button type="button" className="btn btn-sm btn-primary" onClick={() => open({ kind: "source" })}>Add source</button>}>
        {d.sources.length === 0 && (
          <div className="padded">
            <p className="field-hint">No funding added yet.</p>
            {d.can_edit && starters.length > 0 && (
              <button type="button" className="btn btn-secondary" disabled={start.isPending} onClick={() => start.mutate(starters)}>
                {start.isPending ? <><Spinner />Adding…</> : `Start from feasibility: ${starters.map((s) => `${money(s.amount)} ${s.name.toLowerCase()}`).join(" and ")}`}
              </button>
            )}
          </div>
        )}
        {d.sources.map((s) => {
          const planned = s.draws.reduce((n, x) => n + x.amount, 0);
          const received = s.draws.filter((x) => x.received).reduce((n, x) => n + x.amount, 0);
          return (
            <section key={s.id} className="card-section">
              <div className="next-step">
                <div>
                  <strong>{s.name}</strong> <StatusChip tone={STATUS_TONE[s.status]}>{SOURCE_STATUS[s.status]}</StatusChip>
                  <span className="cell-sub">
                    {[SOURCE_TYPES[s.source_type], s.interest_rate_pct != null && `${s.interest_rate_pct}% interest`,
                      `${money(received)} of ${money(s.amount)} received`,
                      s.amount - planned > 0.005 && `${money(s.amount - planned)} not scheduled`].filter(Boolean).join(" · ")}
                  </span>
                  {s.notes && <span className="cell-sub pre-line">{s.notes}</span>}
                </div>
                {d.can_edit && (
                  <div className="btn-row">
                    {s.status !== "closed" && <button type="button" className="btn btn-sm btn-secondary" onClick={() => open({ kind: "draw", source: s })}>Add payment</button>}
                    <button type="button" className="link-btn" onClick={() => open({ kind: "source", source: s })}>Edit</button>
                    <button type="button" className="link-btn" disabled={send.isPending}
                      onClick={() => remove(`Remove ${s.name}?`, `/sources/${s.id}`, s.draws.length ? "Its planned payments are removed too." : undefined)}>Remove</button>
                  </div>
                )}
              </div>
              {s.draws.length > 0 && (
                <div className="table-wrap">
                  <table className="table">
                    <thead><tr><th>Month</th><th>For</th><th>Status</th><th className="num">Amount</th><th /></tr></thead>
                    <tbody>
                      {s.draws.map((x) => (
                        <tr key={x.id}>
                          <td>{monthName(x.month)}</td>
                          <td>{phaseName(x.phase_id) ?? "—"}{x.notes && <span className="cell-sub">{x.notes}</span>}</td>
                          <td><DoneChip done={x.received} late={x.late} word="Received" /></td>
                          <td className="num">{money(x.amount)}</td>
                          <td className="num">{d.can_edit && s.status !== "closed" && (
                            <RowActions busy={send.isPending} doneLabel={x.received ? null : "Mark received"}
                              onDone={() => open({ kind: "draw", source: s, draw: x, receive: true })}
                              onEdit={() => open({ kind: "draw", source: s, draw: x })}
                              onRemove={() => remove("Remove this payment?", `/draws/${x.id}`)} />
                          )}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </section>
          );
        })}
      </Card>

      <Card flush title="Income, repayments and other costs"
        description="Money in from sales or rent, loan repayments, and costs paid outside contracts, such as land."
        actions={d.can_edit && <button type="button" className="btn btn-sm btn-primary" onClick={() => open({ kind: "entry" })}>Add entry</button>}>
        {d.entries.length === 0 ? <div className="padded"><p className="field-hint">Nothing added yet.</p></div> : (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Month</th><th>What</th><th>Status</th><th className="num">Amount</th><th /></tr></thead>
              <tbody>
                {d.entries.map((e) => (
                  <tr key={e.id}>
                    <td>{monthName(e.month)}</td>
                    <td>{CATEGORIES[e.category]}{e.description && <span className="cell-sub">{e.description}</span>}</td>
                    <td><DoneChip done={e.done} late={e.late} word={isIncome(e.category) ? "Received" : "Paid"} /></td>
                    <td className="num">{isIncome(e.category) ? "" : "−"}{money(e.amount)}</td>
                    <td className="num">{d.can_edit && (
                      <RowActions busy={send.isPending} doneLabel={e.done ? null : isIncome(e.category) ? "Mark received" : "Mark paid"}
                        onDone={() => open({ kind: "entry", entry: e, settle: true })}
                        onEdit={() => open({ kind: "entry", entry: e })}
                        onRemove={() => remove("Remove this entry?", `/entries/${e.id}`)} />
                    )}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Card>

      <SidePanel open={!!panel} onOpenChange={(v) => !v && setPanel(null)} center title={panel ? panelTitle(panel) : ""}>
        {panel?.kind === "source" && <SourceForm source={panel.source} busy={send.isPending} error={send.error}
          onSave={(body) => send.mutate(panel.source ? { method: "put", path: `/sources/${panel.source.id}`, body } : { method: "post", path: "/sources", body })}
          onCancel={() => setPanel(null)} />}
        {panel?.kind === "draw" && <DrawForm source={panel.source} draw={panel.draw} receive={panel.receive} thisMonth={d.this_month} project={project}
          busy={send.isPending} error={send.error}
          onSave={(body) => send.mutate(panel.draw ? { method: "put", path: `/draws/${panel.draw.id}`, body } : { method: "post", path: "/draws", body })}
          onCancel={() => setPanel(null)} />}
        {panel?.kind === "entry" && <EntryForm entry={panel.entry} settle={panel.settle} thisMonth={d.this_month}
          busy={send.isPending} error={send.error}
          onSave={(body) => send.mutate(panel.entry ? { method: "put", path: `/entries/${panel.entry.id}`, body } : { method: "post", path: "/entries", body })}
          onCancel={() => setPanel(null)} />}
      </SidePanel>
    </div>
  );
}

function panelTitle(p: Panel): string {
  if (p.kind === "source") return p.source ? "Edit funding source" : "Add funding source";
  if (p.kind === "draw") return p.receive ? `Payment received from ${p.source.name}` : p.draw ? `Edit payment from ${p.source.name}` : `Add payment from ${p.source.name}`;
  if (p.settle && p.entry) return isIncome(p.entry.category) ? "Mark received" : "Mark paid";
  return p.entry ? "Edit entry" : "Add entry";
}

function Tile({ label, value, sub, danger }: { label: string; value: string; sub?: string; danger?: boolean }) {
  return (
    <div className="money-tile">
      <span className="stat-label">{label}</span>
      <span className={`money-value${danger ? " danger" : ""}`}>{value}</span>
      {sub && <span className="cell-sub">{sub}</span>}
    </div>
  );
}

function DoneChip({ done, late, word }: { done: boolean; late: boolean; word: string }) {
  return done ? <StatusChip tone="green">{word}</StatusChip> : late ? <StatusChip tone="red">Late</StatusChip> : <StatusChip tone="grey">Planned</StatusChip>;
}

function RowActions({ doneLabel, busy, onDone, onEdit, onRemove }: {
  doneLabel: string | null; busy: boolean; onDone: () => void; onEdit: () => void; onRemove: () => void;
}) {
  return (
    <>
      {doneLabel && <><button type="button" className="link-btn" onClick={onDone}>{doneLabel}</button> · </>}
      <button type="button" className="link-btn" onClick={onEdit}>Edit</button> · <button type="button" className="link-btn" disabled={busy} onClick={onRemove}>Remove</button>
    </>
  );
}

/** What needs attention: the gap, short months, late money, loan payments coming up and the heaviest month. */
function Highlights({ d, money, lowest }: { d: Funding; money: (n: number) => string; lowest: CashMonth }) {
  const items: { tone: ChipTone; label: string; text: ReactNode }[] = [];
  const ahead = d.months.filter((m) => !m.past);
  const planned = d.sources.flatMap((s) => s.draws.filter((x) => !x.received).map((x) => ({ ...x, source: s })));
  if (d.cost > d.funding_total) items.push({ tone: "red", label: "Funding gap", text: `Funding is ${money(d.cost - d.funding_total)} short of the project's cost.` });
  const short = ahead.find((m) => m.closing < 0);
  if (short) items.push({ tone: "red", label: "Cash runs out", text: `In ${monthName(short.month)}. The lowest point is ${money(lowest.closing)} in ${monthName(lowest.month)}.` });
  const late = [
    ...planned.filter((x) => x.late).map((x) => `${money(x.amount)} from ${x.source.name}`),
    ...d.entries.filter((e) => e.late).map((e) => `${money(e.amount)} ${CATEGORIES[e.category].toLowerCase()}`),
  ];
  if (late.length) items.push({ tone: "red", label: "Late", text: `${late.join(", ")}. Counted in this month until it's marked done.` });
  if (d.undated_cost > 0) items.push({ tone: "amber", label: "No end date", text: `${money(d.undated_cost)} of costs isn't in the forecast. Set the project's planned end date on the Overview tab.` });
  const proposed = d.sources.filter((s) => s.status === "proposed").reduce((n, s) => n + s.amount, 0);
  if (proposed > 0) items.push({ tone: "amber", label: "Not committed", text: `${money(proposed)} of funding is only proposed.` });
  const loans = planned.filter((x) => LOANS.includes(x.source.source_type) && !x.late && x.month <= addMonths(d.this_month, 2));
  if (loans.length) items.push({ tone: "blue", label: "Loan money due", text: loans.map((x) => `${money(x.amount)} from ${x.source.name} in ${monthName(x.month)}`).join(", ") + "." });
  const peak = ahead.reduce((a, b) => (b.cost > a.cost ? b : a));
  if (peak.cost > 0) items.push({ tone: "blue", label: "Highest costs", text: `${money(peak.cost)} in ${monthName(peak.month)}.` });
  if (items.length === 0) return null;
  return (
    <Card title="Worth knowing">
      <ul className="check-list">
        {items.map((i) => <li key={i.label}><StatusChip tone={i.tone}>{i.label}</StatusChip> {i.text}</li>)}
      </ul>
    </Card>
  );
}

/** Closing cash by month: bars up when there is money left, red bars down when short. */
function CashChart({ months, money }: { months: CashMonth[]; money: (n: number) => string }) {
  if (months.every((m) => m.closing === 0 && m.cost === 0 && m.funding === 0 && m.income === 0)) {
    return <p className="field-hint">Nothing to show yet. Add funding, or approve a budget and set the project's planned end date.</p>;
  }
  const w = 720, top = 20, bottom = 170;
  const hi = Math.max(0, ...months.map((m) => m.closing)), lo = Math.min(0, ...months.map((m) => m.closing));
  const range = hi - lo || 1;
  const y = (n: number) => top + ((hi - n) / range) * (bottom - top);
  const step = w / months.length, every = Math.ceil(months.length / 12);
  return (
    <div className="cash-flow">
      <svg viewBox={`0 0 ${w} 204`} role="img" aria-label="Cash left at the end of each month. The table below has the same figures.">
        <text x="0" y="12" className="cf-label">{money(hi)}</text>
        {lo < 0 && <text x="0" y={bottom + 14} className="cf-label">{money(lo)}</text>}
        {months.map((m, i) => {
          const x = i * step + step * 0.2, short = m.closing < 0;
          return (
            <g key={m.month}>
              <title>{`${monthName(m.month)}: ${money(m.closing)}`}</title>
              {m.closing !== 0 && <rect x={x} y={y(Math.max(m.closing, 0))} width={step * 0.6} height={Math.max(Math.abs(y(m.closing) - y(0)), 2)} rx="2"
                className={short ? "cf-short" : m.past ? "cf-paid" : "cf-expected"} />}
              {i % every === 0 && <text x={i * step + step / 2} y="200" textAnchor="middle" className="cf-label">
                {monthName(m.month).slice(0, 3)}{months.length > 12 ? ` ’${m.month.slice(2, 4)}` : ""}</text>}
            </g>
          );
        })}
        <line x1="0" x2={w} y1={y(0)} y2={y(0)} className="cf-axis" />
      </svg>
      <div className="cf-key">
        <span><i className="cf-paid" />Past</span><span><i className="cf-expected" />Forecast</span><span><i className="cf-short" />Short of cash</span>
      </div>
    </div>
  );
}

function MonthField({ value, onChange }: { value: string; onChange: (m: string) => void }) {
  const [year, month] = value.split("-");
  return (
    <>
      <SelectField label="Month" value={month} onChange={(e) => onChange(`${year}-${e.target.value}`)}>
        {MONTHS.map((m, i) => <option key={m} value={String(i + 1).padStart(2, "0")}>{m}</option>)}
      </SelectField>
      <Field label="Year" type="number" min="2000" max="2100" required value={year} onChange={(e) => onChange(`${e.target.value}-${month}`)} />
    </>
  );
}

type FormProps = { busy: boolean; error: unknown; onSave: (body: unknown) => void; onCancel: () => void };

function FormEnd({ busy, error, onCancel, label = "Save" }: { busy: boolean; error: unknown; onCancel: () => void; label?: string }) {
  return (
    <>
      {error != null && <Notice>{getApiError(error)}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={busy}>{busy ? <><Spinner />Saving…</> : label}</button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
    </>
  );
}

function SourceForm({ source, onSave, ...end }: FormProps & { source?: Source }) {
  const [f, setF] = useState({
    source_type: source?.source_type ?? "bank_loan", name: source?.name ?? "", amount: source ? String(source.amount) : "",
    interest_rate_pct: source?.interest_rate_pct?.toString() ?? "", status: source?.status ?? "proposed", notes: source?.notes ?? "",
  });
  const put = (k: keyof typeof f) => (e: { target: { value: string } }) => setF({ ...f, [k]: e.target.value });
  const submit = (e: FormEvent) => {
    e.preventDefault();
    onSave({ ...f, amount: Number(f.amount), interest_rate_pct: f.interest_rate_pct === "" ? null : Number(f.interest_rate_pct), notes: f.notes || null });
  };
  return (
    <form className="stack" onSubmit={submit}>
      <div className="form-grid">
        <SelectField label="Type" value={f.source_type} onChange={put("source_type")}>
          {Object.entries(SOURCE_TYPES).map(([k, label]) => <option key={k} value={k}>{label}</option>)}
        </SelectField>
        <Field label="Name" value={f.name} maxLength={200} required placeholder="e.g. First National Bank" onChange={put("name")} />
        <Field label="Amount" type="number" min="0" step="0.01" required value={f.amount} onChange={put("amount")} />
        <Field label="Interest rate (%), if any" type="number" min="0" max="100" step="0.001" value={f.interest_rate_pct} onChange={put("interest_rate_pct")} />
        <SelectField label="Status" value={f.status} onChange={put("status")}>
          {Object.entries(SOURCE_STATUS).map(([k, label]) => <option key={k} value={k}>{label}</option>)}
        </SelectField>
      </div>
      <label className="field">
        <span className="field-label">Notes (optional)</span>
        <textarea className="input textarea" rows={2} maxLength={2000} value={f.notes} onChange={put("notes")} />
      </label>
      <FormEnd {...end} />
    </form>
  );
}

function DrawForm({ source, draw, receive, thisMonth, project, onSave, ...end }: FormProps & {
  source: Source; draw?: Draw; receive?: boolean; thisMonth: string; project: ProjectDetail;
}) {
  const left = source.amount - source.draws.reduce((n, x) => n + (x.id === draw?.id ? 0 : x.amount), 0);
  const [month, setMonth] = useState(receive ? thisMonth : draw?.month ?? thisMonth);
  const [amount, setAmount] = useState(draw ? String(draw.amount) : "");
  const [received, setReceived] = useState(receive ?? draw?.received ?? false);
  const [phase, setPhase] = useState(draw?.phase_id ?? "");
  const [notes, setNotes] = useState(draw?.notes ?? "");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    onSave({ source_id: source.id, month: `${month}-01`, amount: Number(amount), received, phase_id: phase || null, notes: notes || null });
  };
  return (
    <form className="stack" onSubmit={submit}>
      <div className="form-grid">
        <MonthField value={month} onChange={setMonth} />
        <Field label="Amount" type="number" min="0.01" step="0.01" required value={amount} hint={`Up to ${left.toLocaleString()} left to schedule`}
          onChange={(e) => setAmount(e.target.value)} />
        <SelectField label="Status" value={received ? "yes" : "no"} onChange={(e) => setReceived(e.target.value === "yes")}>
          <option value="no">Planned</option><option value="yes">Received</option>
        </SelectField>
        <SelectField label="For phase (optional)" value={phase} onChange={(e) => setPhase(e.target.value)}>
          <option value="">Any</option>
          {project.phases.map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
        </SelectField>
        <Field label="Notes (optional)" value={notes} maxLength={2000} onChange={(e) => setNotes(e.target.value)} />
      </div>
      <FormEnd {...end} />
    </form>
  );
}

function EntryForm({ entry, settle, thisMonth, onSave, ...end }: FormProps & { entry?: Entry; settle?: boolean; thisMonth: string }) {
  const [category, setCategory] = useState<Category>(entry?.category ?? "sales_income");
  const [month, setMonth] = useState(settle ? thisMonth : entry?.month ?? thisMonth);
  const [amount, setAmount] = useState(entry ? String(entry.amount) : "");
  const [done, setDone] = useState(settle ?? entry?.done ?? false);
  const [description, setDescription] = useState(entry?.description ?? "");
  const submit = (e: FormEvent) => {
    e.preventDefault();
    onSave({ category, month: `${month}-01`, amount: Number(amount), done, description: description || null });
  };
  return (
    <form className="stack" onSubmit={submit}>
      <div className="form-grid">
        <SelectField label="What" value={category} onChange={(e) => setCategory(e.target.value as Category)}>
          {Object.entries(CATEGORIES).map(([k, label]) => <option key={k} value={k}>{label}</option>)}
        </SelectField>
        <Field label="Amount" type="number" min="0.01" step="0.01" required value={amount} onChange={(e) => setAmount(e.target.value)} />
        <MonthField value={month} onChange={setMonth} />
        <SelectField label="Status" value={done ? "yes" : "no"} onChange={(e) => setDone(e.target.value === "yes")}>
          <option value="no">Planned</option><option value="yes">{isIncome(category) ? "Received" : "Paid"}</option>
        </SelectField>
        <Field label="Description (optional)" value={description} maxLength={2000} placeholder="e.g. Unit 4 deposit" onChange={(e) => setDescription(e.target.value)} />
      </div>
      <FormEnd {...end} />
    </form>
  );
}
