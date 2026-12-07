import { useState, type ReactNode } from "react";
import { useQuery } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ContractStatus, type InvoiceStatus, type Organization, type ProjectReport as Report } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { CashFlowChart } from "../components/Dashboard";
import { INVOICE_STATUS } from "../components/Invoices";
import { Field, Notice, Spinner } from "../components/ui";
import { CONTRACT_STATUS } from "./ProjectContractsTab";
import { downloadFile } from "./CostCodesPage";

const iso = (d: Date) => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;

/** Task 10.2: a one-page project report for an owner or lender. The browser prints it or saves it as a PDF. */
export function ProjectReport({ organization, token, projectId, onBack }: {
  organization: Organization; token: string; projectId: string; onBack: () => void;
}) {
  const now = new Date();
  const [start, setStart] = useState(iso(new Date(now.getFullYear(), now.getMonth(), 1)));
  const [end, setEnd] = useState(iso(now));
  const query = useQuery({
    queryKey: ["project-report", organization.id, projectId, start, end],
    queryFn: async () => (await api.get<Report>(`/projects/${projectId}/report`,
      { headers: authHeaders(token), params: { start: start || undefined, end: end || undefined } })).data,
  });
  const [exportError, setExportError] = useState<string | null>(null);
  const r = query.data;
  const fileName = `${(r?.project.name ?? "project").replace(/[^A-Za-z0-9]+/g, "-").replace(/^-|-$/g, "") || "project"}-${iso(now)}.xlsx`;
  const exportExcel = () => downloadFile(`/projects/${projectId}/export.xlsx`, token, fileName)
    .then(() => setExportError(null), (e) => setExportError(getApiError(e)));

  return (
    <div className="report-page">
      <div className="report-toolbar no-print">
        <button type="button" className="btn btn-ghost" onClick={onBack}>← Back to the project</button>
        <Field label="From" type="date" value={start} max={end || undefined} onChange={(e) => setStart(e.target.value)} />
        <Field label="To" type="date" value={end} min={start || undefined} onChange={(e) => setEnd(e.target.value)} />
        <div className="page-actions">
          <button type="button" className="btn btn-secondary" onClick={exportExcel}>Download Excel</button>
          <button type="button" className="btn btn-primary" disabled={!r} onClick={() => window.print()}>Print or save as PDF</button>
        </div>
      </div>
      {exportError && <div className="no-print"><Notice>{exportError}</Notice></div>}
      {query.isLoading && <Spinner />}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {r && <ReportBody r={r} currency={r.currency ?? organization.currency} />}
    </div>
  );
}

