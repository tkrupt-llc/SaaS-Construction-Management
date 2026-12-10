import { useQuery } from "@tanstack/react-query";
import { api, authHeaders, type CashFlowMonth, type Organization, type Portfolio, type ProjectDashboard as Dash } from "../lib/api";
import { MONTHS, formatMoney } from "../lib/format";
import { navigate } from "../lib/route";
import { downloadFile } from "../pages/CostCodesPage";
import { Card, Notice, Spinner, StatusChip } from "./ui";

/** Task 10.1: the organization's projects in one table, for Home and Pending tasks. */
export function usePortfolio(organization: Organization, token: string) {
  return useQuery({
    queryKey: ["portfolio", organization.id],
    queryFn: async () => (await api.get<Portfolio>("/portfolio", { headers: authHeaders(token) })).data,
  });
}

const monthLabel = (m: string) => MONTHS[Number(m.slice(5, 7)) - 1].slice(0, 3);

/** Cash out by month: paid bars for past months, lighter expected bars from this month on. This month
 *  stacks what is already paid (solid) under what is still expected (light). */
export function CashFlowChart({ months, currency }: { months: CashFlowMonth[]; currency: string }) {
  const value = (m: CashFlowMonth) => (m.paid ?? 0) + (m.paid_so_far ?? 0) + (m.expected ?? 0);
  const max = Math.max(...months.map(value), 1);
  const w = 720, h = 200, top = 24, base = 160, step = w / months.length, bar = step * 0.56;
  const money = (n: number) => formatMoney(n, currency);
  if (months.every((m) => value(m) === 0)) {
    return <p className="field-hint">No payments yet, and nothing due with a date.</p>;
  }
  return (
    <div className="cash-flow">
      <svg viewBox={`0 0 ${w} ${h}`} role="img" aria-label="Cash out by month: paid, then expected">
        <line x1="0" x2={w} y1={base} y2={base} className="cf-axis" />
        {months.map((m, i) => {
          const paid = (m.paid ?? 0) + (m.paid_so_far ?? 0);
          const due = m.expected ?? 0;
          const scale = (n: number) => (n > 0 ? Math.max(Math.round((n / max) * (base - top)), 2) : 0);
          const paidH = scale(paid), dueH = scale(due);
          const x = i * step + (step - bar) / 2;
          const label = `${monthLabel(m.month)} ${m.month.slice(0, 4)}`;
          const tip = m.expected !== null
            ? `${label}: ${money(due)} expected${paid ? `, ${money(paid)} paid so far` : ""}`
            : `${label}: ${money(paid)} paid`;
          return (
            <g key={m.month}>
              <title>{tip}</title>
              {paidH > 0 && <rect x={x} y={base - paidH} width={bar} height={paidH} rx="3" className="cf-paid" />}
              {dueH > 0 && <rect x={x} y={base - paidH - dueH} width={bar} height={dueH} rx="3" className="cf-expected" />}
              <text x={x + bar / 2} y={base + 18} textAnchor="middle" className="cf-label">{monthLabel(m.month)}</text>
            </g>
          );
        })}
        <text x="0" y="14" className="cf-label">{money(max)}</text>
      </svg>
      <div className="cf-key">
        <span><i className="cf-paid" />Paid</span>
        <span><i className="cf-expected" />Expected: approved invoices and milestones, by due date</span>
      </div>
    </div>
  );
}

function Tile({ label, value, sub, tone }: { label: string; value: string; sub?: string | null; tone?: "red" }) {
  return (
    <div className="money-tile">
      <span className="stat-label">{label}</span>
      <span className={`money-value${tone === "red" ? " danger" : ""}`}>{value}</span>
      {sub && <span className="cell-sub">{sub}</span>}
    </div>
  );
}

