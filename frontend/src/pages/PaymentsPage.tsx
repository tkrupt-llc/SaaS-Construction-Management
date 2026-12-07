import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Card, Detail, EmptyState, Field, Notice, PageHeader, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { INVOICE_STATUS } from "../components/Invoices";
import type { InvoiceStatus } from "../lib/api";

/** Phase 9, task 5: invoices approved for payment, and the payments made outside the app. */

type ToPay = {
  invoice_id: string; code: string; invoice_number: string; status: InvoiceStatus; invoice_date: string; due_date: string | null;
  currency: string; payable: number; paid: number; remaining: number; overdue: boolean; file_name: string | null;
  project_name: string; contract_number: string; vendor_name: string;
  insurance_expires_on: string | null; insurance_expired: boolean; lien_waiver_missing?: boolean;
};
type Payment = {
  id: string; invoice_id: string; code: string; invoice_number: string; payment_date: string; amount: number; currency: string;
  method: Method; reference: string; notes: string | null; status: "confirmed" | "reversed"; reversal_reason: string | null;
  file_name: string | null; recorded_by: string; project_name: string; contract_number: string; vendor_name: string;
};
type Overview = { currency: string; to_pay: ToPay[]; payments: Payment[] };
type Method = "bank_transfer" | "wire" | "ach" | "cheque" | "card" | "cash" | "other";

const METHOD: Record<Method, string> = {
  ach: "ACH", wire: "Wire", bank_transfer: "Bank transfer", cheque: "Check", card: "Card", cash: "Cash", other: "Other",
};
const day = (iso: string | null) => (iso ? formatDate(`${iso.slice(0, 10)}T12:00:00`) : "—");
const today = () => {
  const d = new Date();
  return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
};