function ReportBody({ r, currency }: { r: Report; currency: string }) {
  const money = (n: number | null | undefined) => formatMoney(n, currency);
  const m = r.money;
  const period = r.from && r.to ? `${formatDate(r.from)} to ${formatDate(r.to)}` : "All dates";
  const total = <T,>(rows: T[], key: keyof T) => rows.reduce((s, x) => s + Number(x[key] ?? 0), 0);
  const over = m.variance < 0;

  return (
    <article className="report">
      <header className="report-head">
        <div>
          <p className="report-org">{r.organization}</p>
          <h1>{r.project.name}</h1>
          <p>{[r.project.address, r.project.client && `Client: ${r.project.client}`].filter(Boolean).join(" · ")}</p>
        </div>
        <div className="report-meta">
          <p><strong>Project report</strong></p>
          <p>Period: {period}</p>
          <p>Figures as of {formatDate(r.today)}</p>
        </div>
      </header>

      <Section title="Summary">
        <div className="report-summary">
          <Figure label="Current budget" value={money(m.budget)} sub={m.original_budget !== m.budget ? `Original ${money(m.original_budget)}` : null} />
          <Figure label="Committed" value={money(m.committed)} sub={`${m.percent_committed}% of budget`} />
          <Figure label="Forecast at completion" value={money(m.forecast)}
            sub={m.has_budget ? (over ? `${money(-m.variance)} over budget` : `${money(m.variance)} under budget`) : null} danger={over} />
          <Figure label="Approved cost" value={money(m.approved_cost)} />
          <Figure label="Paid" value={money(m.paid)} />
          <Figure label="Approved, not yet paid" value={money(m.payables)} />
          <Figure label="Retention held" value={money(m.retention_held)} />
          <Figure label="Cost to complete" value={money(m.cost_to_complete)} />
        </div>
      </Section>

      <Section title="Budget by cost code" empty={!r.budget.length && "No approved budget yet."}>
        <table className="report-table">
          <thead><tr><th>Cost code</th><th className="num">Original</th><th className="num">Changes</th><th className="num">Budget</th>
            <th className="num">Committed</th><th className="num">Approved</th><th className="num">Paid</th>
            <th className="num">Forecast</th><th className="num">Variance</th></tr></thead>
          <tbody>
            {r.budget.map((b) => (
              <tr key={b.cost_code}>
                <td>{b.cost_code} {b.name}</td><td className="num">{money(b.original)}</td><td className="num">{money(b.changes)}</td>
                <td className="num">{money(b.budget)}</td><td className="num">{money(b.committed)}</td><td className="num">{money(b.approved)}</td>
                <td className="num">{money(b.paid)}</td><td className="num">{money(b.forecast)}</td>
                <td className={`num${b.variance < 0 ? " danger" : ""}`}>{money(b.variance)}</td>
              </tr>
            ))}
          </tbody>
          <tfoot><tr><td>Total</td>
            {(["original", "changes", "budget", "committed", "approved", "paid", "forecast", "variance"] as const).map((k) => (
              <td key={k} className="num">{money(total(r.budget, k))}</td>))}
          </tr></tfoot>
        </table>
      </Section>

      <Section title="Cash flow">
        <CashFlowChart months={m.cash_flow} currency={currency} />
      </Section>

      <Section title="Contracts" empty={!r.contracts.length && "No signed contracts yet."}>
        <table className="report-table">
          <thead><tr><th>Contract</th><th>Vendor</th><th>Status</th><th className="num">Value</th><th className="num">Billed</th>
            <th className="num">% billed</th><th className="num">Retention held</th><th className="num">Paid</th></tr></thead>
          <tbody>
            {r.contracts.map((c) => (
              <tr key={c.number}>
                <td>{c.number}{c.title ? ` · ${c.title}` : ""}</td><td>{c.vendor}</td>
                <td>{CONTRACT_STATUS[c.status as ContractStatus]?.label ?? c.status}</td>
                <td className="num">{money(c.value)}{c.value !== c.original && <div className="report-sub">Original {money(c.original)}</div>}</td>
                <td className="num">{money(c.billed)}</td><td className="num">{c.percent_billed}%</td>
                <td className="num">{money(c.retention_held)}</td><td className="num">{money(c.paid)}</td>
              </tr>
            ))}
          </tbody>
          <tfoot><tr><td colSpan={3}>Total</td><td className="num">{money(total(r.contracts, "value"))}</td>
            <td className="num">{money(total(r.contracts, "billed"))}</td><td />
            <td className="num">{money(total(r.contracts, "retention_held"))}</td><td className="num">{money(total(r.contracts, "paid"))}</td></tr></tfoot>
        </table>
      </Section>

      <Section title="Changes approved in the period" empty={!r.changes.length && "None in this period."}>
        <table className="report-table">
          <thead><tr><th>Approved</th><th>Change</th><th>Title</th><th>Detail</th><th className="num">Amount</th></tr></thead>
          <tbody>
            {r.changes.map((c) => (
              <tr key={c.kind + c.number}><td>{formatDate(c.date)}</td><td>{c.kind} {c.number}</td><td>{c.title}</td>
                <td>{c.detail}</td><td className="num">{money(c.amount)}</td></tr>
            ))}
          </tbody>
        </table>
      </Section>

      <Section title="Invoices in the period" empty={!r.invoices.length && "None in this period."}>
        <table className="report-table">
          <thead><tr><th>Invoice</th><th>Vendor</th><th>Date</th><th>Status</th><th className="num">Gross</th>
            <th className="num">Retention</th><th className="num">Payable</th><th className="num">Paid</th></tr></thead>
          <tbody>
            {r.invoices.map((i) => (
              <tr key={i.number}>
                <td>{i.number}<div className="report-sub">{i.contract} · {i.vendor_number}</div></td><td>{i.vendor}</td>
                <td>{formatDate(i.date)}</td><td>{INVOICE_STATUS[i.status as InvoiceStatus]?.label ?? i.status}</td>
                <td className="num">{money(i.gross)}</td><td className="num">{money(i.retention)}</td>
                <td className="num">{money(i.payable)}</td><td className="num">{money(i.paid)}</td>
              </tr>
            ))}
          </tbody>
          <tfoot><tr><td colSpan={4}>Total</td>
            {(["gross", "retention", "payable", "paid"] as const).map((k) => <td key={k} className="num">{money(total(r.invoices, k))}</td>)}
          </tr></tfoot>
        </table>
      </Section>

      <Section title="Payments in the period" empty={!r.payments.length && "None in this period."}>
        <table className="report-table">
          <thead><tr><th>Date</th><th>Vendor</th><th>Invoice</th><th>Reference</th><th className="num">Amount</th></tr></thead>
          <tbody>
            {r.payments.map((p, n) => (
              <tr key={n}><td>{formatDate(p.date)}</td><td>{p.vendor}</td><td>{p.invoice} · {p.contract}</td>
                <td>{p.reference ?? "—"}</td><td className="num">{money(p.amount)}</td></tr>
            ))}
          </tbody>
          <tfoot><tr><td colSpan={4}>Total</td><td className="num">{money(total(r.payments, "amount"))}</td></tr></tfoot>
        </table>
      </Section>

      <Section title="Late items" empty={!r.late.length && "Nothing is late."}>
        <table className="report-table">
          <thead><tr><th>Item</th><th>Due</th><th className="num">Days late</th><th className="num">Amount</th></tr></thead>
          <tbody>
            {r.late.map((l, n) => (
              <tr key={n}><td>{l.kind}: {l.name}</td><td>{formatDate(l.due)}</td><td className="num">{l.days_late}</td>
                <td className="num">{l.amount === null ? "—" : money(l.amount)}</td></tr>
            ))}
          </tbody>
        </table>
      </Section>
    </article>
  );
}

function Section({ title, empty, children }: { title: string; empty?: string | false; children: ReactNode }) {
  return (
    <section className="report-section">
      <h2>{title}</h2>
      {empty ? <p className="report-empty">{empty}</p> : children}
    </section>
  );
}

function Figure({ label, value, sub, danger }: { label: string; value: string; sub?: string | null; danger?: boolean }) {
  return (
    <div className="report-figure">
      <span>{label}</span>
      <strong className={danger ? "danger" : undefined}>{value}</strong>
      {sub && <small>{sub}</small>}
    </div>
  );
}