/** Task 10.1: a project's money and cash flow, at the top of its Overview tab. */
export function ProjectDashboard({ organization, token, projectId }: { organization: Organization; token: string; projectId: string }) {
  const query = useQuery({
    queryKey: ["project-dashboard", organization.id, projectId],
    queryFn: async () => (await api.get<Dash>(`/projects/${projectId}/dashboard`, { headers: authHeaders(token) })).data,
  });
  const d = query.data;
  if (query.isLoading) return <Card title="Money"><Spinner /></Card>;
  if (!d) return null;
  const money = (n: number) => formatMoney(n, organization.currency);
  const over = d.variance < 0;
  return (
    <div className="stack">
      {d.over_alert && (
        <Notice>Forecast is {d.variance_percent}% over budget, past your alert level of {d.alert_percent}%. Check the Budget tab.</Notice>
      )}
      <Card title="Money" description={d.has_budget ? "From the approved budget, signed contracts and their invoices." : "Approve a budget to see forecast and variance."}>
        <div className="money-tiles">
          <Tile label="Budget" value={money(d.budget)} sub={d.original_budget !== d.budget ? `Original ${money(d.original_budget)}` : null} />
          <Tile label="Committed" value={money(d.committed)} sub={`${d.percent_committed}% · ${money(d.uncommitted)} uncommitted`} />
          <Tile label="Forecast at completion" value={money(d.forecast)} tone={over ? "red" : undefined}
            sub={d.has_budget ? (over ? `${money(-d.variance)} over budget` : `${money(d.variance)} under budget`) : null} />
          <Tile label="Cost to complete" value={money(d.cost_to_complete)} sub="Forecast less approved cost" />
          <Tile label="In review" value={money(d.in_review)} sub={`${d.in_review_count} invoice${d.in_review_count === 1 ? "" : "s"}`} />
          <Tile label="Approved cost" value={money(d.approved_cost)} />
          <Tile label="Paid" value={money(d.paid)} />
          <Tile label="To pay" value={money(d.payables)} tone={d.overdue_count ? "red" : undefined}
            sub={d.overdue_count ? `${money(d.overdue_amount)} overdue` : "Approved, not yet paid"} />
          <Tile label="Retention held" value={money(d.retention_held)} />
          <Tile label="Pending change orders" value={money(d.pending_change_amount)} sub={`${d.pending_change_orders} waiting for a decision`} />
          <Tile label="Late tasks" value={String(d.late_tasks)} tone={d.late_tasks ? "red" : undefined} sub="Past their end date" />
        </div>
      </Card>
      <Card title="Cash flow" description="Paid in the last six months, and what is expected over the next six.">
        <CashFlowChart months={d.cash_flow} currency={organization.currency} />
      </Card>
    </div>
  );
}

/** Home: the portfolio's money in a few figures, across every project the member can see. */
export function PortfolioTotals({ organization, token }: { organization: Organization; token: string }) {
  const p = usePortfolio(organization, token).data;
  if (!p?.projects.length) return null;
  const money = (n: number) => formatMoney(n, organization.currency);
  const sum = (key: "budget" | "committed" | "forecast" | "paid" | "payables" | "overdue_amount" | "in_review" | "retention_held") =>
    p.projects.reduce((s, r) => s + Number(r[key] ?? 0), 0);
  const variance = sum("budget") - sum("forecast");
  const overdue = sum("overdue_amount");
  return (
    <div className="money-tiles">
      <Tile label="Budget" value={money(sum("budget"))} sub={`${p.projects.length} project${p.projects.length === 1 ? "" : "s"}`} />
      <Tile label="Committed" value={money(sum("committed"))}
        sub={sum("budget") > 0 ? `${Math.round((sum("committed") / sum("budget")) * 100)}% of budget` : null} />
      <Tile label="Forecast at completion" value={money(sum("forecast"))} tone={variance < 0 ? "red" : undefined}
        sub={variance < 0 ? `${money(-variance)} over budget` : `${money(variance)} under budget`} />
      <Tile label="Paid" value={money(sum("paid"))} sub={`${money(sum("retention_held"))} retention held`} />
      <Tile label="To pay" value={money(sum("payables"))} tone={overdue > 0 ? "red" : undefined}
        sub={overdue > 0 ? `${money(overdue)} overdue` : "Approved, not yet paid"} />
      <Tile label="In review" value={money(sum("in_review"))} sub="Invoices waiting for approval" />
    </div>
  );
}

