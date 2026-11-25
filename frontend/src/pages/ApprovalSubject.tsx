import type { ApprovalSubject as Subject } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Detail } from "../components/ui";

type Line = NonNullable<Subject["budget_change"]>["to"];
const SOURCE = { client_instruction: "Client instruction", variation: "Variation", site_change: "Site change" };
const day = (value: string | null) => (value ? formatDate(`${value}T12:00:00`) : "—");

/** What the request is about, so the approver can decide without opening the project. */
export function ApprovalSubject({ subject, currency }: { subject: Subject; currency: string }) {
  const money = (amount: number) => formatMoney(amount, currency);
  const { budget_change: change, budget, schedule } = subject;
  const line = (l: Line, sign: string) => (
    <>
      {l.label}
      <span className="cell-sub">
        {l.before !== undefined && l.after !== undefined
          ? `${money(l.before)} → ${money(l.after)}` : `${sign}${money(change?.amount ?? 0)}`}
      </span>
    </>
  );
  if (!subject.project_name && !change && !budget && !schedule) return null;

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
