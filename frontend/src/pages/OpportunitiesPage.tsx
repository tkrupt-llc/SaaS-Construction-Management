import { useState, type FormEvent, type ReactNode } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization } from "../lib/api";
import { useMembers } from "../lib/queries";
import { formatDate, formatMoney } from "../lib/format";
import { navigate, useSegment } from "../lib/route";
import { Card, Detail, EmptyState, Field, Notice, PageHeader, SelectField, Spinner, StatusChip, type ChipTone } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { NextStepText, OpportunityBoard, OpportunityCrm, type OpportunityActivity, type OpportunityContact } from "./OpportunityCrm";

/** Phase 6: opportunities before they become projects. A base case and named scenarios give the
 *  feasibility numbers; the go / no-go decision runs through Approvals; an approved opportunity
 *  converts into a project with a draft budget. */

export type OpportunityStatus = "new" | "under_evaluation" | "feasibility_in_progress" | "approved" | "rejected" | "on_hold" | "converted";
type Status = OpportunityStatus;
type Metrics = {
  total_development_cost: number; gross_development_value: number; gross_profit: number; net_profit: number;
  margin_pct: number | null; roi_pct: number | null; npv: number | null; irr_pct: number | null;
  cost_per_unit: number | null; cost_per_sqft: number | null; break_even_price_per_unit: number | null;
  break_even_occupancy_pct: number | null; funding_requirement: number; equity_requirement: number;
  debt_requirement: number; peak_cash_requirement: number; viability: "viable" | "marginal" | "not_viable";
};
type Opportunity = {
  id: string; name: string; opportunity_type: string; type_label: string; location: string | null;
  land_area: number | null; land_area_unit: string | null; gross_floor_area_sqft: number | null;
  proposed_development_type: string | null; estimated_units: number | null; expected_duration_months: number | null;
  source: string | null; expected_decision_date: string | null; owner_id: string | null; owner_name: string | null;
  currency: string; status: Status; notes: string | null; next_step: string | null; next_step_on: string | null; last_activity_on: string | null; project_id: string | null; project_name: string | null;
  run_id: string | null; decided_at: string | null; in_review: boolean; created_at: string;
};
export type ListRow = Opportunity & { base: Metrics | null };
type Scenario = Record<(typeof COST_FIELDS)[number][0] | (typeof REVENUE_FIELDS)[number][0] | (typeof TIMING_FIELDS)[number][0], number> & {
  id: string; name: string; kind: string; notes: string | null; metrics: Metrics;
};
type Check = { key: string; level: "problem" | "warning"; message: string };
export type DetailData = {
  opportunity: Opportunity; contacts: OpportunityContact[]; activities: OpportunityActivity[]; scenarios: Scenario[]; cash_flow: { month: number; cost: number; revenue: number; cumulative: number }[];
  checks: Check[]; run: { id: string; status: string; finished_at: string | null } | null;
  can_edit: boolean; editable: boolean; can_convert: boolean;
};