/** Task 10.1: every project the member can see, on Home. Replaces the Budget health card. */
export function PortfolioCard({ organization, token }: { organization: Organization; token: string }) {
  const query = usePortfolio(organization, token);
  const p = query.data;
  if (!p?.projects.length) return null;
  const money = (n: number) => formatMoney(n, organization.currency);
  const sum = (key: "budget" | "forecast" | "paid" | "overdue_amount" | "pending_change_amount") =>
    p.projects.reduce((s, r) => s + Number(r[key]), 0);
  const flagged = p.projects.filter((r) => r.over_alert).length;
  return (
    <Card title="Portfolio" flush
      actions={<button type="button" className="btn btn-ghost" onClick={() => void downloadFile("/portfolio/export.xlsx", token, "portfolio.xlsx")}>Download Excel</button>}
      description={`${p.projects.length} project${p.projects.length === 1 ? "" : "s"}${flagged ? `; ${flagged} over your ${p.alert_percent}% alert level` : ""}.`}>
      <div className="table-wrap">
        <table className="table">
          <thead>
            <tr>
              <th>Project</th><th className="num">Budget</th><th className="num">Forecast</th><th className="num">Variance</th>
              <th className="num">Committed</th><th className="num">Paid</th><th className="num">In review</th>
              <th className="num">Overdue</th><th className="num">Pending changes</th><th className="num">Late tasks</th>
            </tr>
          </thead>
          <tbody>
            {p.projects.map((r) => (
              <tr key={r.project_id}>
                <td>
                  <button type="button" className="row-link" onClick={() => navigate(`/projects/${r.project_id}`)}>{r.project_name}</button>
                  {r.over_alert && <> <StatusChip tone="red">Over budget</StatusChip></>}
                </td>
                <td className="num">{r.has_budget ? money(r.budget) : "—"}</td>
                <td className="num">{r.has_budget ? money(r.forecast) : "—"}</td>
                <td className={`num${r.variance_percent > 0 ? " danger" : ""}`}>{r.has_budget ? `${r.variance_percent > 0 ? "+" : ""}${r.variance_percent}%` : "—"}</td>
                <td className="num">{r.has_budget ? `${r.percent_committed}%` : "—"}</td>
                <td className="num">{money(r.paid)}</td>
                <td className="num">{r.in_review_count || "—"}</td>
                <td className={`num${r.overdue_count ? " danger" : ""}`}>{r.overdue_count ? money(r.overdue_amount) : "—"}</td>
                <td className="num">{r.pending_change_orders ? money(r.pending_change_amount) : "—"}</td>
                <td className={`num${r.late_tasks ? " danger" : ""}`}>{r.late_tasks || "—"}</td>
              </tr>
            ))}
            <tr className="budget-total">
              <td>Total</td><td className="num">{money(sum("budget"))}</td><td className="num">{money(sum("forecast"))}</td>
              <td /><td /><td className="num">{money(sum("paid"))}</td><td />
              <td className="num">{sum("overdue_amount") ? money(sum("overdue_amount")) : "—"}</td>
              <td className="num">{sum("pending_change_amount") ? money(sum("pending_change_amount")) : "—"}</td><td />
            </tr>
          </tbody>
        </table>
      </div>
      <div className="card-section">
        <h3 className="section-title">Cash flow, all projects</h3>
        <CashFlowChart months={p.cash_flow} currency={organization.currency} />
      </div>
    </Card>
  );
}
