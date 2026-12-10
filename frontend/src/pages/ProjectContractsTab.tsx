import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type ContractDetail, type ContractRow, type ContractSigner, type ContractStatus,
  type ContractMilestone, type ContractType, type MilestonePhoto, type Organization, type ProjectBids, type ProjectDetail,
} from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Card, Detail, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip, type ChipTone } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { useContractTemplates, useOpenTemplate } from "./TemplatesPage";
import { InvoiceForm, InvoiceTable } from "../components/Invoices";
import { useSegment } from "../lib/route";
import { confirmAction, confirmDiscard } from "../components/Confirm";

export const CONTRACT_STATUS: Record<ContractStatus, { label: string; tone: ChipTone }> = {
  draft: { label: "Draft", tone: "grey" },
  executed: { label: "Signed", tone: "green" },
  completed: { label: "Closed", tone: "blue" },
  terminated: { label: "Void", tone: "red" },
};
const OUT = ["sent", "delivered", "signed"];
export const CONTRACT_TYPE: Record<ContractType, string> = { subcontract: "Subcontract", purchase_order: "Purchase order" };

const day = (iso: string) => formatDate(`${iso.slice(0, 10)}T12:00:00`);
const today = () => new Date().toLocaleDateString("en-CA");

export function useContracts(token: string, organizationId: string, projectId: string) {
  return useQuery({
    queryKey: ["contracts", organizationId, projectId],
    queryFn: async () => (await api.get<ContractRow[]>(`/projects/${projectId}/contracts`, { headers: authHeaders(token) })).data,
  });
}