const TYPES: [string, string][] = [
  ["raw_land", "Raw land acquisition"], ["horizontal_development", "Horizontal land development"],
  ["vertical_residential", "Vertical residential development"], ["commercial", "Commercial development"],
  ["infrastructure", "Infrastructure development"], ["renovation", "Renovation or redevelopment"],
  ["general_contracting", "General contracting"],
];
export const OPPORTUNITY_STATUS: Record<Status, { label: string; tone: ChipTone }> = {
  new: { label: "New", tone: "grey" },
  under_evaluation: { label: "Under evaluation", tone: "blue" },
  feasibility_in_progress: { label: "Awaiting go / no-go", tone: "amber" },
  on_hold: { label: "On hold", tone: "grey" },
  approved: { label: "Go", tone: "green" },
  rejected: { label: "No-go", tone: "red" },
  converted: { label: "Converted", tone: "green" },
};
const OPEN_STATUSES: Status[] = ["new", "under_evaluation", "on_hold"];
const VIABILITY: Record<Metrics["viability"], { label: string; tone: ChipTone }> = {
  viable: { label: "Viable", tone: "green" }, marginal: { label: "Marginal", tone: "amber" }, not_viable: { label: "Not viable", tone: "red" },
};
const SCENARIO_KINDS: [string, string][] = [
  ["best", "Best case: costs −5%, revenue +10%"], ["worst", "Worst case: costs +10%, revenue −10%, 6 months longer"],
  ["delayed_construction", "Delayed construction: 6 months longer"], ["higher_material_cost", "Higher material cost: construction +15%"],
  ["lower_selling_price", "Lower selling price: prices −10%"], ["higher_interest_rate", "Higher interest rate: financing +25%"],
  ["lower_occupancy", "Lower occupancy: −15 points"], ["custom", "Custom: a plain copy of the base case"],
];
const COST_FIELDS = [
  ["land_cost", "Land"], ["legal_due_diligence_cost", "Legal and due diligence"], ["entitlement_cost", "Entitlements and permits"],
  ["horizontal_cost", "Horizontal development"], ["vertical_cost", "Vertical construction"], ["professional_fees", "Professional fees"],
  ["financing_cost", "Financing"], ["marketing_sales_cost", "Marketing and sales"], ["contingency", "Contingency"],
] as const;
const REVENUE_FIELDS = [
  ["units", "Units"], ["price_per_unit", "Price per unit"], ["plot_sales", "Plot sales"], ["rental_income", "Rental income"],
  ["commercial_leasing_income", "Commercial leasing"], ["parking_revenue", "Parking"], ["service_charges", "Service charges"],
  ["occupancy_pct", "Occupancy (%)"],
] as const;
const TIMING_FIELDS = [
  ["duration_months", "Construction (months)"], ["sales_months", "Sales period (months)"], ["discount_rate_pct", "Discount rate (%)"],
  ["equity_pct", "Equity share (%)"], ["profit_tax_rate_pct", "Tax on profit (%)"],
] as const;

const day = (iso: string | null) => (iso ? formatDate(`${iso.slice(0, 10)}T12:00:00`) : "—");
const pct = (n: number | null | undefined) => (n == null ? "—" : `${Number(n).toFixed(1)}%`);

