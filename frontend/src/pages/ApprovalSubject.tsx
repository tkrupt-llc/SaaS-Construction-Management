import type { ApprovalSubject as Subject } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Detail } from "../components/ui";

type Line = NonNullable<Subject["budget_change"]>["to"];
const SOURCE = { client_instruction: "Client instruction", variation: "Variation", site_change: "Site change" };
const day = (value: string | null) => (value ? formatDate(`${value}T12:00:00`) : "—");

/** What the request is about, so the approver can decide without opening the project. */
export function ApprovalSubject({ subject, currency }: { subject: Subject; currency: string }) {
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
