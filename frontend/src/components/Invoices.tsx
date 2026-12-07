import { useState, type FormEvent } from "react";
import type { BillingLine, ContractInvoice, InvoiceStatus } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Detail, Field, Notice, Spinner, StatusChip, type ChipTone } from "./ui";

/** Phase 9, task 3: the invoice form and list, shared by the vendor's link page and the team's contract page. */

export const INVOICE_STATUS: Record<InvoiceStatus, { label: string; tone: ChipTone }> = {
  submitted: { label: "In review", tone: "blue" },
  revision_requested: { label: "Changes requested", tone: "amber" },
  on_hold: { label: "On hold", tone: "amber" },
  approved_for_payment: { label: "Approved", tone: "green" },
  partially_paid: { label: "Partly paid", tone: "green" },
  paid: { label: "Paid", tone: "green" },
  rejected: { label: "Rejected", tone: "red" },
  cancelled: { label: "Cancelled", tone: "grey" },
};

const day = (iso: string | null) => (iso ? formatDate(`${iso.slice(0, 10)}T12:00:00`) : "—");
const round2 = (n: number) => Math.round(n * 100) / 100;
const today = () => {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};

export function InvoiceForm({ billing, currency, retentionRate, pending, error, onSubmit, onCancel, submitLabel }: {
  billing: BillingLine[]; currency: string; retentionRate: number | null; pending: boolean; error: string | null;
  onSubmit: (form: FormData) => void; onCancel?: () => void; submitLabel: string;
}) {
  const money = (n: number) => formatMoney(n, currency);
  // Each line takes either the % complete to date or this invoice's amount; typing one fills the other.
  const [values, setValues] = useState<Record<string, { pct: string; amount: string }>>({});
  const [number, setNumber] = useState("");
  const [date, setDate] = useState(today());
  const [tax, setTax] = useState("");
  const [notes, setNotes] = useState("");
  const [file, setFile] = useState<File | null>(null);

  const amountOf = (l: BillingLine) => round2(Number(values[l.line_id]?.amount || 0));
  // % complete to date: this invoice is that share of the line less what was billed before.
  const setPct = (l: BillingLine, pct: string) => {
    const amount = pct === "" ? "" : String(Math.max(round2((l.amount * Number(pct)) / 100 - l.billed), 0));
    setValues({ ...values, [l.line_id]: { pct, amount } });
  };
  const setAmount = (l: BillingLine, amount: string) => {
    const pct = amount === "" || !l.amount ? "" : String(Math.round(((l.billed + Number(amount)) / l.amount) * 10000) / 100);
    setValues({ ...values, [l.line_id]: { pct, amount } });
  };
  const chosen = billing.map((l) => ({ line: l, amount: amountOf(l) })).filter((x) => x.amount > 0);
  const over = chosen.filter((x) => x.amount > x.line.can_bill + 0.001);
  const gross = round2(chosen.reduce((s, x) => s + x.amount, 0));
  const retention = round2((gross * (retentionRate ?? 0)) / 100);
  const taxAmount = round2(Number(tax || 0));
  const missing = [
    chosen.length === 0 && "an amount on at least one line",
    over.length > 0 && "amounts within what can be billed",
    !number.trim() && "the invoice number",
    !date && "the invoice date",
    !file && "the invoice PDF",
  ].filter(Boolean) as string[];
  const ready = missing.length === 0;

  const submit = (e: FormEvent) => {
    e.preventDefault();
    if (!ready || !file) return;
    const form = new FormData();
    form.append("data", JSON.stringify({
      invoice_number: number.trim(), invoice_date: date, tax_amount: taxAmount, notes: notes.trim(),
      lines: chosen.map((x) => ({ line_id: x.line.line_id, amount: x.amount })),
    }));
    form.append("file", file);
    onSubmit(form);
  };

  return (
    <form className="stack" onSubmit={submit}>
      <p className="field-hint">Enter the % complete to date or the amount for this invoice on each line; the other fills in.</p>
      <div className="table-wrap">
        <table className="table">
          <thead>
            <tr><th>Line</th><th className="num">Contract</th><th className="num">Billed</th><th className="num">Can bill now</th>
              <th className="num">% complete to date</th><th className="num">This invoice</th></tr>
          </thead>
          <tbody>
            {billing.map((l) => {
              const amount = amountOf(l);
              const bad = amount > l.can_bill + 0.001;
              return (
                <tr key={l.line_id}>
                  <td>{l.label}{l.has_milestones && <span className="cell-sub">
                    {l.can_bill > 0 ? `Billable as milestones are done: ${money(l.billable)}` : "Locked until a milestone is marked done"}</span>}</td>
                  <td className="num">{money(l.amount)}</td>
                  <td className="num">{money(l.billed)}</td>
                  <td className="num">{money(l.can_bill)}</td>
                  <td className="num">
                    <input className="input input-num" type="number" min="0" max="100" step="any" disabled={l.can_bill <= 0}
                      aria-label={`${l.label} % complete to date`} placeholder={l.amount ? `${Math.round((l.billed / l.amount) * 100)}%` : ""}
                      value={values[l.line_id]?.pct ?? ""} onChange={(e) => setPct(l, e.target.value)} />
                  </td>
                  <td className="num">
                    <input className="input input-num" type="number" min="0" step="0.01" disabled={l.can_bill <= 0}
                      aria-label={`${l.label} this invoice`} value={values[l.line_id]?.amount ?? ""}
                      onChange={(e) => setAmount(l, e.target.value)} />
                    {bad && <span className="field-error">Up to {money(l.can_bill)}</span>}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      <div className="form-grid">
        <Field label="Invoice number" value={number} maxLength={100} required placeholder="Your own number"
          onChange={(e) => setNumber(e.target.value)} />
        <Field label="Invoice date" type="date" value={date} max={today()} required onChange={(e) => setDate(e.target.value)} />
        <Field label="Tax (optional)" type="number" min="0" step="0.01" value={tax} onChange={(e) => setTax(e.target.value)} />
        <label className="field">
          <span className="field-label">Invoice PDF</span>
          <input className="input" type="file" accept="application/pdf,.pdf" required onChange={(e) => setFile(e.target.files?.[0] ?? null)} />
        </label>
      </div>
      <label className="field">
        <span className="field-label">Notes (optional)</span>
        <textarea className="input textarea" rows={2} maxLength={5000} value={notes} onChange={(e) => setNotes(e.target.value)} />
      </label>
      <dl className="details">
        <Detail label="Work billed" value={money(gross)} />
        {!!retentionRate && <Detail label={`Retention held (${retentionRate}%)`} value={`−${money(retention)}`} />}
        {!!taxAmount && <Detail label="Tax" value={money(taxAmount)} />}
        <Detail label="To be paid" value={<strong>{money(gross - retention + taxAmount)}</strong>} />
      </dl>
      {error && <Notice>{error}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={!ready || pending}>
          {pending ? <><Spinner />Sending…</> : submitLabel}
        </button>
        {onCancel && <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>}
      </div>
      {!ready && <p className="field-hint">To send, add {missing.join(", ")}.</p>}
    </form>
  );
}

/** What happens next for an invoice, told to the team or to the vendor. */
export function invoiceNext(i: ContractInvoice, money: (n: number) => string, team?: boolean): string | null {
  switch (i.status) {
    case "submitted":
      return team ? null : "Next: we review it";
    case "on_hold":
      return team ? "Next: the approver takes it off hold" : "Next: it is on hold; we will be in touch";
    case "revision_requested":
      return team ? "Next: the vendor sends a corrected invoice" : "Next: send a corrected invoice";
    case "approved_for_payment":
      return `Next: payment${i.due_date ? ` due ${day(i.due_date)}` : ""}`;
    case "partially_paid":
      return `Next: ${money(Math.max(i.payable - i.paid, 0))} left to pay`;
    default:
      return null;
  }
}

export function InvoiceTable({ invoices, currency, onOpen, opening, team }: {
  invoices: ContractInvoice[]; currency: string; onOpen: (id: string) => void; opening: boolean; team?: boolean;
}) {
  const money = (n: number) => formatMoney(n, currency);
  if (invoices.length === 0) return <p className="field-hint padded">No invoices yet.</p>;
  return (
    <div className="table-wrap">
      <table className="table">
        <thead>
          <tr><th>Invoice</th><th>Date</th><th className="num">Work billed</th><th className="num">Retention</th>
            <th className="num">To be paid</th><th className="num">Paid</th><th>Status</th></tr>
        </thead>
        <tbody>
          {invoices.map((i) => (
            <tr key={i.id}>
              <td>
                {i.file_name
                  ? <button type="button" className="row-link" disabled={opening} onClick={() => onOpen(i.id)}>{i.invoice_number}</button>
                  : i.invoice_number}
                <span className="cell-sub">{i.code}{i.invoice_type === "retention_release" ? " · Retention release"
                  : team && (i.entered_by ? ` · entered by ${i.entered_by}` : i.submitted_by ? ` · from ${i.submitted_by}` : "")}</span>
                <span className="cell-sub">{i.lines.map((l) => `${l.label} ${money(l.amount)}`).join(" · ")}</span>
                {i.notes && <span className="cell-sub">{i.notes}</span>}
              </td>
              <td>{day(i.invoice_date)}</td>
              <td className="num">{money(i.gross)}</td>
              <td className="num">{money(i.retention)}</td>
              <td className="num">{money(i.payable)}</td>
              <td className="num">{money(i.paid)}</td>
              <td>
                <StatusChip tone={INVOICE_STATUS[i.status].tone}>{INVOICE_STATUS[i.status].label}</StatusChip>
                {team && i.status === "submitted" && i.review?.step && (
                  <span className="cell-sub">{i.review.status === "on_hold" ? "On hold at" : "Waiting on"} {i.review.step}</span>
                )}
                {i.rejection_reason && <span className="cell-sub">{i.rejection_reason}</span>}
                {invoiceNext(i, money, team) && <span className="cell-sub">{invoiceNext(i, money, team)}</span>}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
