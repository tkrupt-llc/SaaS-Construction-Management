import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, getApiError, type BillingLine, type ContractInvoice, type ContractType, type InvoiceTotals } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { CenteredScreen, Detail, Notice, Spinner, StatusChip } from "../components/ui";
import { InvoiceForm, InvoiceTable } from "../components/Invoices";
import { SidePanel } from "../components/SidePanel";

type LinkFile = { id: string; file_name: string; file_size: number };
type VendorMilestone = {
  id: string; line_label: string; name: string; due_date: string | null; amount: number; done_at: string | null;
  requested_at: string | null; rejection_reason: string | null;
};
type VendorContract = {
  organization_name: string; project_name: string; timezone: string;
  contract_number: string; contract_type: ContractType; title: string; scope: string | null; vendor_name: string;
  currency: string; amount: number; original_amount: number; retention_rate: number | null; payment_terms_days: number | null;
  warranty_months: number | null; delay_penalty_per_day: number | null;
  start_date: string | null; end_date: string | null; signed_at: string | null;
  lines: { line_id: string; label: string; amount: number }[];
  milestones: VendorMilestone[];
  files: LinkFile[]; package_files: LinkFile[];
  change_orders: { code: string; title: string; description: string | null; amount: number; decided_at: string | null }[];
  billing: BillingLine[]; invoices: ContractInvoice[]; invoice_totals: InvoiceTotals; can_invoice: boolean; status?: string;
};

const TYPE: Record<ContractType, string> = { subcontract: "Subcontract", purchase_order: "Purchase order" };
const day = (iso: string | null) => (iso ? formatDate(`${iso.slice(0, 10)}T12:00:00`) : "—");