/** Tasks 8.10 and 8.11: contracts made from awards. A contract opens as its own page. */
export function ProjectContractsTab({ project, organization, token }: {
  project: ProjectDetail; organization: Organization; token: string;
}) {
  const query = useContracts(token, organization.id, project.id);
  const bids = useQuery({
    queryKey: ["project-bids", organization.id, project.id],
    queryFn: async () => (await api.get<ProjectBids>(`/projects/${project.id}/bids`, { headers: authHeaders(token) })).data,
  });
  const [openPart, setOpenId] = useSegment(3);
  const openId = openPart ?? null;
  const money = (amount: number) => formatMoney(amount, organization.currency);

  if (openId) {
    return <ContractPage key={openId} contractId={openId} project={project} organization={organization} token={token}
      onBack={() => setOpenId(null)} />;
  }
  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading contracts…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const rows = query.data;
  const signed = rows.filter((c) => c.status === "executed").reduce((sum, c) => sum + c.amount, 0);
  // Awarded packages with no live contract yet: the step people miss after an award.
  const awaiting = (bids.data?.packages ?? []).filter((p) => p.status === "awarded"
    && !rows.some((c) => c.package_id === p.id && c.status !== "terminated"));

  return (
    <div className="stack-lg">
    {awaiting.length > 0 && (
      <Card flush title="Awaiting contract" description="These packages are awarded but have no contract yet.">
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Package</th><th>Vendor</th><th className="num">Award</th><th /></tr></thead>
            <tbody>
              {awaiting.map((p) => (
                <tr key={p.id}>
                  <td>{p.name}</td>
                  <td>{p.award?.vendor_name}</td>
                  <td className="num">{p.award && money(p.award.amount)}</td>
                  <td className="num">
                    <PackageContract packageId={p.id} projectId={project.id} organization={organization} token={token}
                      canEdit={bids.data?.can_edit ?? false} onOpenContract={setOpenId} />
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      </Card>
    )}
    <Card flush title="Contracts" description={`Subcontracts and purchase orders made from awarded bids. Signed: ${money(signed)}.`}>
      {rows.length === 0
        ? <EmptyState title="No contracts yet" description="Award a bid package, then create its contract from the package." />
        : (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Contract</th><th>Vendor</th><th>Type</th><th className="num">Amount</th>
                <th className="num">Billed</th><th className="num">Retained</th><th className="num">Paid</th><th className="num">Remaining</th>
                <th>Status</th></tr></thead>
              <tbody>
                {rows.map((c) => (
                  <tr key={c.id}>
                    <td>
                      <button type="button" className="row-link" onClick={() => setOpenId(c.id)}>{c.contract_number}</button>
                      <span className="cell-sub">{c.title}</span>
                    </td>
                    <td>{c.vendor_name}</td>
                    <td>{CONTRACT_TYPE[c.contract_type]}</td>
                    <td className="num">{money(c.amount)}</td>
                    {c.invoice_totals ? <>
                      <td className="num">{money(c.invoice_totals.billed)}</td>
                      <td className="num">{money(c.invoice_totals.retention_held)}</td>
                      <td className="num">{money(c.invoice_totals.paid)}</td>
                      <td className="num">{money(Math.max(c.amount - c.invoice_totals.billed, 0))}</td>
                    </> : <><td className="num">—</td><td className="num">—</td><td className="num">—</td><td className="num">—</td></>}
                    <td>
                      <StatusChip tone={CONTRACT_STATUS[c.status].tone}>{CONTRACT_STATUS[c.status].label}</StatusChip>
                      {c.signed_at && <span className="cell-sub">Signed {day(c.signed_at)}</span>}
                      {c.status === "draft" && c.signature_status && OUT.includes(c.signature_status) && <span className="cell-sub">Out for signature</span>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
    </Card>
    </div>
  );
}

/** On an awarded package: open its contract, or create one. */
export function PackageContract({ packageId, projectId, organization, token, canEdit, onOpenContract }: {
  packageId: string; projectId: string; organization: Organization; token: string; canEdit: boolean;
  onOpenContract: (contractId: string) => void;
}) {
  const query = useContracts(token, organization.id, projectId);
  const queryClient = useQueryClient();
  const [choosing, setChoosing] = useState(false);
  const [kind, setKind] = useState<ContractType>("subcontract");
  const create = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`/projects/${projectId}/contracts`,
      { package_id: packageId, contract_type: kind }, { headers: authHeaders(token) })).data,
    onSuccess: (made) => {
      void queryClient.invalidateQueries({ queryKey: ["contracts", organization.id, projectId] });
      setChoosing(false);
      onOpenContract(made.id);
    },
  });
  const live = (query.data ?? []).find((c) => c.package_id === packageId && c.status !== "terminated");
  if (live) {
    return <button type="button" className="btn btn-secondary btn-sm" onClick={() => onOpenContract(live.id)}>Open contract {live.contract_number}</button>;
  }
  if (!canEdit || !query.isSuccess) return null;
  return (
    <>
      <button type="button" className="btn btn-primary btn-sm" onClick={() => setChoosing(true)}>Create contract</button>
      {choosing && (
        <SidePanel open onOpenChange={(next) => { if (!next) setChoosing(false); }} title="Create contract"
          description="Vendor, amount, scope and line prices come from the award. Retention and payment terms come from the company defaults.">
          <form className="stack" onSubmit={(e) => { e.preventDefault(); create.mutate(); }}>
            <SelectField label="Type" value={kind} onChange={(e) => setKind(e.target.value as ContractType)}>
              <option value="subcontract">Subcontract</option>
              <option value="purchase_order">Purchase order</option>
            </SelectField>
            <p className="field-hint">It starts as a draft. It counts on the budget once it's signed.</p>
            {create.isError && <Notice>{getApiError(create.error)}</Notice>}
            <div className="btn-row">
              <button type="submit" className="btn btn-primary" disabled={create.isPending}>
                {create.isPending ? <><Spinner />Creating…</> : "Create draft"}
              </button>
              <button type="button" className="btn btn-secondary" onClick={() => setChoosing(false)}>Cancel</button>
            </div>
          </form>
        </SidePanel>
      )}
    </>
  );
}

type ContractTab = "details" | "lines" | "milestones" | "invoices" | "files" | "changes" | "closeout";

function ContractPage({ contractId, project, organization, token, onBack }: {
  contractId: string; project: ProjectDetail; organization: Organization; token: string; onBack: () => void;
}) {
  const path = `/projects/${project.id}/contracts/${contractId}`;
  const queryClient = useQueryClient();
  const queryKey = ["contract", organization.id, contractId];
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<ContractDetail>(path, { headers: authHeaders(token) })).data,
  });
  const [tabPart, setTab] = useSegment(4);
  const tab: ContractTab = (["details", "lines", "milestones", "invoices", "files", "changes", "closeout"] as const)
    .find((t) => t === tabPart) ?? "details";
  const [dirty, setDirty] = useState(false);
  const [panel, setPanel] = useState<"sign" | "void" | "send" | null>(null);
  const saved = (c: ContractDetail) => {
    queryClient.setQueryData(queryKey, c);
    void queryClient.invalidateQueries({ queryKey: ["contracts", organization.id, project.id] });
    void queryClient.invalidateQueries({ queryKey: ["project-budget"] });
  };
  const back = <button type="button" className="link-btn" onClick={async () => { if (!dirty || await confirmDiscard()) onBack(); }}>← All contracts</button>;
  if (query.isLoading) return <><div className="page-back">{back}</div><div className="inline-loading"><Spinner />Loading contract…</div></>;
  if (query.isError || !query.data) return <><div className="page-back">{back}</div><Notice>{getApiError(query.error)}</Notice></>;
  const c = query.data;
  const money = (amount: number) => formatMoney(amount, c.currency);
  const out = !!c.signature && OUT.includes(c.signature.status);
  const draft = c.status === "draft";
  const editable = c.can_edit && draft && !out;
  const go = async (next: ContractTab) => {
    if (dirty && !(await confirmDiscard())) return;
    setDirty(false);
    setTab(next === "details" ? null : next);
  };
  const tabs: { id: ContractTab; label: string }[] = [
    { id: "details", label: "Details" },
    { id: "lines", label: `Lines (${c.lines.filter((l) => l.amount > 0).length})` },
    ...(c.status === "executed" ? [{ id: "milestones" as const, label: `Milestones (${c.milestones.length})` }] : []),
    ...(c.status !== "draft" || c.invoices.length > 0 ? [{ id: "invoices" as const, label: `Invoices (${c.invoices.length})` }] : []),
    { id: "files", label: `Files (${c.files.length + c.package_files.length})` },
    ...(c.status !== "draft" || c.change_orders.length > 0
      ? [{ id: "changes" as const, label: `Change orders (${c.change_orders.length})` }] : []),
    ...(c.status === "executed" || c.status === "completed" ? [{ id: "closeout" as const, label: "Closeout" }] : []),
  ];

  return (
    <div className="stack">
      <div className="page-back">{back}</div>
      <div className="package-head">
        <div>
          <h2 className="package-title">{c.contract_number} · {c.title} <StatusChip tone={CONTRACT_STATUS[c.status].tone}>{CONTRACT_STATUS[c.status].label}</StatusChip></h2>
          <p className="field-hint">{[CONTRACT_TYPE[c.contract_type], c.vendor_name, money(c.amount),
            c.original_amount !== c.amount && `original ${money(c.original_amount)}`,
            c.signed_at && `Signed ${day(c.signed_at)}`].filter(Boolean).join(" · ")}</p>
        </div>
        {c.can_edit && (
          <div className="btn-row">
            {draft && !out && <button type="button" className="btn btn-primary btn-sm" onClick={() => setPanel("send")}>Send for signature</button>}
            {draft && !out && <button type="button" className="btn btn-secondary btn-sm" onClick={() => setPanel("sign")}>Mark as signed</button>}
            {(c.status === "draft" || c.status === "executed") && !out && <button type="button" className="btn btn-danger-ghost btn-sm" onClick={() => setPanel("void")}>Void</button>}
          </div>
        )}
      </div>
      {c.status === "terminated" && <Notice tone="info">Void: {c.void_reason}. It doesn't count on the budget.</Notice>}
      <NextStep c={c} out={out} money={money} go={go} />
      <div className="tabs" role="tablist" aria-label="Contract">
        {tabs.map((t) => (
          <button key={t.id} type="button" role="tab" aria-selected={tab === t.id}
            className={`tab${tab === t.id ? " active" : ""}`} onClick={() => go(t.id)}>{t.label}</button>
        ))}
      </div>
      {/* Out for signature: on every tab, since the whole contract is locked. Finished: only with the files. */}
      {c.signature && (out || tab === "files") && <SignatureCard c={c} path={path} token={token} onSaved={saved} />}
      {tab === "closeout" && (c.status === "executed" || c.status === "completed") && <CloseoutCard c={c} path={path} token={token} onSaved={saved} />}
      {tab === "details" && c.status === "executed" && <VendorLinkCard c={c} path={path} token={token} onSaved={saved} />}
      {tab === "details" && (editable
        ? <DetailsForm c={c} path={path} token={token} onSaved={(x) => { setDirty(false); saved(x); }} onDirty={() => setDirty(true)} />
        : <DetailsView c={c} />)}
      {tab === "lines" && <Lines c={c} editable={editable} money={money} path={path} token={token}
        onSaved={(x) => { setDirty(false); saved(x); }} onDirty={() => setDirty(true)} />}
      {tab === "milestones" && <Milestones c={c} money={money} path={path} token={token} onSaved={saved} />}
      {tab === "invoices" && <Invoices c={c} money={money} path={path} token={token} onSaved={saved} />}
      {tab === "changes" && <ChangeOrders c={c} money={money} path={path} token={token} onSaved={() => void query.refetch()} />}
      {tab === "files" && <Files c={c} projectId={project.id} path={path} token={token} onSaved={saved} />}
      {tab === "files" && <Templates c={c} projectId={project.id} organizationId={organization.id} token={token} />}
      {panel === "send" && <SendPanel c={c} path={path} organizationId={organization.id} token={token}
        onClose={() => setPanel(null)} onSaved={saved} />}
      {panel === "sign" && <SignPanel c={c} path={path} token={token} onClose={() => setPanel(null)} onSaved={saved} />}
      {panel === "void" && <VoidPanel c={c} path={path} token={token} onClose={() => setPanel(null)} onSaved={saved} />}
    </div>
  );
}

/** One line saying what has to happen next on this contract, with a button to the place to do it. */
function NextStep({ c, out, money, go }: {
  c: ContractDetail; out: boolean; money: (n: number) => string; go: (tab: ContractTab) => void;
}) {
  const count = (status: string[]) => c.invoices.filter((i) => status.includes(i.status)).length;
  const s = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;
  const t = c.invoice_totals;
  let text: string | null = null;
  let action: [string, ContractTab] | null = null;
  if (c.status === "draft" && out) text = "Waiting for signatures. It counts on the budget once everyone has signed.";
  else if (c.status === "draft") {
    text = "Send it for signature, or add the signed copy on Files and mark it as signed. A draft doesn't count on the budget.";
    action = ["Open files", "files"];
  } else if (c.status === "executed") {
    const review = count(["submitted", "on_hold"]);
    const revise = count(["revision_requested"]);
    const toPay = count(["approved_for_payment", "partially_paid"]);
    const releaseToPay = c.invoices.some((i) => i.invoice_type === "retention_release" && ["approved_for_payment", "partially_paid"].includes(i.status));
    const settled = c.closeout.checks.every((x) => x.ok || x.key === "lien_waiver");
    if (!c.vendor_link && c.invoices.length === 0) { text = "Send the vendor their contract link, so they can send invoices."; action = ["Open details", "details"]; }
    else if (review) { text = `${s(review, "invoice")} in review.`; action = ["Open invoices", "invoices"]; }
    else if (revise) { text = `Waiting for the vendor to send a corrected invoice (${s(revise, "invoice")} sent back).`; action = ["Open invoices", "invoices"]; }
    else if (releaseToPay && !c.closeout.lien_waiver) { text = "Add the vendor's final lien waiver, so the retention can be paid."; action = ["Open closeout", "closeout"]; }
    else if (toPay) text = `${s(toPay, "invoice")} approved and waiting to be paid.`;
    else if (t.billed > 0 && t.releasable === 0 && t.retention_held <= 0 && settled) {
      text = c.closeout.lien_waiver ? "Everything is paid. Close the contract." : "Everything is paid. Add the final lien waiver, then close the contract.";
      action = ["Open closeout", "closeout"];
    }
    else if (t.billed < c.amount) text = `Waiting for the vendor's next invoice. ${money(c.amount - t.billed)} left to bill.`;
    else if (t.releasable > 0) { text = `All billed. ${money(t.releasable)} of retention can be released.`; action = ["Open invoices", "invoices"]; }
  } else if (c.status === "completed" && c.closeout.closed_at) {
    text = `Nothing. Closed ${day(c.closeout.closed_at)}${c.closeout.defect_liability_end_date
      ? `; the vendor fixes defects until ${day(c.closeout.defect_liability_end_date)}` : ""}.`;
  }
  if (!text) return null;
  return (
    <div className="notice notice-info next-step" role="status">
      <span><strong>Next:</strong> {text}</span>
      {action && <button type="button" className="btn btn-secondary btn-sm" onClick={() => go(action[1])}>{action[0]}</button>}
    </div>
  );
}

function DetailsView({ c }: { c: ContractDetail }) {
  return (
    <Card>
      <dl className="details">
        <Detail label="Vendor" value={c.vendor_name} />
        <Detail label="Type" value={CONTRACT_TYPE[c.contract_type]} />
        <Detail label="From package" value={c.package_name} />
        <Detail label="Amount" value={formatMoney(c.amount, c.currency)} />
        <Detail label="Retention" value={c.retention_rate === null ? null : `${c.retention_rate}%`} />
        <Detail label="Payment terms" value={c.payment_terms_days === null ? null : `${c.payment_terms_days} days`} />
        <Detail label="Warranty" value={c.warranty_months === null ? null : `${c.warranty_months} months`} />
        <Detail label="Delay penalty" value={c.delay_penalty_per_day ? `${formatMoney(c.delay_penalty_per_day, c.currency)} per day` : "None"} />
        <Detail label="Start" value={c.start_date && day(c.start_date)} />
        <Detail label="End" value={c.end_date && day(c.end_date)} />
        <Detail label="Scope" value={c.scope && <span className="pre-line">{c.scope}</span>} />
      </dl>
    </Card>
  );
}

function DetailsForm({ c, path, token, onSaved, onDirty }: {
  c: ContractDetail; path: string; token: string; onSaved: (c: ContractDetail) => void; onDirty: () => void;
}) {
  const [f, setF] = useState({
    contract_type: c.contract_type, title: c.title ?? "", scope: c.scope ?? "", start_date: c.start_date ?? "",
    end_date: c.end_date ?? "", retention_rate: String(c.retention_rate ?? ""), payment_terms_days: String(c.payment_terms_days ?? ""),
    warranty_months: String(c.warranty_months ?? ""), delay_penalty_per_day: String(c.delay_penalty_per_day ?? ""),
  });
  const set = (key: keyof typeof f) => (e: { target: { value: string } }) => { onDirty(); setF({ ...f, [key]: e.target.value }); };
  const save = useMutation({
    mutationFn: async () => (await api.patch<ContractDetail>(path, {
      ...f, start_date: f.start_date || null, end_date: f.end_date || null,
      retention_rate: f.retention_rate === "" ? null : Number(f.retention_rate),
      payment_terms_days: f.payment_terms_days === "" ? null : Number(f.payment_terms_days),
      warranty_months: f.warranty_months === "" ? null : Number(f.warranty_months),
      delay_penalty_per_day: f.delay_penalty_per_day === "" ? null : Number(f.delay_penalty_per_day),
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  function submit(event: FormEvent) {
    event.preventDefault();
    save.mutate();
  }
  return (
    <Card>
      <form className="stack" onSubmit={submit}>
        <p className="field-hint">From {c.package_name}, awarded to {c.vendor_name} for {formatMoney(c.amount, c.currency)}. The amount comes from the award.</p>
        <div className="form-grid">
          <SelectField label="Type" value={f.contract_type} onChange={set("contract_type")}>
            <option value="subcontract">Subcontract</option>
            <option value="purchase_order">Purchase order</option>
          </SelectField>
          <Field label="Title" value={f.title} onChange={set("title")} maxLength={200} required />
          <Field label="Retention (%)" type="number" min={0} max={100} step="0.01" value={f.retention_rate} onChange={set("retention_rate")} required />
          <Field label="Payment terms (days)" type="number" min={0} max={365} step={1} value={f.payment_terms_days} onChange={set("payment_terms_days")} required />
          <Field label="Warranty (months)" type="number" min={0} max={120} step={1} value={f.warranty_months} onChange={set("warranty_months")} required />
          <Field label={`Delay penalty per day (${c.currency})`} type="number" min={0} step="0.01" value={f.delay_penalty_per_day}
            onChange={set("delay_penalty_per_day")} required />
          <Field label="Start" type="date" value={f.start_date} onChange={set("start_date")} />
          <Field label="End" type="date" value={f.end_date} onChange={set("end_date")} />
        </div>
        <label className="field">
          <span className="field-label">Scope</span>
          <textarea className="input" rows={6} maxLength={20000} value={f.scope} onChange={set("scope")} />
        </label>
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={save.isPending}>{save.isPending ? <><Spinner />Saving…</> : "Save"}</button>
        </div>
      </form>
    </Card>
  );
}

function Lines({ c, editable, money, path, token, onSaved, onDirty }: {
  c: ContractDetail; editable: boolean; money: (n: number) => string; path: string; token: string;
  onSaved: (c: ContractDetail) => void; onDirty: () => void;
}) {
  const [amounts, setAmounts] = useState<Record<string, string>>(() => Object.fromEntries(c.lines.map((l) => [l.line_id, String(l.amount)])));
  const total = c.lines.reduce((sum, l) => sum + (Number(amounts[l.line_id]) || 0), 0);
  const off = Math.round((c.amount - total) * 100) / 100;
  const save = useMutation({
    mutationFn: async () => (await api.patch<ContractDetail>(path, {
      lines: c.lines.map((l) => ({ line_id: l.line_id, amount: Number(amounts[l.line_id]) || 0 })),
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  return (
    <Card flush title="Budget lines" description={c.status === "executed"
      ? "Committed cost on these budget lines."
      : "What this contract will commit on each budget line once signed. They must add up to the contract amount."}>
      <div className="table-wrap">
        <table className="table">
          <thead><tr><th>Budget line</th><th className="num">Budget</th><th className="num">Bid</th><th className="num">On this contract</th></tr></thead>
          <tbody>
            {c.lines.map((l) => {
              const value = Number(amounts[l.line_id]) || 0;
              return (
                <tr key={l.line_id}>
                  <td>{l.label}</td>
                  <td className="num">{money(l.budget)}</td>
                  <td className="num">{l.bid === null ? "—" : money(l.bid)}</td>
                  <td className="num">
                    {editable
                      ? <input className="input input-sm num" type="number" min={0} step="0.01" aria-label={`Amount for ${l.label}`}
                          value={amounts[l.line_id]} onChange={(e) => { onDirty(); setAmounts({ ...amounts, [l.line_id]: e.target.value }); }} />
                      : money(l.amount)}
                    {value > l.budget && <span className="cell-sub num-negative">Over budget by {money(value - l.budget)}</span>}
                  </td>
                </tr>
              );
            })}
          </tbody>
          <tfoot>
            <tr><th>Total</th><th /><th /><th className="num">{money(total)}</th></tr>
          </tfoot>
        </table>
      </div>
      {editable && (
        <div className="padded stack">
          {off !== 0 && <Notice tone="info">{off > 0 ? `${money(off)} still to place` : `${money(-off)} more than the contract amount`} — the lines must add up to {money(c.amount)} before signing.</Notice>}
          {save.isError && <Notice>{getApiError(save.error)}</Notice>}
          <div className="btn-row">
            <button type="button" className="btn btn-primary" disabled={save.isPending} onClick={() => save.mutate()}>
              {save.isPending ? <><Spinner />Saving…</> : "Save lines"}
            </button>
          </div>
        </div>
      )}
    </Card>
  );
}

function Files({ c, projectId, path, token, onSaved }: {
  c: ContractDetail; projectId: string; path: string; token: string; onSaved: (c: ContractDetail) => void;
}) {
  const upload = useMutation({
    mutationFn: async (file: File) => {
      const form = new FormData();
      form.append("file", file);
      return (await api.post<ContractDetail>(`${path}/files`, form, { headers: authHeaders(token) })).data;
    },
    onSuccess: onSaved,
  });
  const open = useMutation({
    mutationFn: async (url: string) => {
      window.location.assign((await api.get<{ url: string }>(url, { headers: authHeaders(token) })).data.url);
    },
  });
  const remove = useMutation({
    mutationFn: async (id: string) => {
      await api.delete(`${path}/files/${id}`, { headers: authHeaders(token) });
      return (await api.get<ContractDetail>(path, { headers: authHeaders(token) })).data;
    },
    onSuccess: onSaved,
  });
  const error = upload.error ?? open.error ?? remove.error;
  const size = (bytes: number) => `${Math.max(1, Math.round(bytes / 1024))} KB`;
  return (
    <Card>
      <div className="stack">
        <h3>Contract files</h3>
        {c.files.length === 0 && <p className="field-hint">No files yet. Add the signed copy before marking it as signed.</p>}
        <ul className="team-list">
          {c.files.map((d) => (
            <li key={d.id} className="team-row">
              <div className="person-text">
                <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(`${path}/files/${d.id}/link`)}>{d.file_name}</button>
                <span className="cell-sub">{size(d.file_size)}</span>
              </div>
              {c.can_edit && c.status === "draft" && (
                <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
                  onClick={async () => { if (await confirmAction(`Remove ${d.file_name}?`, { confirm: "Remove", danger: true })) remove.mutate(d.id); }}>Remove</button>
              )}
            </li>
          ))}
        </ul>
        {c.can_edit && c.status !== "terminated" && (
          <Field label="Add a file" type="file" accept=".pdf,.png,.jpg,.jpeg,.xlsx" disabled={upload.isPending}
            hint="PDF, PNG, JPEG or Excel, up to 25 MB. Files stay once the contract is signed."
            onChange={(e) => { const file = e.target.files?.[0]; if (file) upload.mutate(file); e.target.value = ""; }} />
        )}
        {upload.isPending && <div className="inline-loading"><Spinner />Uploading…</div>}
        {c.package_files.length > 0 && (
          <>
            <h3>From the bid package</h3>
            <ul className="team-list">
              {c.package_files.map((d) => (
                <li key={d.id} className="team-row">
                  <div className="person-text">
                    <button type="button" className="row-link" disabled={open.isPending}
                      onClick={() => open.mutate(`/projects/${projectId}/bids/${c.package_id}/files/${d.id}/link`)}>{d.file_name}</button>
                    <span className="cell-sub">{size(d.file_size)}</span>
                  </div>
                </li>
              ))}
            </ul>
          </>
        )}
        {error && <Notice>{getApiError(error)}</Notice>}
      </div>
    </Card>
  );
}

function SignPanel({ c, path, token, onClose, onSaved }: {
  c: ContractDetail; path: string; token: string; onClose: () => void; onSaved: (c: ContractDetail) => void;
}) {
  const [signedOn, setSignedOn] = useState(today());
  const sign = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`${path}/sign`, { signed_on: signedOn }, { headers: authHeaders(token) })).data,
    onSuccess: (x) => { onSaved(x); onClose(); },
  });
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title="Mark as signed"
      description={`${formatMoney(c.amount, c.currency)} becomes committed cost on the budget. Terms can't change after this.`}>
      <form className="stack" onSubmit={(e) => { e.preventDefault(); sign.mutate(); }}>
        <Field label="Date signed" type="date" value={signedOn} max={today()} onChange={(e) => setSignedOn(e.target.value)} required />
        {sign.isError && <Notice>{getApiError(sign.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={sign.isPending}>{sign.isPending ? <><Spinner />Saving…</> : "Mark as signed"}</button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}

function VoidPanel({ c, path, token, onClose, onSaved }: {
  c: ContractDetail; path: string; token: string; onClose: () => void; onSaved: (c: ContractDetail) => void;
}) {
  const [reason, setReason] = useState("");
  const voided = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`${path}/void`, { reason }, { headers: authHeaders(token) })).data,
    onSuccess: (x) => { onSaved(x); onClose(); },
  });
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title={`Void ${c.contract_number}`}
      description="It stops counting on the budget. The award can then have a new contract.">
      <form className="stack" onSubmit={(e) => { e.preventDefault(); voided.mutate(); }}>
        <label className="field">
          <span className="field-label">Why</span>
          <textarea className="input" rows={3} maxLength={2000} value={reason} onChange={(e) => setReason(e.target.value)} required />
        </label>
        {voided.isError && <Notice>{getApiError(voided.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-danger" disabled={voided.isPending}>{voided.isPending ? <><Spinner />Saving…</> : "Void contract"}</button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}

/** The company's templates for this contract's type, to fill in and sign outside the app. */
function Templates({ c, projectId, organizationId, token }: { c: ContractDetail; projectId: string; organizationId: string; token: string }) {
  const query = useContractTemplates(token, organizationId);
  const open = useOpenTemplate(token);
  // A Word template comes back filled in with this contract's details.
  const fill = useMutation({
    mutationFn: async (t: { id: string; name: string }) => {
      let response;
      try {
        response = await api.get<Blob>(`/projects/${projectId}/contracts/${c.id}/templates/${t.id}/filled`,
          { headers: authHeaders(token), responseType: "blob" });
      } catch (error) {
        // The error comes back as a Blob too; read its message.
        const data = (error as { response?: { data?: unknown } }).response?.data;
        if (data instanceof Blob) {
          const detail = (JSON.parse(await data.text()) as { detail?: string }).detail;
          throw new Error(detail ?? "The template could not be filled in");
        }
        throw error;
      }
      const url = URL.createObjectURL(response.data);
      const link = document.createElement("a");
      link.href = url;
      link.download = `${c.contract_number} ${t.name}.docx`;
      link.click();
      setTimeout(() => URL.revokeObjectURL(url), 10_000);
    },
  });
  const mine = (query.data ?? []).filter((t) => t.contract_type === c.contract_type);
  if (!query.isSuccess) return null;
  return (
    <Card title="Templates" description={`Your company's ${CONTRACT_TYPE[c.contract_type].toLowerCase()} documents. Word templates come filled in with this contract's details. Have it signed, then add the signed copy above.`}>
      {mine.length === 0
        ? <p className="field-hint">No {CONTRACT_TYPE[c.contract_type].toLowerCase()} templates yet. Those who manage templates add them on the Templates page.</p>
        : (
          <ul className="team-list">
            {mine.map((t) => (
              <li key={t.id} className="team-row">
                <div className="person-text">
                  <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(t.id)}>{t.name}</button>
                  <span className="cell-sub">{t.file_name}</span>
                </div>
                <div className="btn-row">
                  {t.file_name.toLowerCase().endsWith(".docx") && (
                    <button type="button" className="btn btn-primary btn-sm" disabled={fill.isPending} onClick={() => fill.mutate(t)}>
                      {fill.isPending && fill.variables?.id === t.id ? <><Spinner />Filling…</> : "Download filled in"}
                    </button>
                  )}
                  <button type="button" className="btn btn-secondary btn-sm" disabled={open.isPending} onClick={() => open.mutate(t.id)}>Blank</button>
                </div>
              </li>
            ))}
          </ul>
        )}
      {(open.error ?? fill.error) && <Notice>{getApiError(open.error ?? fill.error)}</Notice>}
    </Card>
  );
}

const SIGNATURE_STATUS: Record<string, { label: string; tone: ChipTone }> = {
  sent: { label: "Waiting for the vendor", tone: "blue" },
  delivered: { label: "Waiting for the vendor", tone: "blue" },
  signed: { label: "Vendor signed: waiting for your signer", tone: "amber" },
  completed: { label: "Signed by both", tone: "green" },
  declined: { label: "Declined", tone: "red" },
  voided: { label: "Cancelled", tone: "grey" },
};

/** Where the signing is: the vendor first, then the company signer. */
function SignatureCard({ c, path, token, onSaved }: {
  c: ContractDetail; path: string; token: string; onSaved: (c: ContractDetail) => void;
}) {
  const s = c.signature!;
  const out = OUT.includes(s.status);
  const [cancelling, setCancelling] = useState(false);
  const [reason, setReason] = useState("");
  const post = (url: string, body: unknown = null) => async () =>
    (await api.post<ContractDetail>(`${path}/signature/${url}`, body, { headers: authHeaders(token) })).data;
  const refresh = useMutation({ mutationFn: post("refresh"), onSuccess: onSaved });
  const cancel = useMutation({ mutationFn: () => post("cancel", { reason })(), onSuccess: (x) => { setCancelling(false); onSaved(x); } });
  const simulate = useMutation({
    mutationFn: (event: string) => post("simulate", { event })(), onSuccess: onSaved,
  });
  const error = refresh.error ?? cancel.error ?? simulate.error;
  const status = SIGNATURE_STATUS[s.status];
  return (
    <Card title={<>E-signature <StatusChip tone={status.tone}>{status.label}</StatusChip></>}
      description={`${s.document_name}, sent ${formatDate(s.sent_at)}${s.provider === "console" ? " (test stand-in, not DocuSign)" : " through DocuSign"}.`
        + (s.reminder_days ? ` Reminders every ${s.reminder_days} day${s.reminder_days === 1 ? "" : "s"}.` : s.reminder_days === 0 ? " No reminders." : "")
        + (s.expire_days ? ` Expires ${s.expire_days} days after sending.` : "")}>
      <ol className="stack">
        <li>
          <strong>1. Vendor:</strong> {s.vendor_name} ({s.vendor_email}){" "}
          {s.vendor_signed_at ? <StatusChip tone="green">Signed {formatDate(s.vendor_signed_at)}</StatusChip>
            : out ? <StatusChip tone="blue">Waiting</StatusChip> : null}
        </li>
        <li>
          <strong>2. Your signer:</strong> {s.signer_name} ({s.signer_email}){" "}
          {s.completed_at ? <StatusChip tone="green">Signed {formatDate(s.completed_at)}</StatusChip>
            : s.status === "signed" ? <StatusChip tone="blue">Waiting</StatusChip> : null}
        </li>
      </ol>
      {s.status === "completed" && <p className="field-hint">The signed copy is on the Files tab.</p>}
      {s.status === "declined" && <p className="field-hint">The vendor declined. The contract is a draft again: change it and send it again.</p>}
      {s.status === "voided" && s.void_reason && <p className="field-hint">Cancelled: {s.void_reason}</p>}
      {out && c.can_edit && (
        <div className="btn-row">
          <button type="button" className="btn btn-secondary btn-sm" disabled={refresh.isPending} onClick={() => refresh.mutate()}>
            {refresh.isPending ? <><Spinner />Checking…</> : "Check now"}
          </button>
          <button type="button" className="btn btn-danger-ghost btn-sm" onClick={() => setCancelling(true)}>Cancel signing</button>
        </div>
      )}
      {out && c.can_edit && s.provider === "console" && (
        <div className="stack">
          <p className="field-hint">Test stand-in: these buttons play the signers until DocuSign is connected.</p>
          <div className="btn-row">
            {s.status !== "signed" && <button type="button" className="btn btn-secondary btn-sm" disabled={simulate.isPending} onClick={() => simulate.mutate("vendor_signed")}>Test: vendor signs</button>}
            {s.status === "signed" && <button type="button" className="btn btn-secondary btn-sm" disabled={simulate.isPending} onClick={() => simulate.mutate("completed")}>Test: your signer signs</button>}
            {s.status !== "signed" && <button type="button" className="btn btn-secondary btn-sm" disabled={simulate.isPending} onClick={() => simulate.mutate("declined")}>Test: vendor declines</button>}
          </div>
        </div>
      )}
      {cancelling && (
        <SidePanel open center onOpenChange={(next) => { if (!next) setCancelling(false); }} title="Cancel signing"
          description="DocuSign stops the envelope and the contract becomes a draft again.">
          <form className="stack" onSubmit={(e) => { e.preventDefault(); cancel.mutate(); }}>
            <Field label="Why cancel the signing" value={reason} onChange={(e) => setReason(e.target.value)} maxLength={2000} required />
            {cancel.isError && <Notice>{getApiError(cancel.error)}</Notice>}
            <div className="btn-row">
              <button type="submit" className="btn btn-danger" disabled={cancel.isPending}>Cancel signing</button>
              <button type="button" className="btn btn-secondary" onClick={() => setCancelling(false)}>Keep it</button>
            </div>
          </form>
        </SidePanel>
      )}
      {error && <Notice>{getApiError(error)}</Notice>}
    </Card>
  );
}

/** Send a filled-in template or a file on the contract, to the vendor and then the company signer. */
function SendPanel({ c, path, organizationId, token, onClose, onSaved }: {
  c: ContractDetail; path: string; organizationId: string; token: string; onClose: () => void; onSaved: (c: ContractDetail) => void;
}) {
  const signers = useQuery({
    queryKey: ["contract-signers", organizationId],
    queryFn: async () => (await api.get<ContractSigner[]>("/contract-signers", { headers: authHeaders(token) })).data,
  });
  const templates = useContractTemplates(token, organizationId);
  const active = (signers.data ?? []).filter((s) => s.is_active);
  const words = (templates.data ?? []).filter((t) => t.contract_type === c.contract_type && t.file_name.toLowerCase().endsWith(".docx"));
  const files = c.files.filter((f) => /\.(pdf|docx)$/i.test(f.file_name));
  const choices = [...words.map((t) => ({ key: `t:${t.id}`, label: `${t.name} (template, filled in)` })),
    ...files.map((f) => ({ key: `f:${f.id}`, label: `${f.file_name} (file on this contract)` }))];
  const [signerId, setSignerId] = useState("");
  const [doc, setDoc] = useState("");
  const [message, setMessage] = useState("");
  const pickedSigner = signerId || active[0]?.id || "";
  const pickedDoc = doc || choices[0]?.key || "";
  const send = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`${path}/signature/send`, {
      signer_id: pickedSigner, message,
      ...(pickedDoc.startsWith("t:") ? { template_id: pickedDoc.slice(2) } : { file_id: pickedDoc.slice(2) }),
    }, { headers: authHeaders(token) })).data,
    onSuccess: (x) => { onSaved(x); onClose(); },
  });
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title="Send for signature"
      description="The vendor's primary contact signs first, then your signer. When both have signed, the signed copy is saved and the contract becomes Signed.">
      <form className="stack" onSubmit={(e) => { e.preventDefault(); send.mutate(); }}>
        {(signers.isLoading || templates.isLoading) && <div className="inline-loading"><Spinner />Loading…</div>}
        {signers.isSuccess && active.length === 0 && (
          <Notice tone="info">Add who signs for your company first: Settings → Organization → Contract signers.</Notice>
        )}
        {active.length > 0 && (
          <SelectField label="Signs for your company" value={pickedSigner} onChange={(e) => setSignerId(e.target.value)}>
            {active.map((s) => <option key={s.id} value={s.id}>{s.full_name}{s.title ? `, ${s.title}` : ""} ({s.email})</option>)}
          </SelectField>
        )}
        {templates.isSuccess && choices.length === 0 && (
          <Notice tone="info">Add a Word template on the Templates page, or a PDF on this contract's Files tab.</Notice>
        )}
        {choices.length > 0 && (
          <SelectField label="Document" value={pickedDoc} onChange={(e) => setDoc(e.target.value)}
            hint="Signatures go where the document has /vendor_sig/ and /owner_sig/. Without them, each signer places their own.">
            {choices.map((x) => <option key={x.key} value={x.key}>{x.label}</option>)}
          </SelectField>
        )}
        <label className="field">
          <span className="field-label">Message to the signers (optional)</span>
          <textarea className="input" rows={3} maxLength={2000} value={message} onChange={(e) => setMessage(e.target.value)} />
        </label>
        {send.isError && <Notice>{getApiError(send.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={!pickedSigner || !pickedDoc || send.isPending}>
            {send.isPending ? <><Spinner />Sending…</> : "Send"}
          </button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}

const CO_STATUS: Record<string, { label: string; tone: ChipTone }> = {
  submitted: { label: "In approval", tone: "blue" },
  approved: { label: "Approved", tone: "green" },
  rejected: { label: "Rejected", tone: "red" },
  cancelled: { label: "Withdrawn", tone: "grey" },
};

/** Task 8.12: changes to a signed contract, each decided through the Change order approval. */
function ChangeOrders({ c, money, path, token, onSaved }: {
  c: ContractDetail; money: (n: number) => string; path: string; token: string; onSaved: () => void;
}) {
  const [adding, setAdding] = useState(false);
  const approved = c.change_orders.filter((x) => x.status === "approved").reduce((sum, x) => sum + x.amount, 0);
  const pending = c.change_orders.filter((x) => x.status === "submitted").reduce((sum, x) => sum + x.amount, 0);
  return (
    <Card flush title="Change orders"
      description={`Original ${money(c.original_amount)} · approved changes ${approved >= 0 ? "+" : ""}${money(approved)} · now ${money(c.amount)}`
        + (pending ? ` · in approval ${pending > 0 ? "+" : ""}${money(pending)}` : "")}
      actions={c.can_edit && c.status === "executed" && (
        <button type="button" className="btn btn-primary btn-sm" onClick={() => setAdding(true)}>New change order</button>
      )}>
      {c.change_orders.length === 0
        ? <EmptyState title="No change orders" description="A change to the amount or dates of this signed contract goes through approval first." />
        : (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Change order</th><th className="num">Amount</th><th>Days</th><th>Status</th></tr></thead>
              <tbody>
                {c.change_orders.map((x) => (
                  <tr key={x.id}>
                    <td>
                      <span className="cell-title">{x.code} · {x.title}</span>
                      <span className="cell-sub">{x.lines.map((l) => `${l.label}: ${l.amount > 0 ? "+" : ""}${money(l.amount)}`).join("; ")}</span>
                      {x.description && <span className="cell-sub pre-line">{x.description}</span>}
                    </td>
                    <td className={`num${x.amount < 0 ? " num-negative" : ""}`}>{x.amount > 0 ? "+" : ""}{money(x.amount)}</td>
                    <td>{x.schedule_days ? `${x.schedule_days > 0 ? "+" : ""}${x.schedule_days}` : "—"}</td>
                    <td>
                      <StatusChip tone={CO_STATUS[x.status].tone}>{CO_STATUS[x.status].label}</StatusChip>
                      <span className="cell-sub">{x.requested_by ? `${x.requested_by}, ` : ""}{formatDate(x.created_at)}</span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      {adding && <ChangeOrderPanel c={c} money={money} path={path} token={token}
        onClose={() => setAdding(false)} onSaved={() => { setAdding(false); onSaved(); }} />}
    </Card>
  );
}

function ChangeOrderPanel({ c, money, path, token, onClose, onSaved }: {
  c: ContractDetail; money: (n: number) => string; path: string; token: string; onClose: () => void; onSaved: () => void;
}) {
  const [title, setTitle] = useState("");
  const [description, setDescription] = useState("");
  const [days, setDays] = useState("0");
  const [changes, setChanges] = useState<Record<string, string>>({});
  const total = c.lines.reduce((sum, l) => sum + (Number(changes[l.line_id]) || 0), 0);
  const ask = useMutation({
    mutationFn: async () => (await api.post<{ run_id: string }>(`${path}/change-orders`, {
      title, description, schedule_days: Number(days) || 0,
      lines: c.lines.filter((l) => Number(changes[l.line_id])).map((l) => ({ line_id: l.line_id, amount: Number(changes[l.line_id]) })),
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  return (
    <SidePanel wide open onOpenChange={(next) => { if (!next) onClose(); }} title="New change order"
      description="Add (+) or take away (−) on each budget line, or change the days. Nothing changes on the contract until the change order is approved.">
      <form className="stack" onSubmit={(e) => { e.preventDefault(); ask.mutate(); }}>
        <Field label="Title" value={title} onChange={(e) => setTitle(e.target.value)} maxLength={200} required placeholder="Extra circuits for two rooms" />
        <label className="field">
          <span className="field-label">Why</span>
          <textarea className="input" rows={3} maxLength={10000} value={description} onChange={(e) => setDescription(e.target.value)} />
        </label>
        <div className="table-wrap">
          <table className="table">
            <thead><tr><th>Budget line</th><th className="num">On contract</th><th className="num">Change</th><th className="num">After</th></tr></thead>
            <tbody>
              {c.lines.map((l) => {
                const change = Number(changes[l.line_id]) || 0;
                return (
                  <tr key={l.line_id}>
                    <td>{l.label}</td>
                    <td className="num">{money(l.amount)}</td>
                    <td className="num">
                      <input className="input input-sm num" type="number" step="0.01" aria-label={`Change for ${l.label}`}
                        value={changes[l.line_id] ?? ""} placeholder="0"
                        onChange={(e) => setChanges({ ...changes, [l.line_id]: e.target.value })} />
                    </td>
                    <td className={`num${l.amount + change < 0 ? " num-negative" : ""}`}>{money(l.amount + change)}</td>
                  </tr>
                );
              })}
            </tbody>
            <tfoot><tr><th>Contract</th><th className="num">{money(c.amount)}</th><th className="num">{total > 0 ? "+" : ""}{money(total)}</th><th className="num">{money(c.amount + total)}</th></tr></tfoot>
          </table>
        </div>
        <Field label="Days to add (or take away)" type="number" step={1} min={-3650} max={3650} value={days} onChange={(e) => setDays(e.target.value)}
          hint={c.end_date ? `The end date is ${day(c.end_date)}.` : "The contract has no end date, so days are recorded only."} />
        {ask.isError && <Notice>{getApiError(ask.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={ask.isPending}>{ask.isPending ? <><Spinner />Sending…</> : "Send for approval"}</button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}

/** The vendor's personal link to the signed contract: who has it, and a new one if needed. */
const CLOSEOUT_CHECK: Record<string, string> = {
  signed: "The contract is signed",
  invoices_decided: "No invoice is in review, on hold or sent back",
  invoices_paid: "Every approved invoice is paid in full",
  retention_released: "All retention held is released",
  change_orders_decided: "No change order is waiting for a decision",
  lien_waiver: "The vendor's final lien waiver is on file",
};

/** Task 10.3: the final lien waiver, the checks, and closing the contract. */
function CloseoutCard({ c, path, token, onSaved }: {
  c: ContractDetail; path: string; token: string; onSaved: (c: ContractDetail) => void;
}) {
  const headers = authHeaders(token);
  const k = c.closeout;
  const closed = c.status === "completed";
  const upload = useMutation({
    mutationFn: async (file: File) => {
      const form = new FormData();
      form.append("file", file);
      return (await api.post<ContractDetail>(`${path}/lien-waiver`, form, { headers })).data;
    },
    onSuccess: onSaved,
  });
  const open = useMutation({
    mutationFn: async () => window.open((await api.get<{ url: string }>(`${path}/lien-waiver/link`, { headers })).data.url, "_blank"),
  });
  const close = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`${path}/close`, null, { headers })).data,
    onSuccess: onSaved,
  });
  const blocked = k.checks.filter((x) => !x.ok);
  const error = upload.error ?? open.error ?? close.error;
  return (
    <Card title="Closeout"
      description={closed
        ? `Closed ${k.closed_at ? day(k.closed_at) : ""}${k.closed_by ? ` by ${k.closed_by}` : ""}. Final amount ${formatMoney(k.final_amount ?? 0, c.currency)}.`
        : "Close the contract once the work is finished and everything is paid. Retention is paid only after the final lien waiver is on file."}
      actions={c.can_edit && !closed && (
        <button type="button" className="btn btn-primary btn-sm" disabled={blocked.length > 0 || close.isPending}
          onClick={async () => {
            if (await confirmAction(`Close ${c.contract_number}?`, {
              detail: "The final amount is locked and no more invoices or change orders can be added.", confirm: "Close contract",
            })) close.mutate();
          }}>
          {close.isPending ? <><Spinner />Closing…</> : "Close contract"}
        </button>
      )}>
      <div className="stack">
        {closed
          ? k.defect_liability_end_date && <p className="field-hint">The vendor fixes defects until {day(k.defect_liability_end_date)}.</p>
          : (
            <ul className="checklist">
              {k.checks.map((x) => (
                <li key={x.key} className={x.ok ? "done" : ""}>
                  <span className="check-circle">{x.ok && <Icon name="check" size={12} />}</span>
                  <div className="checklist-text"><span className="checklist-title">{CLOSEOUT_CHECK[x.key] ?? x.key}</span></div>
                </li>
              ))}
            </ul>
          )}
        <div className="setting-row">
          <span>
            <strong>Final lien waiver: </strong>
            {k.lien_waiver
              ? <><button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate()}>{k.lien_waiver.name}</button>
                <span className="cell-sub">Added {formatDate(k.lien_waiver.added_at)}{k.lien_waiver.added_by ? ` by ${k.lien_waiver.added_by}` : ""}</span></>
              : "not added yet"}
          </span>
          {c.can_edit && !closed && (
            <label className="btn btn-secondary btn-sm">
              {upload.isPending ? <><Spinner />Uploading…</> : k.lien_waiver ? "Replace" : "Add lien waiver"}
              <input type="file" hidden accept=".pdf,.png,.jpg,.jpeg" disabled={upload.isPending}
                onChange={(e) => { const f = e.target.files?.[0]; e.target.value = ""; if (f) upload.mutate(f); }} />
            </label>
          )}
        </div>
        {c.can_edit && !closed && blocked.length > 0 && <p className="field-hint">Close contract is off until every item above is ticked.</p>}
        {error && <Notice>{getApiError(error)}</Notice>}
      </div>
    </Card>
  );
}

function VendorLinkCard({ c, path, token, onSaved }: {
  c: ContractDetail; path: string; token: string; onSaved: (c: ContractDetail) => void;
}) {
  const send = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`${path}/vendor-link`, null, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  const link = c.vendor_link;
  return (
    <Card title="Vendor link" description="The vendor sees the signed contract, its files and approved changes through a personal link, without an account."
      actions={c.can_edit && (
        <button type="button" className="btn btn-secondary btn-sm" disabled={send.isPending}
          onClick={async () => { if (!link || await confirmAction("Send a new link?", { detail: "The old one stops working.", confirm: "Send new link" })) send.mutate(); }}>
          {send.isPending ? <><Spinner />Sending…</> : link ? "Send new link" : "Send link"}
        </button>
      )}>
      {link
        ? <p className="field-hint">Sent to {link.contact_name} ({link.email}) on {formatDate(link.sent_at)}. {link.opened_at ? `Opened ${formatDate(link.opened_at)}.` : "Not opened yet."}</p>
        : <p className="field-hint">No link has been sent yet.</p>}
      {send.isError && <Notice>{getApiError(send.error)}</Notice>}
    </Card>
  );
}

/** Phase 9, task 2: payable steps of the contract's lines. Done milestones can be invoiced. */
function Milestones({ c, money, path, token, onSaved }: {
  c: ContractDetail; money: (n: number) => string; path: string; token: string; onSaved: (c: ContractDetail) => void;
}) {
  const [editing, setEditing] = useState<ContractMilestone | "new" | null>(null);
  const [reviewing, setReviewing] = useState<ContractMilestone | null>(null);
  const headers = authHeaders(token);
  const done = useMutation({
    mutationFn: async ({ id, value }: { id: string; value: boolean }) =>
      (await api.put<ContractDetail>(`${path}/milestones/${id}/done`, { done: value }, { headers })).data,
    onSuccess: onSaved,
  });
  const remove = useMutation({
    mutationFn: async (id: string) => (await api.delete<ContractDetail>(`${path}/milestones/${id}`, { headers })).data,
    onSuccess: onSaved,
  });
  const lines = c.lines.filter((l) => l.amount > 0);
  const error = done.error ?? remove.error;
  return (
    <Card flush title="Milestones"
      description="Optional. Split a line into payable steps. The vendor sends photos from their contract link and asks for sign-off; once you approve, they can invoice it. A line without milestones can be invoiced as work progresses."
      actions={c.can_edit && <button type="button" className="btn btn-primary btn-sm" onClick={() => setEditing("new")}>Add milestone</button>}>
      <div className="table-wrap">
        <table className="table">
          <thead><tr><th>Line and milestone</th><th>Due</th><th className="num">Amount</th><th>Status</th><th /></tr></thead>
          <tbody>
            {lines.map((l) => {
              const steps = c.milestones.filter((m) => m.line_id === l.line_id);
              const planned = steps.reduce((sum, m) => sum + m.amount, 0);
              return [
                <tr key={l.line_id} className="budget-total">
                  <td>{l.label}</td><td />
                  <td className="num">{money(l.amount)}</td>
                  <td colSpan={2}><span className="cell-sub">
                    {steps.length ? `Billable ${money(c.billable[l.line_id] ?? 0)}${planned < l.amount ? ` · ${money(l.amount - planned)} not in a milestone` : ""}`
                      : "No milestones: billable as work progresses"}
                  </span></td>
                </tr>,
                ...steps.map((m) => (
                  <tr key={m.id}>
                    <td className="indent">{m.name}</td>
                    <td>{m.due_date ? day(m.due_date) : "—"}</td>
                    <td className="num">{money(m.amount)}</td>
                    <td>
                      <StatusChip tone={m.done_at ? "green" : m.requested_at ? "blue" : m.rejected_at ? "amber" : "grey"}>
                        {m.done_at ? "Done" : m.requested_at ? "Waiting for sign-off" : m.rejected_at ? "Rejected" : "Not done"}</StatusChip>
                      {m.requested_at && <span className="cell-sub">Asked {day(m.requested_at)}{m.requested_by && ` by ${m.requested_by}`}</span>}
                      {m.rejection_reason && <span className="cell-sub">{m.rejection_reason}</span>}
                      {m.photos > 0 && !m.requested_at && <button type="button" className="link-btn" onClick={() => setReviewing(m)}>Photos ({m.photos})</button>}
                      {m.done_at && <span className="cell-sub">{day(m.done_at)}{m.done_by && ` by ${m.done_by}`}</span>}
                    </td>
                    <td className="num">
                      {m.requested_at && (
                        <button type="button" className={`btn btn-sm ${c.can_edit ? "btn-primary" : "btn-secondary"}`} onClick={() => setReviewing(m)}>
                          {c.can_edit ? "Review" : `Photos (${m.photos})`}</button>
                      )}
                      {c.can_edit && !m.requested_at && (
                        <span className="btn-row">
                          <button type="button" className="btn btn-secondary btn-sm" disabled={done.isPending}
                            onClick={async () => {
                              if (m.done_at || await confirmAction(`Mark ${m.name} done?`, { detail: `The vendor can then invoice ${money(m.amount)}.`, confirm: "Mark done" })) done.mutate({ id: m.id, value: !m.done_at });
                            }}>{m.done_at ? "Mark not done" : "Mark done"}</button>
                          {!m.done_at && <button type="button" className="btn btn-ghost btn-sm" onClick={() => setEditing(m)}>Edit</button>}
                          {!m.done_at && <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
                            onClick={async () => { if (await confirmAction(`Remove ${m.name}?`, { confirm: "Remove", danger: true })) remove.mutate(m.id); }}>Remove</button>}
                        </span>
                      )}
                    </td>
                  </tr>
                )),
              ];
            })}
          </tbody>
        </table>
      </div>
      {error && <div className="padded"><Notice>{getApiError(error)}</Notice></div>}
      {reviewing && <MilestoneReview c={c} milestone={reviewing} money={money} path={path} token={token}
        onClose={() => setReviewing(null)} onSaved={(x) => { setReviewing(null); onSaved(x); }} />}
      {editing && <MilestonePanel c={c} milestone={editing === "new" ? null : editing} path={path} token={token}
        onClose={() => setEditing(null)} onSaved={(x) => { setEditing(null); onSaved(x); }} />}
    </Card>
  );
}

/** Phase 9, task 3: the contract's invoices; those who run bidding can enter a paper or emailed one for the vendor. */
function Invoices({ c, money, path, token, onSaved }: {
  c: ContractDetail; money: (n: number) => string; path: string; token: string; onSaved: (c: ContractDetail) => void;
}) {
  const [writing, setWriting] = useState(false);
  const [releasing, setReleasing] = useState(false);
  const [releaseNotes, setReleaseNotes] = useState("");
  const headers = authHeaders(token);
  const release = useMutation({
    mutationFn: async () => (await api.post<ContractDetail>(`${path}/retention-release`, { notes: releaseNotes.trim() }, { headers })).data,
    onSuccess: (x) => { setReleasing(false); setReleaseNotes(""); onSaved(x); },
  });
  const enter = useMutation({
    mutationFn: async (form: FormData) => (await api.post<ContractDetail>(`${path}/invoices`, form, { headers })).data,
    onSuccess: (x) => { setWriting(false); onSaved(x); },
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.get<{ url: string }>(`${path}/invoices/${id}/file`, { headers })).data.url);
    },
  });
  const t = c.invoice_totals;
  const inReview = c.invoices.some((i) => ["submitted", "on_hold"].includes(i.status));
  const canBill = c.billing.some((l) => l.can_bill > 0);
  return (
    <Card flush title="Invoices"
      description={c.vendor_link
        ? "The vendor sends invoices from their contract link. Enter one here only if it came on paper or by email."
        : "Enter the vendor's invoices here as they arrive."}
      actions={c.can_edit && c.status === "executed" && (
        <div className="btn-row">
          {t.releasable > 0 && (
            <button type="button" className="btn btn-secondary btn-sm" disabled={inReview}
              title={inReview ? "An invoice is still in review" : undefined}
              onClick={() => setReleasing(true)}>Release retention</button>
          )}
          <button type="button" className="btn btn-primary btn-sm" disabled={inReview || !canBill}
            title={inReview ? "An invoice is still in review" : !canBill ? "Nothing can be billed right now" : undefined}
            onClick={() => setWriting(true)}>Enter an invoice</button>
        </div>
      )}>
      <div className="padded">
        {c.can_edit && c.status === "executed" && (inReview || !canBill) && (
          <p className="field-hint">{inReview
            ? "A new invoice or retention release can be entered once the one in review is decided."
            : "Nothing can be billed right now: every line is billed, or waits for a milestone to be marked done."}</p>
        )}
        <dl className="details">
          <Detail label="Billed" value={`${money(t.billed)} of ${money(c.amount)}`} />
          <Detail label="Retention held" value={money(t.retention_held)} />
          <Detail label="Paid" value={money(t.paid)} />
          <Detail label="Left to bill" value={money(Math.max(c.amount - t.billed, 0))} />
        </dl>
      </div>
      {writing && (
        <SidePanel open wide onOpenChange={(next) => { if (!next) setWriting(false); }} title={`Enter an invoice · ${c.contract_number}`}
          description={`For ${c.vendor_name}, when their invoice came on paper or by email.`}>
          <InvoiceForm billing={c.billing} currency={c.currency} retentionRate={c.retention_rate} pending={enter.isPending}
            error={enter.isError ? getApiError(enter.error) : null} onSubmit={(form) => enter.mutate(form)}
            onCancel={() => setWriting(false)} submitLabel="Save invoice" />
        </SidePanel>
      )}
      {releasing && (
        <SidePanel open center onOpenChange={(next) => { if (!next) setReleasing(false); }} title={`Release retention · ${c.contract_number}`}
          description="When the work is finished. It releases all the retention held on approved invoices, goes for approval, then appears in Payments.">
          <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); release.mutate(); }}>
            <dl className="details">
              <Detail label="Vendor" value={c.vendor_name} />
              <Detail label="To release" value={<strong>{money(t.releasable)}</strong>} />
            </dl>
            <label className="field">
              <span className="field-label">Notes (optional)</span>
              <textarea className="input textarea" rows={2} maxLength={2000} value={releaseNotes} placeholder="For example, work complete and accepted"
                onChange={(e) => setReleaseNotes(e.target.value)} />
            </label>
            {release.isError && <Notice>{getApiError(release.error)}</Notice>}
            <div className="btn-row">
              <button type="submit" className="btn btn-primary" disabled={release.isPending}>
                {release.isPending ? <><Spinner />Sending…</> : "Send for approval"}
              </button>
              <button type="button" className="btn btn-secondary" onClick={() => setReleasing(false)}>Cancel</button>
            </div>
          </form>
        </SidePanel>
      )}
      <InvoiceTable invoices={c.invoices} currency={c.currency} team opening={open.isPending} onOpen={(id) => open.mutate(id)} />
      {open.isError && <div className="padded"><Notice>{getApiError(open.error)}</Notice></div>}
    </Card>
  );
}

/** What the vendor sent for a milestone; while they wait, approve it or reject it with a reason. */
function MilestoneReview({ c, milestone: m, money, path, token, onClose, onSaved }: {
  c: ContractDetail; milestone: ContractMilestone; money: (n: number) => string; path: string; token: string;
  onClose: () => void; onSaved: (c: ContractDetail) => void;
}) {
  const headers = authHeaders(token);
  const queryClient = useQueryClient();
  const [rejecting, setRejecting] = useState(false);
  const [reason, setReason] = useState("");
  const photos = useQuery({
    queryKey: ["milestone-photos", m.id, m.photos],
    queryFn: async () => (await api.get<MilestonePhoto[]>(`${path}/milestones/${m.id}/photos`, { headers })).data,
    staleTime: 0, gcTime: 0,  // the links expire
  });
  const decide = useMutation({
    mutationFn: async (approve: boolean) => (approve
      ? await api.put<ContractDetail>(`${path}/milestones/${m.id}/done`, { done: true }, { headers })
      : await api.put<ContractDetail>(`${path}/milestones/${m.id}/reject`, { reason: reason.trim() }, { headers })).data,
    onSuccess: (x) => { void queryClient.invalidateQueries({ queryKey: ["my-open-items"] }); onSaved(x); },
  });
  const deciding = !!m.requested_at && c.can_edit;
  return (
    <SidePanel open wide onOpenChange={(next) => { if (!next) onClose(); }} title={m.name}
      description={`${c.vendor_name} · ${m.line_label} · ${money(m.amount)}`}>
      <div className="stack">
        {m.request_note && <div><span className="field-label">{m.requested_by ? `Note from ${m.requested_by}` : "Vendor’s note"}</span><p className="pre-line">{m.request_note}</p></div>}
        {photos.isLoading && <div className="inline-loading"><Spinner />Loading photos…</div>}
        {photos.isError && <Notice>{getApiError(photos.error)}</Notice>}
        <div className="photo-grid">
          {photos.data?.map((p) => (
            <a key={p.id} href={p.url ?? undefined} target="_blank" rel="noreferrer" className="photo-tile">
              {p.mime_type.startsWith("image/") && p.url ? <img src={p.url} alt={p.file_name} loading="lazy" /> : <span className="photo-file">PDF</span>}
              <span className="cell-sub">{p.file_name} · {day(p.created_at)}</span>
            </a>
          ))}
        </div>
        {decide.isError && <Notice>{getApiError(decide.error)}</Notice>}
        {deciding && (rejecting ? (
          <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); decide.mutate(false); }}>
            <label className="field">
              <span className="field-label">What needs fixing</span>
              <textarea className="input" rows={3} maxLength={2000} required autoFocus value={reason} onChange={(e) => setReason(e.target.value)} />
              <span className="field-hint">{c.vendor_name} is emailed this and can send it again.</span>
            </label>
            <div className="btn-row">
              <button type="submit" className="btn btn-danger" disabled={decide.isPending || !reason.trim()}>{decide.isPending ? <><Spinner />Sending…</> : "Reject"}</button>
              <button type="button" className="btn btn-secondary" onClick={() => setRejecting(false)}>Back</button>
            </div>
          </form>
        ) : (
          <>
            <p className="field-hint">Once approved, {c.vendor_name} can invoice {money(m.amount)}.</p>
            <div className="btn-row">
              <button type="button" className="btn btn-primary" disabled={decide.isPending} onClick={() => decide.mutate(true)}>
                {decide.isPending ? <><Spinner />Saving…</> : "Approve"}</button>
              <button type="button" className="btn btn-danger-ghost" disabled={decide.isPending} onClick={() => setRejecting(true)}>Reject</button>
            </div>
          </>
        ))}
      </div>
    </SidePanel>
  );
}

function MilestonePanel({ c, milestone, path, token, onClose, onSaved }: {
  c: ContractDetail; milestone: ContractMilestone | null; path: string; token: string;
  onClose: () => void; onSaved: (c: ContractDetail) => void;
}) {
  const lines = c.lines.filter((l) => l.amount > 0);
  const [f, setF] = useState({ line_id: milestone?.line_id ?? lines[0]?.line_id ?? "", name: milestone?.name ?? "",
    due_date: milestone?.due_date ?? "", amount: milestone ? String(milestone.amount) : "" });
  const save = useMutation({
    mutationFn: async () => {
      const body = { line_id: f.line_id, name: f.name.trim(), due_date: f.due_date || null, amount: f.amount };
      const headers = authHeaders(token);
      return (milestone
        ? await api.put<ContractDetail>(`${path}/milestones/${milestone.id}`, body, { headers })
        : await api.post<ContractDetail>(`${path}/milestones`, body, { headers })).data;
    },
    onSuccess: onSaved,
  });
  const line = lines.find((l) => l.line_id === f.line_id);
  const others = c.milestones.filter((m) => m.line_id === f.line_id && m.id !== milestone?.id).reduce((s, m) => s + m.amount, 0);
  return (
    <SidePanel open onOpenChange={(next) => { if (!next) onClose(); }} title={milestone ? "Edit milestone" : "Add milestone"}
      description="A payable step of one line. The line's milestones together can't be more than the line.">
      <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); save.mutate(); }}>
        <SelectField label="Line" value={f.line_id} onChange={(e) => setF({ ...f, line_id: e.target.value })}>
          {lines.map((l) => <option key={l.line_id} value={l.line_id}>{l.label}</option>)}
        </SelectField>
        <Field label="Name" value={f.name} maxLength={200} required placeholder="Rough-in complete" onChange={(e) => setF({ ...f, name: e.target.value })} />
        <div className="form-grid">
          <Field label="Amount" type="number" min="0.01" step="0.01" required value={f.amount}
            hint={line ? `Up to ${formatMoney(line.amount - others, c.currency)} left on this line` : undefined}
            onChange={(e) => setF({ ...f, amount: e.target.value })} />
          <Field label="Due date (optional)" type="date" value={f.due_date} onChange={(e) => setF({ ...f, due_date: e.target.value })} />
        </div>
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={save.isPending || !f.name.trim() || !f.amount}>
            {save.isPending ? <><Spinner />Saving…</> : "Save"}
          </button>
          <button type="button" className="btn btn-secondary" onClick={onClose}>Cancel</button>
        </div>
      </form>
    </SidePanel>
  );
}