export function PaymentsPage({ organization, token }: { organization: Organization; token: string }) {
  const key = ["payments", organization.id];
  const queryClient = useQueryClient();
  const query = useQuery({
    queryKey: key,
    queryFn: async () => (await api.get<Overview>("/payments", { headers: authHeaders(token) })).data,
  });
  const [tab, setTab] = useState<"to_pay" | "made">("to_pay");
  const [paying, setPaying] = useState<ToPay | null>(null);
  const [undoing, setUndoing] = useState<Payment | null>(null);
  const [exporting, setExporting] = useState(false);
  const set = (data: Overview) => queryClient.setQueryData(key, data);
  const open = useMutation({
    mutationFn: async (path: string) => {
      window.location.assign((await api.get<{ url: string }>(path, { headers: authHeaders(token) })).data.url);
    },
  });

  const data = query.data;
  const money = (n: number, currency?: string) => formatMoney(n, currency ?? data?.currency ?? "USD");
  const overdue = data?.to_pay.filter((x) => x.overdue) ?? [];

  return (
    <>
      <PageHeader title="Payments" description="Invoices approved for payment. Pay them from your bank as usual, then record the payment here."
        actions={<button type="button" className="btn btn-secondary" onClick={() => setExporting(true)}>Export CSV</button>} />
      {query.isLoading && <Spinner />}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {open.isError && <Notice>{getApiError(open.error)}</Notice>}
      {data && (
        <>
          <dl className="details">
            <Detail label="To pay" value={money(data.to_pay.reduce((s, x) => s + x.remaining, 0))} />
            <Detail label="Overdue" value={overdue.length ? <strong>{money(overdue.reduce((s, x) => s + x.remaining, 0))}</strong> : money(0)} />
          </dl>
          <div className="tabs" role="tablist" aria-label="Payments">
            <button type="button" role="tab" aria-selected={tab === "to_pay"} className={`tab${tab === "to_pay" ? " active" : ""}`}
              onClick={() => setTab("to_pay")}>To pay ({data.to_pay.length})</button>
            <button type="button" role="tab" aria-selected={tab === "made"} className={`tab${tab === "made" ? " active" : ""}`}
              onClick={() => setTab("made")}>Payments made</button>
          </div>

          {tab === "to_pay" && (data.to_pay.length === 0
            ? <EmptyState title="Nothing to pay" description="Invoices appear here once they are approved." />
            : <Card flush title="Approved invoices" description="Oldest due date first.">
              <div className="table-wrap">
                <table className="table">
                  <thead>
                    <tr><th>Invoice</th><th>Vendor</th><th>Due</th><th className="num">To be paid</th><th className="num">Paid</th>
                      <th className="num">Left</th><th /></tr>
                  </thead>
                  <tbody>
                    {data.to_pay.map((x) => (
                      <tr key={x.invoice_id}>
                        <td>
                          {x.file_name
                            ? <button type="button" className="row-link" disabled={open.isPending}
                                onClick={() => open.mutate(`/payments/invoices/${x.invoice_id}/file`)}>{x.invoice_number}</button>
                            : x.invoice_number}
                          <span className="cell-sub">{x.code} · {x.contract_number} · {x.project_name}</span>
                        </td>
                        <td>
                          {x.vendor_name}
                          {x.insurance_expired && <span className="cell-sub"><StatusChip tone="red">Insurance expired {day(x.insurance_expires_on)}</StatusChip></span>}
                        </td>
                        <td>
                          {day(x.due_date)}
                          {x.overdue && <span className="cell-sub"><StatusChip tone="red">Overdue</StatusChip></span>}
                        </td>
                        <td className="num">{money(x.payable, x.currency)}</td>
                        <td className="num">{money(x.paid, x.currency)}</td>
                        <td className="num"><strong>{money(x.remaining, x.currency)}</strong></td>
                        <td>
                          <button type="button" className="btn btn-sm btn-primary" disabled={x.insurance_expired || x.lien_waiver_missing}
                            title={x.insurance_expired ? "Update the vendor's insurance in Vendors first" : undefined}
                            onClick={() => setPaying(x)}>Record payment</button>
                          {x.insurance_expired && <span className="cell-sub">Insurance expired: update it in Vendors first</span>}
                          {!x.insurance_expired && x.lien_waiver_missing && <span className="cell-sub">Add the final lien waiver on contract {x.contract_number} first</span>}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </Card>)}

          {tab === "made" && (data.payments.length === 0
            ? <EmptyState title="No payments yet" />
            : <Card flush title="Payments made" description="Newest first. Undo a payment recorded by mistake; it stays listed as undone.">
              <div className="table-wrap">
                <table className="table">
                  <thead>
                    <tr><th>Date</th><th>Invoice</th><th>Vendor</th><th className="num">Amount</th><th>Method</th><th>Status</th><th /></tr>
                  </thead>
                  <tbody>
                    {data.payments.map((p) => (
                      <tr key={p.id}>
                        <td>{day(p.payment_date)}<span className="cell-sub">by {p.recorded_by}</span></td>
                        <td>{p.invoice_number}<span className="cell-sub">{p.code} · {p.contract_number} · {p.project_name}</span></td>
                        <td>{p.vendor_name}</td>
                        <td className="num">{money(p.amount, p.currency)}</td>
                        <td>
                          {METHOD[p.method]}<span className="cell-sub">Ref. {p.reference}</span>
                          {p.file_name && <button type="button" className="row-link cell-sub" disabled={open.isPending}
                            onClick={() => open.mutate(`/payments/${p.id}/file`)}>{p.file_name}</button>}
                          {p.notes && <span className="cell-sub">{p.notes}</span>}
                        </td>
                        <td>
                          {p.status === "confirmed" ? <StatusChip tone="green">Paid</StatusChip> : <StatusChip tone="grey">Undone</StatusChip>}
                          {p.reversal_reason && <span className="cell-sub">{p.reversal_reason}</span>}
                        </td>
                        <td>{p.status === "confirmed" &&
                          <button type="button" className="btn btn-sm btn-secondary" onClick={() => setUndoing(p)}>Undo</button>}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </Card>)}
        </>
      )}

      <SidePanel open={exporting} onOpenChange={setExporting} center title="Export for accounting"
        description="CSV files for QuickBooks or other accounting. Leave the dates empty for everything.">
        {exporting && <ExportForm token={token} />}
      </SidePanel>
      <SidePanel open={!!paying} onOpenChange={(o) => !o && setPaying(null)} title="Record a payment"
        description={paying ? `${paying.invoice_number} (${paying.code}) from ${paying.vendor_name}` : undefined}>
        {paying && <PayForm key={paying.invoice_id} invoice={paying} token={token} money={money}
          onDone={(d) => { set(d); setPaying(null); }} onCancel={() => setPaying(null)} />}
      </SidePanel>
      <SidePanel open={!!undoing} onOpenChange={(o) => !o && setUndoing(null)} title="Undo payment" center
        description={undoing ? `${money(undoing.amount, undoing.currency)} on ${day(undoing.payment_date)} for ${undoing.invoice_number}. The invoice will be owed again.` : undefined}>
        {undoing && <UndoForm key={undoing.id} payment={undoing} token={token}
          onDone={(d) => { set(d); setUndoing(null); }} onCancel={() => setUndoing(null)} />}
      </SidePanel>
    </>
  );
}

function PayForm({ invoice, token, money, onDone, onCancel }: {
  invoice: ToPay; token: string; money: (n: number, currency?: string) => string;
  onDone: (d: Overview) => void; onCancel: () => void;
}) {
  const [date, setDate] = useState(today());
  const [amount, setAmount] = useState(String(invoice.remaining));
  const [method, setMethod] = useState<Method>("ach");
  const [reference, setReference] = useState("");
  const [notes, setNotes] = useState("");
  const [file, setFile] = useState<File | null>(null);
  const value = Number(amount || 0);
  const tooMuch = value > invoice.remaining + 0.001;
  const save = useMutation({
    mutationFn: async () => {
      const form = new FormData();
      form.append("data", JSON.stringify({ invoice_id: invoice.invoice_id, payment_date: date, amount: Math.round(value * 100) / 100,
        method, reference: reference.trim(), notes: notes.trim() }));
      if (file) form.append("file", file);
      return (await api.post<Overview>("/payments", form, { headers: authHeaders(token) })).data;
    },
    onSuccess: onDone,
  });
  const submit = (e: FormEvent) => { e.preventDefault(); save.mutate(); };
  const ready = value > 0 && !tooMuch && !!date && !!reference.trim();

  return (
    <form className="stack" onSubmit={submit}>
      <dl className="details">
        <Detail label="Status" value={<StatusChip tone={INVOICE_STATUS[invoice.status].tone}>{INVOICE_STATUS[invoice.status].label}</StatusChip>} />
        <Detail label="To be paid" value={money(invoice.payable, invoice.currency)} />
        {invoice.paid > 0 && <Detail label="Paid so far" value={money(invoice.paid, invoice.currency)} />}
        <Detail label="Left to pay" value={<strong>{money(invoice.remaining, invoice.currency)}</strong>} />
        <Detail label="Due" value={day(invoice.due_date)} />
      </dl>
      <Field label="Payment date" type="date" value={date} max={today()} min={invoice.invoice_date.slice(0, 10)} required
        onChange={(e) => setDate(e.target.value)} />
      <Field label="Amount" type="number" min="0.01" step="0.01" value={amount} required
        hint={tooMuch ? <span className="field-error">Up to {money(invoice.remaining, invoice.currency)}</span> : "Less than the full amount is a part payment."}
        onChange={(e) => setAmount(e.target.value)} />
      <SelectField label="Method" value={method} onChange={(e) => setMethod(e.target.value as Method)}>
        {(Object.keys(METHOD) as Method[]).map((m) => <option key={m} value={m}>{METHOD[m]}</option>)}
      </SelectField>
      <Field label="Reference" value={reference} maxLength={255} required placeholder="Bank transaction or check number"
        onChange={(e) => setReference(e.target.value)} />
      <label className="field">
        <span className="field-label">Proof (optional)</span>
        <input className="input" type="file" accept="application/pdf,.pdf,image/png,image/jpeg" onChange={(e) => setFile(e.target.files?.[0] ?? null)} />
        <span className="field-hint">A bank receipt or check scan: PDF, PNG or JPEG.</span>
      </label>
      <label className="field">
        <span className="field-label">Notes (optional)</span>
        <textarea className="input textarea" rows={2} maxLength={2000} value={notes} onChange={(e) => setNotes(e.target.value)} />
      </label>
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={!ready || save.isPending}>
          {save.isPending ? <><Spinner />Saving…</> : "Record payment"}
        </button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
      <p className="field-hint">The vendor is emailed that the payment was sent.</p>
    </form>
  );
}

function UndoForm({ payment, token, onDone, onCancel }: {
  payment: Payment; token: string; onDone: (d: Overview) => void; onCancel: () => void;
}) {
  const [reason, setReason] = useState("");
  const save = useMutation({
    mutationFn: async () =>
      (await api.post<Overview>(`/payments/${payment.id}/reverse`, { reason: reason.trim() }, { headers: authHeaders(token) })).data,
    onSuccess: onDone,
  });
  return (
    <form className="stack" onSubmit={(e) => { e.preventDefault(); save.mutate(); }}>
      <Field label="Reason" value={reason} maxLength={2000} required placeholder="For example, recorded on the wrong invoice"
        onChange={(e) => setReason(e.target.value)} />
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-danger" disabled={!reason.trim() || save.isPending}>
          {save.isPending ? <><Spinner />Undoing…</> : "Undo payment"}
        </button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
    </form>
  );
}

function ExportForm({ token }: { token: string }) {
  const [start, setStart] = useState("");
  const [end, setEnd] = useState("");
  const download = useMutation({
    mutationFn: async (kind: "invoices" | "payments") => {
      const params = { ...(start ? { start } : {}), ...(end ? { end } : {}) };
      const res = await api.get<Blob>(`/payments/export/${kind}.csv`, { headers: authHeaders(token), params, responseType: "blob" });
      const url = URL.createObjectURL(res.data);
      const a = document.createElement("a");
      a.href = url;
      a.download = `${kind === "invoices" ? "approved-invoices" : "payments"}${start || end ? `-${start || "start"}-to-${end || today()}` : ""}.csv`;
      a.click();
      URL.revokeObjectURL(url);
    },
  });
  return (
    <div className="stack">
      <div className="form-grid">
        <Field label="From (optional)" type="date" value={start} max={end || undefined} onChange={(e) => setStart(e.target.value)} />
        <Field label="To (optional)" type="date" value={end} min={start || undefined} onChange={(e) => setEnd(e.target.value)} />
      </div>
      <p className="field-hint">Approved invoices come one row per cost code line, by invoice date. Payments include undone ones, by payment date.</p>
      {download.isError && <Notice>{getApiError(download.error)}</Notice>}
      <div className="btn-row">
        <button type="button" className="btn btn-primary" disabled={download.isPending} onClick={() => download.mutate("invoices")}>
          Approved invoices
        </button>
        <button type="button" className="btn btn-secondary" disabled={download.isPending} onClick={() => download.mutate("payments")}>
          Payments
        </button>
      </div>
    </div>
  );
}