export function OpportunitiesPage({ organization, token, canManage }: { organization: Organization; token: string; canManage: boolean }) {
  const [openPart, setOpenId] = useSegment(1);
  const [creating, setCreating] = useState(false);
  const [view, setView] = useState<"board" | "list">(() => (localStorage.getItem("opportunities-view") === "list" ? "list" : "board"));
  const [find, setFind] = useState("");
  const [owner, setOwner] = useState("");
  const show = (next: "board" | "list") => { localStorage.setItem("opportunities-view", next); setView(next); };
  const query = useQuery({
    queryKey: ["opportunities", organization.id],
    queryFn: async () => (await api.get<ListRow[]>("/opportunities", { headers: authHeaders(token) })).data,
    enabled: !openPart,
  });

  if (openPart) {
    return <OpportunityDetail organization={organization} token={token} id={openPart} onBack={() => setOpenId(null)} />;
  }
  const all = query.data ?? [];
  const owners = [...new Map(all.filter((o) => o.owner_id).map((o) => [o.owner_id!, o.owner_name ?? "—"]))];
  const term = find.trim().toLowerCase();
  const rows = all.filter((o) => (!owner || o.owner_id === owner)
    && (!term || [o.name, o.location, o.type_label, o.source].some((v) => v?.toLowerCase().includes(term))));
  return (
    <>
      <PageHeader title="Opportunities" description="Land and development deals, from first contact to the go / no-go decision."
        actions={canManage && <button type="button" className="btn btn-primary" onClick={() => setCreating(true)}>New opportunity</button>} />
      {query.isLoading && <Spinner />}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {all.length > 0 && (
        <div className="board-bar">
          <input className="input" type="search" placeholder="Search opportunities" aria-label="Search opportunities" value={find} onChange={(e) => setFind(e.target.value)} />
          {owners.length > 1 && (
            <select className="input" aria-label="Owner" value={owner} onChange={(e) => setOwner(e.target.value)}>
              <option value="">All owners</option>
              {owners.map(([id, name]) => <option key={id} value={id}>{name}</option>)}
            </select>
          )}
          <div className="board-views" role="group" aria-label="View">
            {(["board", "list"] as const).map((v) => (
              <button key={v} type="button" className={`filter-chip${view === v ? " active" : ""}`} aria-pressed={view === v} onClick={() => show(v)}>{v === "board" ? "Board" : "List"}</button>
            ))}
          </div>
        </div>
      )}
      {query.data && all.length > 0 && view === "board" && (
        <OpportunityBoard rows={rows} organization={organization} token={token} canManage={canManage} onOpen={setOpenId} />
      )}
      {query.data && (all.length === 0 || view === "list") && (all.length === 0
        ? <EmptyState title="No opportunities yet" description="Add a deal to work out whether it is worth pursuing." />
        : <Card flush>
          <div className="table-wrap">
            <table className="table">
              <thead>
                <tr><th>Opportunity</th><th>Status</th><th className="num">Total cost</th><th className="num">Revenue</th>
                  <th className="num">Margin</th><th className="num">IRR</th><th>Next step</th><th>Last activity</th><th>Owner</th></tr>
              </thead>
              <tbody>
                {rows.map((o) => (
                  <tr key={o.id}>
                    <td>
                      <button type="button" className="row-link" onClick={() => setOpenId(o.id)}>{o.name}</button>
                      <span className="cell-sub">{[o.type_label, o.location].filter(Boolean).join(" · ")}</span>
                    </td>
                    <td><StatusChip tone={OPPORTUNITY_STATUS[o.status].tone}>{OPPORTUNITY_STATUS[o.status].label}</StatusChip></td>
                    <td className="num">{o.base ? formatMoney(o.base.total_development_cost, o.currency) : "—"}</td>
                    <td className="num">{o.base ? formatMoney(o.base.gross_development_value, o.currency) : "—"}</td>
                    <td className="num">{pct(o.base?.margin_pct)}</td>
                    <td className="num">{pct(o.base?.irr_pct)}</td>
                    <td>{o.next_step ? <NextStepText step={o.next_step} on={o.next_step_on} /> : "—"}</td>
                    <td>{day(o.last_activity_on)}</td>
                    <td>{o.owner_name ?? "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </Card>)}
      <SidePanel open={creating} onOpenChange={setCreating} center wide title="New opportunity"
        description="A base case is added for you; enter its costs and revenue next.">
        {creating && <OpportunityForm organization={organization} token={token} onCancel={() => setCreating(false)}
          onSaved={(d) => { setCreating(false); setOpenId(d.opportunity.id); }} />}
      </SidePanel>
    </>
  );
}

function OpportunityDetail({ organization, token, id, onBack }: { organization: Organization; token: string; id: string; onBack: () => void }) {
  const queryClient = useQueryClient();
  const key = ["opportunity", organization.id, id];
  const query = useQuery({
    queryKey: key,
    queryFn: async () => (await api.get<DetailData>(`/opportunities/${id}`, { headers: authHeaders(token) })).data,
  });
  const [tabPart, setTab] = useSegment(2);
  const tab = tabPart === "feasibility" ? "feasibility" : "overview";
  const [editing, setEditing] = useState(false);
  const [scenario, setScenario] = useState<Scenario | null>(null);
  const [adding, setAdding] = useState(false);
  const [confirm, setConfirm] = useState<"submit" | "convert" | null>(null);
  const set = (d: DetailData) => {
    queryClient.setQueryData(key, d);
    void queryClient.invalidateQueries({ queryKey: ["opportunities", organization.id] });
  };
  const remove = useMutation({
    mutationFn: async (sid: string) => (await api.delete<DetailData>(`/opportunities/${id}/scenarios/${sid}`, { headers: authHeaders(token) })).data,
    onSuccess: set,
  });
  const act = useMutation({
    mutationFn: async (what: "submit" | "convert") =>
      (await api.post<DetailData & { project_id?: string }>(`/opportunities/${id}/${what === "submit" ? "go-no-go" : "convert"}`, {},
        { headers: authHeaders(token) })).data,
    onSuccess: (d) => { set(d); setConfirm(null); },
  });

  const back = <button type="button" className="link-btn" onClick={onBack}>← Opportunities</button>;
  if (query.isLoading) return <><div className="page-back">{back}</div><div className="inline-loading"><Spinner />Loading…</div></>;
  if (query.isError || !query.data) return <><div className="page-back">{back}</div><Notice>{getApiError(query.error)}</Notice></>;
  const d = query.data;
  const o = d.opportunity;
  const money = (n: number | null | undefined) => (n == null ? "—" : formatMoney(n, o.currency));
  const base = d.scenarios.find((s) => s.kind === "base");
  const status = OPPORTUNITY_STATUS[o.status];

  const rows: [string, (m: Metrics) => ReactNode][] = [
    ["Total development cost", (m) => money(m.total_development_cost)],
    ["Revenue", (m) => money(m.gross_development_value)],
    ["Net profit", (m) => money(m.net_profit)],
    ["Margin", (m) => pct(m.margin_pct)],
    ["Return on cost", (m) => pct(m.roi_pct)],
    ["NPV", (m) => money(m.npv)],
    ["IRR (annual)", (m) => pct(m.irr_pct)],
    ["Cost per unit", (m) => money(m.cost_per_unit)],
    ["Break-even price per unit", (m) => money(m.break_even_price_per_unit)],
    ["Break-even occupancy", (m) => pct(m.break_even_occupancy_pct)],
    ["Peak cash needed", (m) => money(m.peak_cash_requirement)],
    ["Equity / debt", (m) => `${money(m.equity_requirement)} / ${money(m.debt_requirement)}`],
    ["Verdict", (m) => <StatusChip tone={VIABILITY[m.viability].tone}>{VIABILITY[m.viability].label}</StatusChip>],
  ];

  return (
    <>
      <div className="page-back">{back}</div>
      <PageHeader title={o.name}
        description={<>{[o.type_label, o.location].filter(Boolean).join(" · ")} <StatusChip tone={status.tone}>{status.label}</StatusChip></>}
        actions={<div className="btn-row">
          {d.editable && <button type="button" className="btn btn-secondary" onClick={() => setEditing(true)}>Edit details</button>}
          {d.editable && <button type="button" className="btn btn-primary" onClick={() => setConfirm("submit")}>Ask for go / no-go</button>}
          {d.can_convert && <button type="button" className="btn btn-primary" onClick={() => setConfirm("convert")}>Convert to project</button>}
          {o.project_id && <button type="button" className="btn btn-secondary" onClick={() => navigate(`/projects/${o.project_id}`)}>Open project</button>}
        </div>} />
      {remove.isError && <Notice>{getApiError(remove.error)}</Notice>}
      {o.in_review && o.run_id && (
        <Notice tone="info">Waiting for the go / no-go decision. <button type="button" className="link-btn"
          onClick={() => navigate(`/approvals/${o.run_id}`)}>Open the request</button>. Withdraw it there to make changes.</Notice>
      )}
      {o.status === "approved" && !d.can_convert && <Notice tone="info">Approved {day(o.decided_at)}. Someone who can create projects converts it.</Notice>}
      {o.status === "rejected" && <Notice tone="info">Decided no-go {day(o.decided_at)}.</Notice>}

      <div className="tabs" role="tablist" aria-label="Opportunity">
        {([["overview", "Overview"], ["feasibility", "Feasibility"]] as const).map(([k, name]) => (
          <button key={k} type="button" role="tab" aria-selected={tab === k} className={`tab${tab === k ? " active" : ""}`}
            onClick={() => setTab(k === "overview" ? null : k)}>{name}</button>
        ))}
      </div>

      {tab === "feasibility" && <>
      {base && d.editable && Number(base.metrics.total_development_cost) === 0 && (
        <Card title="Start with the base case" description="Enter the expected costs, revenue and timing. The results and checks fill in from these, and new scenarios start as copies of it."
          actions={<button type="button" className="btn btn-primary" onClick={() => setScenario(base)}>Enter base case numbers</button>}>
          <p className="field-hint">{base.duration_months} months to build and {base.units} units so far, from the opportunity's details.</p>
        </Card>
      )}
      {d.checks.length > 0 && (
        <Card title="Checks" description="Rule-based review of the base case against your company's targets.">
          <ul className="check-list">
            {d.checks.map((c) => (
              <li key={c.key}><StatusChip tone={c.level === "problem" ? "red" : "amber"}>{c.level === "problem" ? "Problem" : "Warning"}</StatusChip> {c.message}</li>
            ))}
          </ul>
        </Card>
      )}

      <Card flush title="Feasibility" description="The base case and what-if scenarios. Scenarios start as copies of the base case with one change; edit any of them."
        actions={d.editable && <button type="button" className="btn btn-sm btn-secondary" onClick={() => setAdding(true)}>Add scenario</button>}>
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th />{d.scenarios.map((s) => (
                <th key={s.id} className="num scenario-head">
                  <span className="scenario-name">{s.name}</span>
                  {d.editable && <span className="cell-sub">
                    <button type="button" className="link-btn" onClick={() => setScenario(s)}>{s.kind === "base" ? "Enter numbers" : "Edit"}</button>
                    {s.kind !== "base" && <> · <button type="button" className="link-btn" disabled={remove.isPending}
                      onClick={() => remove.mutate(s.id)}>Remove</button></>}
                  </span>}
                  {!d.editable && <span className="cell-sub"><button type="button" className="link-btn" onClick={() => setScenario(s)}>View</button></span>}
                </th>
              ))}</tr>
            </thead>
            <tbody>
              {rows.map(([label, show]) => (
                <tr key={label}><td>{label}</td>{d.scenarios.map((s) => <td key={s.id} className="num">{show(s.metrics)}</td>)}</tr>
              ))}
            </tbody>
          </table>
        </div>
      </Card>

      </>}

      {tab === "overview" && <>
      <OpportunityCrm d={d} token={token} onSaved={set} />
      <Card title="Details">
        <dl className="details">
          <Detail label="Owner" value={o.owner_name ?? "—"} />
          <Detail label="Units" value={o.estimated_units ?? "—"} />
          <Detail label="Land area" value={o.land_area ? `${o.land_area} ${o.land_area_unit}` : "—"} />
          <Detail label="Gross floor area" value={o.gross_floor_area_sqft ? `${o.gross_floor_area_sqft} sq ft` : "—"} />
          <Detail label="Proposed development" value={o.proposed_development_type ?? "—"} />
          <Detail label="Source" value={o.source ?? "—"} />
          <Detail label="Decision expected" value={day(o.expected_decision_date)} />
          {base && <Detail label="Base case timing" value={`${base.duration_months} months to build, ${base.sales_months} to sell`} />}
          {o.notes && <Detail label="Notes" value={o.notes} />}
        </dl>
      </Card>
      </>}

      <SidePanel open={editing} onOpenChange={setEditing} center wide title="Edit opportunity">
        {editing && <OpportunityForm organization={organization} token={token} current={o}
          onCancel={() => setEditing(false)} onSaved={(x) => { set(x); setEditing(false); }} />}
      </SidePanel>
      <SidePanel open={!!scenario} onOpenChange={(v) => !v && setScenario(null)} center wide
        title={scenario?.name ?? ""} description={d.editable ? "Amounts are totals for the whole project." : undefined}>
        {scenario && <ScenarioForm key={scenario.id} token={token} opportunityId={id} scenario={scenario} readOnly={!d.editable}
          onCancel={() => setScenario(null)} onSaved={(x) => { set(x); setScenario(null); }} />}
      </SidePanel>
      <SidePanel open={adding} onOpenChange={setAdding} center title="Add scenario">
        {adding && <AddScenarioForm token={token} opportunityId={id} onCancel={() => setAdding(false)}
          onSaved={(x) => { set(x); setAdding(false); }} />}
      </SidePanel>
      <SidePanel open={!!confirm} onOpenChange={(v) => !v && setConfirm(null)} center
        title={confirm === "convert" ? "Convert to project" : "Ask for go / no-go"}
        description={confirm === "convert"
          ? "Creates the project with its type and phases, adds you to its team, and starts a draft budget from the base case's costs."
          : "Sends the opportunity to the go / no-go approvers in Approvals. It can't be changed while they decide."}>
        <div className="stack">
          {d.checks.length > 0 && confirm === "submit" && <Notice tone="info">{d.checks.length} check{d.checks.length === 1 ? "" : "s"} flagged; the approvers will see them.</Notice>}
          {act.isError && <Notice>{getApiError(act.error)}</Notice>}
          <div className="btn-row">
            <button type="button" className="btn btn-primary" disabled={act.isPending} onClick={() => confirm && act.mutate(confirm)}>
              {act.isPending ? <><Spinner />Working…</> : confirm === "convert" ? "Convert" : "Send for decision"}
            </button>
            <button type="button" className="btn btn-secondary" onClick={() => setConfirm(null)}>Cancel</button>
          </div>
        </div>
      </SidePanel>
    </>
  );
}

function OpportunityForm({ organization, token, current, onSaved, onCancel }: {
  organization: Organization; token: string; current?: Opportunity; onSaved: (d: DetailData) => void; onCancel: () => void;
}) {
  const members = useMembers(token, organization.id);
  const [f, setF] = useState({
    name: current?.name ?? "", opportunity_type: current?.opportunity_type ?? "vertical_residential",
    location: current?.location ?? "", estimated_units: current?.estimated_units?.toString() ?? "",
    expected_duration_months: current?.expected_duration_months?.toString() ?? "",
    land_area: current?.land_area?.toString() ?? "", land_area_unit: current?.land_area_unit ?? "acre",
    gross_floor_area_sqft: current?.gross_floor_area_sqft?.toString() ?? "",
    proposed_development_type: current?.proposed_development_type ?? "", source: current?.source ?? "",
    expected_decision_date: current?.expected_decision_date ?? "", owner_id: current?.owner_id ?? "",
    status: current?.status ?? "new", notes: current?.notes ?? "",
  });
  const put = (k: keyof typeof f) => (e: { target: { value: string } }) => setF({ ...f, [k]: e.target.value });
  const num = (v: string) => (v.trim() === "" ? null : Number(v));
  const text = (v: string) => (v.trim() === "" ? null : v.trim());
  const save = useMutation({
    mutationFn: async () => {
      const body: Record<string, unknown> = {
        name: f.name.trim(), opportunity_type: f.opportunity_type, location: text(f.location), estimated_units: num(f.estimated_units),
        expected_duration_months: num(f.expected_duration_months), land_area: num(f.land_area), land_area_unit: f.land_area_unit,
        gross_floor_area_sqft: num(f.gross_floor_area_sqft), proposed_development_type: text(f.proposed_development_type),
        source: text(f.source), expected_decision_date: text(f.expected_decision_date), owner_id: text(f.owner_id), notes: text(f.notes),
      };
      if (current) {
        if (f.status !== current.status) body.status = f.status;
        return (await api.patch<DetailData>(`/opportunities/${current.id}`, body, { headers: authHeaders(token) })).data;
      }
      return (await api.post<DetailData>("/opportunities", body, { headers: authHeaders(token) })).data;
    },
    onSuccess: onSaved,
  });
  const submit = (e: FormEvent) => { e.preventDefault(); save.mutate(); };

  return (
    <form className="stack" onSubmit={submit}>
      <div className="form-grid">
        <Field label="Name" value={f.name} maxLength={255} required onChange={put("name")} />
        <SelectField label="Type" value={f.opportunity_type} onChange={put("opportunity_type")}>
          {TYPES.map(([k, label]) => <option key={k} value={k}>{label}</option>)}
        </SelectField>
        <Field label="Location" value={f.location} onChange={put("location")} />
        <Field label="Proposed development" value={f.proposed_development_type} placeholder="e.g. 20 townhomes" onChange={put("proposed_development_type")} />
        <Field label="Units" type="number" min="0" value={f.estimated_units} onChange={put("estimated_units")} />
        <Field label="Construction (months)" type="number" min="1" max="240" value={f.expected_duration_months} onChange={put("expected_duration_months")} />
        <Field label="Land area" type="number" min="0" step="any" value={f.land_area} onChange={put("land_area")} />
        <SelectField label="Land area unit" value={f.land_area_unit} onChange={put("land_area_unit")}>
          <option value="acre">Acres</option><option value="sqft">Square feet</option><option value="sqm">Square meters</option><option value="hectare">Hectares</option>
        </SelectField>
        <Field label="Gross floor area (sq ft)" type="number" min="0" step="any" value={f.gross_floor_area_sqft} onChange={put("gross_floor_area_sqft")} />
        <Field label="Source" value={f.source} placeholder="Broker, direct, auction…" onChange={put("source")} />
        <Field label="Decision expected" type="date" value={f.expected_decision_date} onChange={put("expected_decision_date")} />
        <SelectField label="Owner" value={f.owner_id} onChange={put("owner_id")}>
          <option value="">{current ? "No owner" : "Me"}</option>
          {(members.data ?? []).map((m) => <option key={m.user_id} value={m.user_id}>{m.full_name || m.email}</option>)}
        </SelectField>
        {current && OPEN_STATUSES.includes(current.status) && (
          <SelectField label="Status" value={f.status} onChange={put("status")}>
            {OPEN_STATUSES.filter((s) => s !== "new" || current.status === "new")
              .map((s) => <option key={s} value={s}>{OPPORTUNITY_STATUS[s].label}</option>)}
          </SelectField>
        )}
      </div>
      <label className="field">
        <span className="field-label">Notes</span>
        <textarea className="input textarea" rows={3} value={f.notes} onChange={put("notes")} />
      </label>
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={!f.name.trim() || save.isPending}>
          {save.isPending ? <><Spinner />Saving…</> : current ? "Save" : "Add opportunity"}
        </button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
    </form>
  );
}

function ScenarioForm({ token, opportunityId, scenario, readOnly, onSaved, onCancel }: {
  token: string; opportunityId: string; scenario: Scenario; readOnly: boolean; onSaved: (d: DetailData) => void; onCancel: () => void;
}) {
  const all = [...COST_FIELDS, ...REVENUE_FIELDS, ...TIMING_FIELDS];
  const [name, setName] = useState(scenario.name);
  const [v, setV] = useState<Record<string, string>>(() => Object.fromEntries(all.map(([k]) => [k, String(scenario[k] ?? 0)])));
  const save = useMutation({
    mutationFn: async () => (await api.patch<DetailData>(`/opportunities/${opportunityId}/scenarios/${scenario.id}`,
      { name: name.trim(), ...Object.fromEntries(all.map(([k]) => [k, Number(v[k] || 0)])) }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  const submit = (e: FormEvent) => { e.preventDefault(); save.mutate(); };
  const group = (title: string, fields: readonly (readonly [string, string])[]) => (
    <fieldset className="stack">
      <legend className="field-label">{title}</legend>
      <div className="form-grid">
        {fields.map(([k, label]) => (
          <Field key={k} label={label} type="number" min="0" step="any" value={v[k]} disabled={readOnly}
            onChange={(e) => setV({ ...v, [k]: e.target.value })} />
        ))}
      </div>
    </fieldset>
  );

  return (
    <form className="stack" onSubmit={submit}>
      {scenario.kind !== "base" && <Field label="Name" value={name} maxLength={255} required disabled={readOnly} onChange={(e) => setName(e.target.value)} />}
      {group("Costs", COST_FIELDS)}
      {group("Revenue", REVENUE_FIELDS)}
      {group("Timing and finance", TIMING_FIELDS)}
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      <div className="btn-row">
        {!readOnly && <button type="submit" className="btn btn-primary" disabled={!name.trim() || save.isPending}>
          {save.isPending ? <><Spinner />Saving…</> : "Save"}
        </button>}
        <button type="button" className="btn btn-secondary" onClick={onCancel}>{readOnly ? "Close" : "Cancel"}</button>
      </div>
    </form>
  );
}

function AddScenarioForm({ token, opportunityId, onSaved, onCancel }: {
  token: string; opportunityId: string; onSaved: (d: DetailData) => void; onCancel: () => void;
}) {
  const [kind, setKind] = useState("worst");
  const [name, setName] = useState("");
  const save = useMutation({
    mutationFn: async () => (await api.post<DetailData>(`/opportunities/${opportunityId}/scenarios`,
      { kind, name: name.trim() || null }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  const submit = (e: FormEvent) => { e.preventDefault(); save.mutate(); };
  return (
    <form className="stack" onSubmit={submit}>
      <SelectField label="Scenario" value={kind} onChange={(e) => setKind(e.target.value)}>
        {SCENARIO_KINDS.map(([k, label]) => <option key={k} value={k}>{label}</option>)}
      </SelectField>
      <Field label="Name (optional)" value={name} maxLength={255} onChange={(e) => setName(e.target.value)} />
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={save.isPending}>{save.isPending ? <><Spinner />Adding…</> : "Add"}</button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
    </form>
  );
}
