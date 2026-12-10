import { useMutation } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ApprovalSubject as Subject } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Detail, Notice, StatusChip } from "../components/ui";
import { navigate } from "../lib/route";

type Line = NonNullable<Subject["budget_change"]>["to"];
const SOURCE = { client_instruction: "Client instruction", variation: "Variation", site_change: "Site change" };
const day = (value: string | null) => (value ? formatDate(`${value}T12:00:00`) : "—");

/** What the request is about, so the approver can decide without opening the project. */
export function ApprovalSubject({ subject, currency, token, runId, canOpenOpportunity }: {
  subject: Subject; currency: string; token?: string; runId?: string; canOpenOpportunity?: boolean;
}) {
  if (subject.invoice) return <InvoiceSubject subject={subject} invoice={subject.invoice} currency={currency} token={token} runId={runId} />;
  if (subject.opportunity) return <OpportunitySubject opportunity={subject.opportunity} canOpen={!!canOpenOpportunity} />;
  const money = (amount: number) => formatMoney(amount, currency);
  const { budget_change: change, budget, schedule, award, change_order: co } = subject;
  const line = (l: Line, sign: string) => (
    <>
      {l.label}
      <span className="cell-sub">
        {l.before !== undefined && l.after !== undefined
          ? `${money(l.before)} → ${money(l.after)}` : `${sign}${money(change?.amount ?? 0)}`}
      </span>
    </>
  );
  if (!subject.project_name && !change && !budget && !schedule && !award && !co) return null;

  return (
    <div>
      <h3 className="panel-section-title">Details</h3>
      <dl className="details">
        {subject.project_name && <Detail label="Project" value={subject.project_name} />}
        {change && (
          <>
            <Detail label="Reason" value={<span className="pre-line">{change.reason}</span>} />
            <Detail label="Source" value={SOURCE[change.source]} />
            <Detail label="Adds to" value={line(change.to, "+")} />
            <Detail label="Comes from" value={change.from
              ? <>{change.funding === "contingency" && "Contingency: "}{line(change.from, "−")}</> : "Additional funding"} />
            {change.total && (
              <Detail label="Total budget" value={change.total.before === change.total.after
                ? `${money(change.total.before)} (no change)` : `${money(change.total.before)} → ${money(change.total.after)}`} />
            )}
            <Detail label="Schedule effect" value={change.schedule_days === 0 ? "None"
              : `${change.schedule_days > 0 ? "+" : "−"}${Math.abs(change.schedule_days)} days`} />
          </>
        )}
        {award && (
          <>
            <Detail label="Bid package" value={award.package_name} />
            <Detail label="Vendor" value={award.vendor_name} />
            <Detail label="Amount" value={<>{money(award.amount)} {award.includes_tax ? "including tax" : "without tax"}
              <span className={`cell-sub${award.amount > award.budget ? " num-negative" : ""}`}>
                {award.amount === award.budget ? "On budget"
                  : `${money(Math.abs(award.amount - award.budget))} ${award.amount > award.budget ? "over" : "under"} the budget of ${money(award.budget)}`}
              </span></>} />
            {award.reason && <Detail label="Reason" value={<span className="pre-line">{award.reason}</span>} />}
            {award.exclusions && <Detail label="Exclusions" value={<span className="pre-line">{award.exclusions}</span>} />}
            {award.start_date && <Detail label="Earliest start" value={day(award.start_date)} />}
            {award.notes && <Detail label="Vendor notes" value={<span className="pre-line">{award.notes}</span>} />}
            <Detail label="Other bids" value={award.others.length === 0 ? "None" : award.others.map((o) => (
              <div key={o.vendor_name}>
                {o.vendor_name}: {money(o.total)}{!o.complete && " (not every line priced)"}
                {o.includes_tax !== award.includes_tax && (o.includes_tax ? " including tax" : " without tax")}
              </div>
            ))} />
            <Detail label="Tell other bidders" value={award.notify_others ? "Yes, once approved" : "No"} />
          </>
        )}
        {co && (
          <>
            <Detail label="Contract" value={`${co.contract_number}${co.contract_title ? ` · ${co.contract_title}` : ""}`} />
            <Detail label="Vendor" value={co.vendor_name} />
            <Detail label="Change" value={<>{co.amount > 0 ? "+" : ""}{money(co.amount)}
              {co.after !== null && <span className="cell-sub">Contract {money(co.contract_amount)} → {money(co.after)} (original {money(co.original_amount)})</span>}</>} />
            {co.schedule_days !== 0 && <Detail label="Schedule" value={`${co.schedule_days > 0 ? "+" : ""}${co.schedule_days} days${co.end_date ? `, from an end date of ${day(co.end_date)}` : ""}`} />}
            {co.description && <Detail label="Why" value={<span className="pre-line">{co.description}</span>} />}
          </>
        )}
        {budget && <Detail label="Total budget" value={money(budget.total)} />}
        {schedule && <Detail label="Tasks" value={String(schedule.tasks.length)} />}
        {schedule && <Detail label="Dates" value={`${day(schedule.start)} to ${day(schedule.end)}`} />}
      </dl>
      {budget && (
        <div className="table-wrap subject-table">
          <table className="table">
            <thead><tr><th>Budget line</th><th className="num">Amount</th></tr></thead>
            <tbody>
              {budget.lines.map((l) => (
                <tr key={l.id}>
                  <td>{l.label}{l.is_contingency && <span className="cell-sub">Contingency</span>}</td>
                  <td className="num">{money(l.amount)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {co && co.lines.length > 0 && (
        <div className="table-wrap subject-table">
          <table className="table">
            <thead><tr><th>Budget line</th><th className="num">Budget</th><th className="num">On contract</th><th className="num">Change</th><th className="num">After</th></tr></thead>
            <tbody>
              {co.lines.map((l) => (
                <tr key={l.label}>
                  <td>{l.label}</td><td className="num">{money(l.budget)}</td><td className="num">{money(l.on_contract)}</td>
                  <td className={`num${l.change < 0 ? " num-negative" : ""}`}>{l.change > 0 ? "+" : ""}{money(l.change)}</td>
                  <td className="num">{l.after === null ? "—" : money(l.after)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {award && award.pricing === "lines" && (
        <div className="table-wrap subject-table">
          <table className="table">
            <thead><tr><th>Budget line</th><th className="num">Budget</th><th className="num">Price</th></tr></thead>
            <tbody>
              {award.lines.map((l) => (
                <tr key={l.id}>
                  <td>{l.label}</td><td className="num">{money(l.budget)}</td>
                  <td className="num">{l.price === null ? <span className="num-negative">Not priced</span> : money(l.price)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {schedule && (
        <div className="table-wrap subject-table">
          <table className="table">
            <thead><tr><th>Task</th><th>Start</th><th>End</th><th>Last baseline end</th></tr></thead>
            <tbody>
              {schedule.tasks.map((t) => (
                <tr key={t.id}>
                  <td>{t.name}{t.phase_name && <span className="cell-sub">{t.phase_name}</span>}</td>
                  <td>{day(t.start_date)}</td><td>{day(t.end_date)}</td><td>{day(t.baseline_end)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}

/** Phase 9, task 4: what the approver checks on an invoice: the bill, the PDF and what each line allows. */
function InvoiceSubject({ subject, invoice: i, currency, token, runId }: {
  subject: Subject; invoice: NonNullable<Subject["invoice"]>; currency: string; token?: string; runId?: string;
}) {
  const money = (amount: number) => formatMoney(amount, currency);
  const release = i.invoice_type === "retention_release";
  const open = useMutation({
    mutationFn: async () => {
      const url = runId ? `/approvals/requests/${runId}/invoice-file` : `/projects/${i.project_id}/contracts/${i.contract_id}/invoices/${i.invoice_id}/file`;
      window.location.assign((await api.get<{ url: string }>(url, { headers: token ? authHeaders(token) : {} })).data.url);
    },
  });
  return (
    <div>
      <h3 className="panel-section-title">Details</h3>
      <dl className="details">
        {subject.project_name && <Detail label="Project" value={subject.project_name} />}
        <Detail label="Vendor" value={i.vendor_name} />
        <Detail label="Contract" value={`${i.contract_number}${i.contract_title ? ` · ${i.contract_title}` : ""} · ${money(i.contract_amount)}`} />
        <Detail label={release ? "Request" : "Invoice"} value={<>{i.invoice_number} <span className="cell-sub">{i.code} · {i.from} · dated {day(i.invoice_date)}</span></>} />
        {!release && <Detail label="Invoice PDF" value={i.file_name
          ? <button type="button" className="row-link" disabled={open.isPending || !token} onClick={() => open.mutate()}>{i.file_name}</button>
          : "None"} />}
        {release
          ? <Detail label="Retention to release" value={money(i.gross)} />
          : <Detail label="Work billed" value={money(i.gross)} />}
        {i.retention > 0 && <Detail label={`Retention held${i.retention_rate ? ` (${i.retention_rate}%)` : ""}`} value={`−${money(i.retention)}`} />}
        {i.tax > 0 && <Detail label="Tax" value={money(i.tax)} />}
        <Detail label="To be paid" value={<strong>{money(i.payable)}</strong>} />
        {i.due_date && <Detail label="Due" value={day(i.due_date)} />}
        <Detail label={release ? "Billed and approved" : "Approved before"} value={`${money(i.billed_before)} of ${money(i.contract_amount)}`} />
        {i.notes && <Detail label={release ? "Notes" : "Vendor notes"} value={<span className="pre-line">{i.notes}</span>} />}
      </dl>
      {open.isError && <Notice>{getApiError(open.error)}</Notice>}
      {i.lines.length > 0 && <div className="table-wrap subject-table">
        <table className="table">
          <thead><tr><th>Line</th><th className="num">On contract</th><th className="num">Billable now</th><th className="num">This invoice</th></tr></thead>
          <tbody>
            {i.lines.map((l) => (
              <tr key={l.label}>
                <td>{l.label}{l.has_milestones && <span className="cell-sub">Billable as milestones are done</span>}</td>
                <td className="num">{money(l.line_amount)}</td><td className="num">{money(l.billable)}</td>
                <td className="num">{money(l.amount)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>}
    </div>
  );
}

function OpportunitySubject({ opportunity: o, canOpen }: { opportunity: NonNullable<Subject["opportunity"]>; canOpen: boolean }) {
  const money = (n: number | null | undefined) => (n == null ? "—" : formatMoney(n, o.currency));
  const pct = (n: number | null | undefined) => (n == null ? "—" : `${Number(n).toFixed(1)}%`);
  return (
    <div className="stack">
      <h3 className="panel-section-title">Details</h3>
      <dl className="details">
        <Detail label="Opportunity" value={canOpen
          ? <button type="button" className="link-btn" onClick={() => navigate(`/opportunities/${o.id}`)}>{o.name}</button> : o.name} />
        <Detail label="Type" value={[o.type_label, o.location].filter(Boolean).join(" · ")} />
        {o.estimated_units != null && <Detail label="Units" value={o.estimated_units} />}
        {o.base && <>
          <Detail label="Total cost" value={money(o.base.total_development_cost)} />
          <Detail label="Revenue" value={money(o.base.gross_development_value)} />
          <Detail label="Net profit" value={`${money(o.base.net_profit)} (${pct(o.base.margin_pct)} margin)`} />
          <Detail label="IRR" value={pct(o.base.irr_pct)} />
          <Detail label="Peak cash needed" value={money(o.base.peak_cash_requirement)} />
        </>}
      </dl>
      {o.scenarios.length > 1 && (
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Scenario</th><th className="num">Net profit</th><th className="num">Margin</th><th className="num">IRR</th></tr></thead>
            <tbody>
              {o.scenarios.map((s) => (
                <tr key={s.name}><td>{s.name}</td><td className="num">{money(s.net_profit)}</td>
                  <td className="num">{pct(s.margin_pct)}</td><td className="num">{pct(s.irr_pct)}</td></tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {o.checks.length > 0 && (
        <ul className="check-list">
          {o.checks.map((c) => (
            <li key={c.key}><StatusChip tone={c.level === "problem" ? "red" : "amber"}>{c.level === "problem" ? "Problem" : "Warning"}</StatusChip> {c.message}</li>
          ))}
        </ul>
      )}
    </div>
  );
}