/** Phase 9, task 1: what the vendor sees of a signed contract, without an account. */
export function VendorContractPage({ token }: { token: string }) {
  const query = useQuery({
    queryKey: ["vendor-contract", token],
    queryFn: async () => (await api.post<VendorContract>("/vendor-contracts/open", { token })).data,
    retry: false,
    refetchOnWindowFocus: false,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.post<{ url: string }>(`/vendor-contracts/files/${id}`, { token })).data.url);
    },
  });
  const queryClient = useQueryClient();
  const [writing, setWriting] = useState(false);
  const [asking, setAsking] = useState<VendorMilestone | null>(null);
  const ask = useMutation({
    mutationFn: async ({ id, form }: { id: string; form: FormData }) => {
      form.append("token", token);
      return (await api.post<VendorContract>(`/vendor-contracts/milestones/${id}/request`, form)).data;
    },
    onSuccess: (next) => { queryClient.setQueryData(["vendor-contract", token], next); setAsking(null); },
  });
  const submit = useMutation({
    mutationFn: async (form: FormData) => {
      form.append("token", token);
      return (await api.post<VendorContract>("/vendor-contracts/invoices", form)).data;
    },
    onSuccess: (next) => { queryClient.setQueryData(["vendor-contract", token], next); setWriting(false); },
  });
  const openInvoice = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.post<{ url: string }>(`/vendor-contracts/invoices/${id}/file`, { token })).data.url);
    },
  });
  const c = query.data;
  if (query.isLoading) return <CenteredScreen><div className="inline-loading"><Spinner />Loading…</div></CenteredScreen>;
  if (!c) {
    return <CenteredScreen><h1 className="screen-title">We couldn’t open this contract</h1><Notice>{getApiError(query.error)}</Notice></CenteredScreen>;
  }
  const money = (n: number) => formatMoney(n, c.currency);
  const files = (list: LinkFile[]) => (
    <ul className="team-list">
      {list.map((f) => (
        <li key={f.id} className="team-row">
          <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(f.id)}>{f.file_name}</button>
          <span className="cell-sub">{Math.max(1, Math.round(f.file_size / 1024))} KB</span>
        </li>
      ))}
    </ul>
  );

  return (
    <CenteredScreen>
      <div className="vendor-bid stack">
        <div>
          <h1 className="screen-title">{c.contract_number} · {c.title}</h1>
          <p className="screen-subtitle">{c.organization_name} · {c.project_name}</p>
        </div>
        <Notice tone="success">Signed {day(c.signed_at)}. This page is personal to {c.vendor_name}; please do not forward the link.</Notice>
        <dl className="details">
          <Detail label="Type" value={TYPE[c.contract_type]} />
          <Detail label="Amount" value={c.amount !== c.original_amount
            ? <>{money(c.amount)} <span className="cell-sub">original {money(c.original_amount)}, changes {money(c.amount - c.original_amount)}</span></>
            : money(c.amount)} />
          {c.retention_rate !== null && <Detail label="Retention" value={`${c.retention_rate}% held from each payment`} />}
          {c.payment_terms_days !== null && <Detail label="Payment terms" value={`${c.payment_terms_days} days`} />}
          {c.warranty_months !== null && <Detail label="Warranty" value={`${c.warranty_months} months`} />}
          {!!c.delay_penalty_per_day && <Detail label="Delay penalty" value={`${money(c.delay_penalty_per_day)} per day`} />}
          <Detail label="Dates" value={`${day(c.start_date)} to ${day(c.end_date)}`} />
          {c.scope && <Detail label="Scope of work" value={<span className="pre-line">{c.scope}</span>} />}
        </dl>

        <h3>What you are paid for</h3>
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Line</th><th className="num">Amount</th></tr></thead>
            <tbody>
              {c.lines.map((l) => <tr key={l.line_id}><td>{l.label}</td><td className="num">{money(l.amount)}</td></tr>)}
              <tr className="budget-total"><td>Total</td><td className="num">{money(c.lines.reduce((s, l) => s + l.amount, 0))}</td></tr>
            </tbody>
          </table>
        </div>

        {c.milestones.length > 0 && (
          <>
            <h3>Milestones</h3>
            <p className="field-hint">When a milestone’s work is done, send photos and ask for sign-off. You can invoice it once {c.organization_name} approves it.</p>
            <div className="table-wrap">
              <table className="table">
                <thead><tr><th>Milestone</th><th>Due</th><th className="num">Amount</th><th>Status</th><th /></tr></thead>
                <tbody>
                  {c.milestones.map((m) => (
                    <tr key={m.id}>
                      <td>{m.name}<span className="cell-sub">{m.line_label}</span></td>
                      <td>{day(m.due_date)}</td>
                      <td className="num">{money(m.amount)}</td>
                      <td>
                        <StatusChip tone={m.done_at ? "green" : m.requested_at ? "blue" : m.rejection_reason ? "amber" : "grey"}>
                          {m.done_at ? "Signed off" : m.requested_at ? "Waiting for sign-off" : m.rejection_reason ? "Needs changes" : "Not done"}</StatusChip>
                        {(m.done_at || m.requested_at) && <span className="cell-sub">{day(m.done_at ?? m.requested_at)}</span>}
                        {m.rejection_reason && <span className="cell-sub pre-line">{m.rejection_reason}</span>}
                      </td>
                      <td className="num">
                        {!m.done_at && !m.requested_at && c.status !== "completed" && (
                          <button type="button" className="btn btn-secondary btn-sm" onClick={() => { ask.reset(); setAsking(m); }}>
                            {m.rejection_reason ? "Ask again" : "Ask for sign-off"}</button>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}

        {asking && (
          <SidePanel open center onOpenChange={(next) => { if (!next) setAsking(null); }} title={asking.name}
            description={`${c.organization_name} checks the work, then you can invoice ${money(asking.amount)}.`}>
            <SignOffForm rejection={asking.rejection_reason} pending={ask.isPending} error={ask.isError ? getApiError(ask.error) : null}
              onSubmit={(form) => ask.mutate({ id: asking.id, form })} onCancel={() => setAsking(null)} />
          </SidePanel>
        )}

        {c.change_orders.length > 0 && (
          <>
            <h3>Approved changes</h3>
            <ul className="team-list">
              {c.change_orders.map((co) => (
                <li key={co.code} className="question">
                  <span className="cell-title">{co.code}: {co.title} · {co.amount > 0 ? "+" : ""}{money(co.amount)}</span>
                  <span className="cell-sub">Approved {day(co.decided_at)}</span>
                  {co.description && <p className="pre-line">{co.description}</p>}
                </li>
              ))}
            </ul>
          </>
        )}

        <h3>Signed contract</h3>
        {c.files.length === 0 ? <p className="field-hint">No files.</p> : files(c.files)}
        {c.package_files.length > 0 && <><h3>Drawings and bid files</h3>{files(c.package_files)}</>}
        {open.isError && <Notice>{getApiError(open.error)}</Notice>}

        <h3>Invoices</h3>
        <dl className="details">
          <Detail label="Billed so far" value={`${money(c.invoice_totals.billed)} of ${money(c.amount)}`} />
          {c.invoice_totals.retention_held > 0 && <Detail label="Retention held" value={money(c.invoice_totals.retention_held)} />}
          <Detail label="Paid" value={money(c.invoice_totals.paid)} />
        </dl>
        <InvoiceTable invoices={c.invoices} currency={c.currency} opening={openInvoice.isPending} onOpen={(id) => openInvoice.mutate(id)} />
        {openInvoice.isError && <Notice>{getApiError(openInvoice.error)}</Notice>}
        {writing && (
          <SidePanel open wide onOpenChange={(next) => { if (!next) setWriting(false); }} title={`New invoice · ${c.contract_number}`}
            description={`To ${c.organization_name}. It is reviewed before payment.`}>
            <InvoiceForm billing={c.billing} currency={c.currency} retentionRate={c.retention_rate} pending={submit.isPending}
              error={submit.isError ? getApiError(submit.error) : null} onSubmit={(form) => submit.mutate(form)}
              onCancel={() => setWriting(false)} submitLabel="Send invoice" />
          </SidePanel>
        )}
        {c.status === "completed" ? <p className="field-hint">This contract is closed, so no more invoices can be sent.</p> : c.can_invoice ? (
          c.billing.some((l) => l.can_bill > 0)
            ? <div><button type="button" className="btn btn-primary" onClick={() => setWriting(true)}>New invoice</button></div>
            : <p className="field-hint">Nothing can be invoiced right now. Milestones can be invoiced once {c.organization_name} signs them off.</p>
        ) : <p className="field-hint">Your last invoice is still being reviewed. You can send the next one once it is decided.</p>}
        <p className="field-hint">Questions? Contact {c.organization_name}.</p>
      </div>
    </CenteredScreen>
  );
}

function SignOffForm({ rejection, pending, error, onSubmit, onCancel }: {
  rejection: string | null; pending: boolean; error: string | null; onSubmit: (form: FormData) => void; onCancel: () => void;
}) {
  const [files, setFiles] = useState<File[]>([]);
  const [note, setNote] = useState("");
  const problem = files.length > 10 ? "Add up to 10 photos." : files.some((f) => f.size > 25 * 1024 * 1024) ? "Each photo must be 25 MB or smaller." : null;
  const send = (e: FormEvent) => {
    e.preventDefault();
    const form = new FormData();
    files.forEach((f) => form.append("files", f));
    form.append("note", note.trim());
    onSubmit(form);
  };
  return (
    <form className="stack" onSubmit={send}>
      {rejection && <Notice tone="info">To fix: {rejection}</Notice>}
      <label className="field">
        <span className="field-label">Photos of the finished work</span>
        <input className="input" type="file" accept="image/jpeg,image/png,application/pdf" multiple required
          onChange={(e) => setFiles([...(e.target.files ?? [])])} />
        <span className="field-hint">Up to 10 photos or PDFs, 25 MB each.</span>
      </label>
      <label className="field">
        <span className="field-label">Note (optional)</span>
        <textarea className="input" rows={3} maxLength={2000} value={note} onChange={(e) => setNote(e.target.value)} />
      </label>
      {(problem ?? error) && <Notice>{problem ?? error}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={pending || files.length === 0 || !!problem}>
          {pending ? <><Spinner />Sending…</> : "Ask for sign-off"}</button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
    </form>
  );
}
