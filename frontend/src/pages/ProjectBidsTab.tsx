import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BidPackage, type Organization, type ProjectBids, type ProjectDetail } from "../lib/api";
import { formatDateTime, formatMoney } from "../lib/format";
import { useProjectBudget, useTrades, useVendors } from "../lib/queries";
import { Badge, Card, Detail, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { BidComparisonCard } from "./BidComparisonCard";
import { CONTRACT_STATUS, PackageContract, useContracts } from "./ProjectContractsTab";
import { BID_STATUS as STATUS } from "./bidStatus";
import { ExpiryMark, average } from "./VendorsPage";
import { useSegment } from "../lib/route";
import { confirmAction, confirmDiscard } from "../components/Confirm";

const opened = (p: BidPackage) => p.invitations.filter((i) => i.opened_at).length;

/** An ISO time as a datetime-local value in the browser's time zone, and back. */
function toLocal(iso: string | null): string {
  if (!iso) return "";
  const d = new Date(iso);
  return new Date(d.getTime() - d.getTimezoneOffset() * 60000).toISOString().slice(0, 16);
}
const toIso = (local: string) => (local ? new Date(local).toISOString() : null);

/** A deadline as a date and a time box. One datetime box reads as empty in Chrome when only the date is
 *  picked, which saved packages with no deadline; the time starts at 5:00 PM, so a date is enough. */
function DeadlineField({ label, value, hint, required, onChange }: {
  label: string; value: string; hint: string; required?: boolean; onChange: (local: string) => void;
}) {
  const [date, time] = value ? value.split("T") : ["", ""];
  return (
    <div className="field">
      <span className="field-label">{label}</span>
      <div className="btn-row">
        <input className="input" type="date" aria-label={`${label} date`} required={required} value={date}
          onChange={(e) => onChange(e.target.value ? `${e.target.value}T${time || "17:00"}` : "")} />
        <input className="input" type="time" aria-label={`${label} time`} value={time || ""} disabled={!date}
          onChange={(e) => onChange(`${date}T${e.target.value || "17:00"}`)} />
      </div>
      <span className="field-hint">{hint}</span>
    </div>
  );
}

/** Task 8.4: the project's bid packages. A package opens as its own page with tabs. */
export function ProjectBidsTab({ project, organization, token, onOpenContract }: {
  project: ProjectDetail; organization: Organization; token: string;
  onOpenContract: (contractId: string) => void;
}) {
  const queryClient = useQueryClient();
  const queryKey = ["project-bids", organization.id, project.id];
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<ProjectBids>(`/projects/${project.id}/bids`, { headers: authHeaders(token) })).data,
  });
  const [openPart, setOpenId] = useSegment(3);
  const openId = openPart ?? null;
  const [creating, setCreating] = useState(false);
  const refresh = async () => {
    queryClient.invalidateQueries({ queryKey: ["trades", organization.id] });
    queryClient.invalidateQueries({ queryKey: ["bid-board", organization.id] });
    await queryClient.invalidateQueries({ queryKey });
  };

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading bids…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const { packages, can_edit: canEdit } = query.data;
  const bid = packages.find((p) => p.id === openId) ?? null;
  if (bid) {
    return <PackagePage key={bid.id} bid={bid} canEdit={canEdit} project={project} organization={organization} token={token}
      refresh={refresh} onBack={() => setOpenId(null)} onOpenContract={onOpenContract} />;
  }

  return (
    <Card flush title="Bid packages" description="Work you send to vendors to price."
      actions={canEdit && (
        <button type="button" className="btn btn-primary" onClick={() => setCreating(true)}>
          <Icon name="plus" size={16} />New package
        </button>
      )}>
      {packages.length === 0
        ? <EmptyState title="No bid packages yet" description="A package has a scope, files and the budget lines it covers." />
        : (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Package</th><th>Trade</th><th>Deadline</th><th className="num">Budget</th><th>Vendors</th><th>Status</th></tr></thead>
              <tbody>
                {packages.map((p) => (
                  <tr key={p.id}>
                    <td><button type="button" className="row-link" onClick={() => setOpenId(p.id)}>{p.name}</button></td>
                    <td>{p.trade_name ?? "—"}</td>
                    <td>{p.deadline ? formatDateTime(p.deadline) : "—"}</td>
                    <td className="num">{p.lines.length ? formatMoney(p.budget, organization.currency) : "—"}</td>
                    <td>{p.invitations.length ? `${p.invitations.length} invited, ${opened(p)} opened${p.bids_received ? `, ${p.bids_received} bid${p.bids_received === 1 ? "" : "s"}` : ""}` : "—"}</td>
                    <td>
                      <StatusChip tone={STATUS[p.status].tone}>{STATUS[p.status].label}</StatusChip>
                      {p.award?.status === "awarded" && <span className="cell-sub">{p.award.vendor_name}</span>}
                      {waiting(p) > 0 && <span className="cell-sub">{waiting(p)} question{waiting(p) === 1 ? "" : "s"} to answer</span>}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      {creating && (
        <SidePanel wide open onOpenChange={(next) => { if (!next) setCreating(false); }} title="New bid package"
          description="Save it as a draft, then add files and invite vendors.">
          <DraftForm bid={null} project={project} organization={organization} token={token} refresh={refresh}
            onCreated={(id) => { setCreating(false); setOpenId(id); }} onDirty={() => {}} />
        </SidePanel>
      )}
    </Card>
  );
}

type Refresh = () => Promise<void>;
type PackageTab = "details" | "vendors" | "questions" | "bids";
/** Questions still waiting while bidding is open. */
const waiting = (p: BidPackage) => (p.status === "open" ? p.questions.filter((q) => !q.answer).length : 0);

/** One package: what it is, who is invited, and the bids. */
function PackagePage({ bid, canEdit, project, organization, token, refresh, onBack, onOpenContract }: {
  bid: BidPackage; canEdit: boolean; project: ProjectDetail; organization: Organization; token: string;
  refresh: Refresh; onBack: () => void; onOpenContract: (contractId: string) => void;
}) {
  const path = `/projects/${project.id}/bids`;
  const draft = bid.status === "draft";
  const live = bid.status === "open";
  const [tabPart, setTab] = useSegment(4);
  const tab: PackageTab = (["details", "vendors", "questions", "bids"] as const).find((t) => t === tabPart)
    ?? (draft ? "details" : live ? "vendors" : "bids");
  const [dirty, setDirty] = useState(false);
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`${path}/${bid.id}`, { headers: authHeaders(token) }); },
    onSuccess: () => { onBack(); void refresh(); },
  });
  const cancel = useMutation({
    mutationFn: async () => { await api.post(`${path}/${bid.id}/cancel`, null, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const error = remove.error ?? cancel.error;
  const money = (amount: number) => formatMoney(amount, organization.currency);
  const canCancel = canEdit && (live || bid.status === "closed" || bid.status === "evaluating") && bid.award?.status !== "in_review";
  const facts = [bid.trade_name, bid.deadline && `Due ${formatDateTime(bid.deadline)}`, bid.lines.length > 0 && `Budget ${money(bid.budget)}`]
    .filter(Boolean).join(" · ");
  const go = async (next: PackageTab) => {
    if (dirty && !(await confirmDiscard())) return;
    setDirty(false);
    setTab(next);
  };
  const tabs: { id: PackageTab; label: string }[] = [
    { id: "details", label: "Details" },
    { id: "vendors", label: `Vendors (${bid.invitations.length})` },
    ...(draft ? [] : [{ id: "questions" as const, label: `Questions (${bid.questions.length})` }]),
    { id: "bids", label: `Bids (${bid.bids_received})` },
  ];

  return (
    <div className="stack">
      <div className="page-back"><button type="button" className="link-btn" onClick={async () => { if (!dirty || await confirmDiscard()) onBack(); }}>← All bid packages</button></div>
      <div className="package-head">
        <div>
          <h2 className="package-title">{bid.name} <StatusChip tone={STATUS[bid.status].tone}>{STATUS[bid.status].label}</StatusChip></h2>
          {facts && <p className="field-hint">{facts}</p>}
        </div>
        <div className="btn-row">
          {bid.status === "awarded" && (
            <PackageContract packageId={bid.id} projectId={project.id} organization={organization} token={token}
              canEdit={canEdit} onOpenContract={onOpenContract} />
          )}
          {canEdit && draft && (
            <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
              onClick={async () => { if (await confirmAction(`Delete ${bid.name}?`, { confirm: "Delete package", danger: true })) remove.mutate(); }}>Delete package</button>
          )}
          {canCancel && (
            <button type="button" className="btn btn-danger-ghost btn-sm" disabled={cancel.isPending}
              onClick={async () => { if (await confirmAction(`Cancel ${bid.name}?`, { detail: "Every invited vendor is emailed.", confirm: "Cancel package", danger: true })) cancel.mutate(); }}>Cancel package</button>
          )}
        </div>
      </div>
      {error && <Notice>{getApiError(error)}</Notice>}
      <NextStep bid={bid} canEdit={canEdit} project={project} organization={organization} token={token}
        go={(next) => go(next)} onOpenContract={onOpenContract} />
      <div className="tabs" role="tablist" aria-label="Bid package">
        {tabs.map((t) => (
          <button key={t.id} type="button" role="tab" aria-selected={tab === t.id}
            className={`tab${tab === t.id ? " active" : ""}`} onClick={() => go(t.id)}>{t.label}</button>
        ))}
      </div>

      {tab === "details" && (
        <Card>
          <div className="stack tab-body">
            {canEdit && draft
              ? <DraftForm bid={bid} project={project} organization={organization} token={token} refresh={refresh} onCreated={() => {}} onDirty={setDirty} />
              : (
                <dl className="details">
                  <Detail label="Scope" value={bid.scope && <span className="pre-line">{bid.scope}</span>} />
                  <Detail label="Trade" value={bid.trade_name} />
                  <Detail label="Deadline" value={bid.deadline && formatDateTime(bid.deadline)} />
                  <Detail label="Vendors price" value={bid.pricing === "total" ? "One total for the package" : "Each budget line"} />
                  <Detail label="Budget lines" value={bid.lines.map((l) => <div key={l.id}>{l.label} <span className="cell-sub">{money(l.budget)}</span></div>)} />
                  <Detail label="Budget" value={bid.lines.length > 0 && money(bid.budget)} />
                </dl>
              )}
            {canEdit && (live || bid.status === "closed") && <Deadline key={bid.deadline} bid={bid} path={path} token={token} refresh={refresh} />}
            <Files bid={bid} editable={canEdit && draft} path={path} token={token} refresh={refresh} />
            {(bid.addenda.length > 0 || (canEdit && live)) && <Addenda bid={bid} canEdit={canEdit && live} path={path} token={token} refresh={refresh} />}
          </div>
        </Card>
      )}

      {tab === "questions" && (
        <Card>
          <div className="stack tab-body">
            <Questions bid={bid} canEdit={canEdit && live} path={path} token={token} refresh={refresh} />
          </div>
        </Card>
      )}

      {tab === "vendors" && (
        <Card>
          <div className="stack tab-body">
            {bid.invitations.length > 0 && <Invited bid={bid} canEdit={canEdit && live} path={path} token={token} refresh={refresh} />}
            {bid.invitations.length === 0 && !(canEdit && (draft || live)) && <p className="field-hint">No vendors were invited.</p>}
            {canEdit && (draft || live) && (dirty
              ? <p className="field-hint">Save your changes on Details before inviting vendors.</p>
              : <InviteVendors key={bid.trade_id ?? ""} bid={bid} path={path} organizationId={organization.id} token={token} refresh={refresh} />)}
          </div>
        </Card>
      )}

      {tab === "bids" && (
        <>
          {!bid.opened_at && (
            <Card>
              <div className="stack tab-body">
                {canEdit
                  ? <Received bid={bid} path={path} token={token} refresh={refresh} />
                  : <p className="field-hint">{bid.bids_received} bid{bid.bids_received === 1 ? "" : "s"} received. Those who run bidding open and compare them.</p>}
              </div>
            </Card>
          )}
          {bid.opened_at && canEdit && <BidComparisonCard bid={bid} project={project} organization={organization} token={token} refresh={refresh} />}
          {bid.opened_at && !canEdit && <Card><p className="field-hint">The bids were opened. Those who run bidding compare them.</p></Card>}
        </>
      )}
    </div>
  );
}

type DraftProps = {
  bid: BidPackage | null; project: ProjectDetail; organization: Organization; token: string; refresh: Refresh;
  onCreated: (id: string) => void; onDirty: (dirty: boolean) => void;
};

function DraftForm({ bid, project, organization, token, refresh, onCreated, onDirty }: DraftProps) {
  const trades = useTrades(token, organization.id);
  const budget = useProjectBudget(token, organization.id, project.id);
  const [f, setF] = useState({ name: bid?.name ?? "", scope: bid?.scope ?? "", trade_id: bid?.trade_id ?? "", deadline: toLocal(bid?.deadline ?? null),
    pricing: bid?.pricing ?? "lines" });
  const [picked, setPicked] = useState<string[]>(bid?.lines.map((l) => l.id) ?? []);
  const change = (part: Partial<typeof f>) => { setF({ ...f, ...part }); onDirty(true); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { name: f.name.trim(), scope: f.scope, trade_id: f.trade_id || null, deadline: toIso(f.deadline), line_ids: picked, pricing: f.pricing };
      const path = `/projects/${project.id}/bids`;
      const headers = authHeaders(token);
      if (!bid) return (await api.post<{ id: string }>(path, body, { headers })).data.id;
      await api.patch(`${path}/${bid.id}`, body, { headers });
      return null;
    },
    onSuccess: async (id) => {
      await refresh();
      onDirty(false);
      if (id) onCreated(id);
    },
  });
  const lines = budget.data?.budget?.status === "approved" ? budget.data.lines : [];
  const total = lines.filter((l) => picked.includes(l.id)).reduce((sum, l) => sum + l.revised_amount, 0);

  return (
    <form onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
      <fieldset className="stack" disabled={save.isPending}>
        <Field label="Name" value={f.name} maxLength={200} required autoFocus={!bid} onChange={(e) => change({ name: e.target.value })} />
        <label className="field">
          <span className="field-label">Scope of work</span>
          <textarea className="input textarea" rows={5} maxLength={20000} value={f.scope} onChange={(e) => change({ scope: e.target.value })} />
        </label>
        <div className="form-grid">
          <SelectField label="Trade (optional)" value={f.trade_id} hint="Used to suggest vendors" onChange={(e) => change({ trade_id: e.target.value })}>
            <option value="">No trade</option>
            {(trades.data ?? []).filter((t) => t.is_active || t.id === f.trade_id).map((t) => <option key={t.id} value={t.id}>{t.name}</option>)}
          </SelectField>
          <DeadlineField label="Deadline" value={f.deadline} hint="Your local time" onChange={(deadline) => change({ deadline })} />
        </div>
        <h3>Budget lines</h3>
        <p className="field-hint">What this package pays for. Vendors see these names, never the amounts.</p>
        <SelectField label="Vendors price" value={f.pricing} onChange={(e) => change({ pricing: e.target.value as "lines" | "total" })}>
          <option value="lines">Each budget line</option>
          <option value="total">One total for the package</option>
        </SelectField>
        {budget.isError && <Notice>{getApiError(budget.error)}</Notice>}
        {budget.isSuccess && lines.length === 0 && <p className="field-hint">The project needs an approved budget first.</p>}
        <div className="bid-lines">
          {lines.map((l) => (
            <label key={l.id} className="check-inline">
              <input type="checkbox" checked={picked.includes(l.id)}
                onChange={(e) => { setPicked(e.target.checked ? [...picked, l.id] : picked.filter((id) => id !== l.id)); onDirty(true); }} />
              <span>{[`${l.cost_code} ${l.cost_code_name}`, l.description, l.phase_name].filter(Boolean).join(" · ")}</span>
              <span className="grid-spacer" />
              <span>{formatMoney(l.revised_amount, organization.currency)}</span>
            </label>
          ))}
        </div>
        {picked.length > 0 && <p className="field-hint">Total budget: {formatMoney(total, organization.currency)}</p>}
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        <div className="btn-row">
          <button type="submit" className="btn btn-primary" disabled={!f.name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : bid ? "Save draft" : "Create draft"}
          </button>
        </div>
      </fieldset>
    </form>
  );
}

type PartProps = { bid: BidPackage; path: string; token: string; refresh: Refresh };

function Files({ bid, editable, path, token, refresh }: PartProps & { editable: boolean }) {
  const base = `${path}/${bid.id}/files`;
  const upload = useMutation({
    mutationFn: async (file: File) => {
      const form = new FormData();
      form.append("file", file);
      await api.post(base, form, { headers: authHeaders(token) });
    },
    onSuccess: refresh,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      window.location.assign((await api.get<{ url: string }>(`${base}/${id}/link`, { headers: authHeaders(token) })).data.url);
    },
  });
  const remove = useMutation({
    mutationFn: async (id: string) => { await api.delete(`${base}/${id}`, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const error = upload.error ?? open.error ?? remove.error;
  return (
    <div className="stack bid-section">
      <h3>Files for vendors</h3>
      {bid.files.length === 0 && <p className="field-hint">No files.</p>}
      <ul className="team-list">
        {bid.files.map((d) => (
          <li key={d.id} className="team-row">
            <div className="person-text">
              <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(d.id)}>{d.file_name}</button>
              <span className="cell-sub">{d.addendum_number && `${d.addendum_number} · `}{Math.max(1, Math.round(d.file_size / 1024))} KB</span>
            </div>
            {editable && !d.addendum_number && (
              <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
                onClick={async () => { if (await confirmAction(`Remove ${d.file_name}?`, { confirm: "Remove", danger: true })) remove.mutate(d.id); }}>Remove</button>
            )}
          </li>
        ))}
      </ul>
      {editable && (
        <Field label="Add a file" type="file" accept=".pdf,.png,.jpg,.jpeg,.xlsx" disabled={upload.isPending}
          hint="PDF, PNG, JPEG or Excel, up to 25 MB. Once vendors are invited, new files go out as an addendum."
          onChange={(e) => { const file = e.target.files?.[0]; if (file) upload.mutate(file); e.target.value = ""; }} />
      )}
      {upload.isPending && <div className="inline-loading"><Spinner />Uploading…</div>}
      {error && <Notice>{getApiError(error)}</Notice>}
    </div>
  );
}

function Received({ bid, path, token, refresh }: PartProps) {
  const open = useMutation({
    mutationFn: async () => { await api.post(`${path}/${bid.id}/open`, null, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const count = `${bid.bids_received} bid${bid.bids_received === 1 ? "" : "s"} received.`;
  if (bid.status === "cancelled" && !bid.opened_at) return null;
  return (
    <div className="stack bid-section">
      <h3>Bids</h3>
      {bid.status === "closed" && bid.bids_received > 0
          ? (
            <>
              <p className="field-hint">{count} Prices are sealed until you open them. After that the deadline can't change.</p>
              <div className="btn-row">
                <button type="button" className="btn btn-primary" disabled={open.isPending}
                  onClick={async () => { if (await confirmAction("Open the bids?", { detail: "After this the deadline can't change.", confirm: "Open bids" })) open.mutate(); }}>
                  {open.isPending ? <><Spinner />Opening…</> : "Open bids"}
                </button>
              </div>
            </>
          )
          : <p className="field-hint">{count} {bid.status === "open" && "Prices are sealed until the deadline."}</p>}
      {open.isError && <Notice>{getApiError(open.error)}</Notice>}
    </div>
  );
}

function Invited({ bid, canEdit, path, token, refresh }: PartProps & { canEdit: boolean }) {
  const resend = useMutation({
    mutationFn: async (id: string) => { await api.post(`${path}/${bid.id}/invitations/${id}/resend`, null, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  return (
    <div className="stack bid-section">
      <h3>Invited vendors</h3>
      <ul className="team-list">
        {bid.invitations.map((i) => (
          <li key={i.id} className="team-row">
            <div className="person-text">
              <span className="cell-title">{i.vendor_name} <Badge tone={i.submitted_at ? "primary" : i.opened_at ? "success" : "neutral"}>{i.submitted_at ? "Bid received" : i.opened_at ? "Opened" : "Sent"}</Badge></span>
              <span className="cell-sub">{i.contact_name} · {i.email}{i.submitted_at ? ` · bid ${formatDateTime(i.submitted_at)}${i.versions > 1 ? ` (version ${i.versions})` : ""}`
                : i.sent_at && ` · sent ${formatDateTime(i.sent_at)}`}{!i.submitted_at && i.reminder_sent_at && ` · reminded ${formatDateTime(i.reminder_sent_at)}`}</span>
            </div>
            {canEdit && (
              <button type="button" className="btn btn-ghost btn-sm" disabled={resend.isPending}
                onClick={async () => { if (await confirmAction(`Send ${i.vendor_name} a new link?`, { detail: "The old one stops working.", confirm: "Send new link" })) resend.mutate(i.id); }}>Resend</button>
            )}
          </li>
        ))}
      </ul>
      {resend.isError && <Notice>{getApiError(resend.error)}</Notice>}
    </div>
  );
}

function InviteVendors({ bid, path, organizationId, token, refresh }: PartProps & { organizationId: string }) {
  const vendors = useVendors(token, organizationId);
  const [picked, setPicked] = useState<string[]>([]);
  const [all, setAll] = useState(!bid.trade_id);
  const invite = useMutation({
    mutationFn: async () => { await api.post(`${path}/${bid.id}/invitations`, { vendor_ids: picked }, { headers: authHeaders(token) }); },
    onSuccess: () => { setPicked([]); return refresh(); },
  });
  const missing = [
    !bid.scope && "a scope", bid.lines.length === 0 && "a budget line",
    (!bid.deadline || new Date(bid.deadline) <= new Date()) && "a deadline in the future",
  ].filter(Boolean);
  const invited = new Set(bid.invitations.map((i) => i.vendor_id));
  const inTrade = (v: { trades: { id: string }[] }) => v.trades.some((t) => t.id === bid.trade_id);
  const choices = (vendors.data ?? [])
    .filter((v) => v.is_active && !invited.has(v.id) && (all || inTrade(v) || picked.includes(v.id)))
    .sort((a, b) => Number(inTrade(b)) - Number(inTrade(a)) || Number(average(b) ?? 0) - Number(average(a) ?? 0));

  return (
    <div className="stack bid-section">
      <h3>Invite vendors</h3>
      {missing.length > 0 && <p className="field-hint">Before inviting, add {missing.join(", ")}.</p>}
      {bid.trade_id && (
        <label className="check-inline">
          <input type="checkbox" checked={all} onChange={(e) => setAll(e.target.checked)} />
          Show vendors outside {bid.trade_name} too
        </label>
      )}
      {vendors.isError && <Notice>{getApiError(vendors.error)}</Notice>}
      {vendors.isSuccess && choices.length === 0 && <p className="field-hint">No {all ? "" : "suggested "}vendors left to invite.</p>}
      <ul className="team-list">
        {choices.map((v) => {
          const contact = v.contacts.find((c) => c.is_primary);
          return (
            <li key={v.id} className="team-row">
              <label className="check-inline">
                <input type="checkbox" checked={picked.includes(v.id)} disabled={!contact || missing.length > 0}
                  onChange={(e) => setPicked(e.target.checked ? [...picked, v.id] : picked.filter((id) => id !== v.id))} />
                <span className="person-text">
                  <span className="cell-title">{v.company_name}{bid.trade_id && inTrade(v) && <Badge tone="primary">Suggested</Badge>}</span>
                  <span className="cell-sub">{contact ? contact.email : "Can't be invited yet: add a primary contact with an email on the Vendors page."}{average(v) && ` · rating ${average(v)}`}</span>
                </span>
              </label>
              <span className="vendor-marks">
                <ExpiryMark label="Insurance" date={v.insurance_expires_on} missing />
                <ExpiryMark label="License" date={v.license_expires_on} />
              </span>
            </li>
          );
        })}
      </ul>
      <div className="btn-row">
        <button type="button" className="btn btn-primary" disabled={picked.length === 0 || missing.length > 0 || invite.isPending}
          onClick={async () => {
            if (bid.status !== "draft" || await confirmAction("Send the invitations?", { detail: "After this only the deadline can change.", confirm: "Send" })) invite.mutate();
          }}>
          {invite.isPending ? <><Spinner />Sending…</> : picked.length > 1 ? `Send ${picked.length} invitations` : "Send invitation"}
        </button>
        {picked.length === 0 && missing.length === 0 && choices.length > 0 && <span className="field-hint">Tick the vendors to invite.</span>}
      </div>
      {invite.isError && <Notice>{getApiError(invite.error)}</Notice>}
    </div>
  );
}

function Deadline({ bid, path, token, refresh }: PartProps) {
  const [value, setValue] = useState(toLocal(bid.deadline));
  const save = useMutation({
    mutationFn: async () => { await api.put(`${path}/${bid.id}/deadline`, { deadline: toIso(value) }, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  return (
    <form className="stack bid-section" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
      <h3>Change the deadline</h3>
      <DeadlineField label="New deadline" required value={value} hint="Your local time. Every invited vendor is emailed."
        onChange={setValue} />
      <div className="btn-row">
        <button type="submit" className="btn btn-secondary" disabled={save.isPending || !value || value === toLocal(bid.deadline)}>Change deadline</button>
      </div>
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
    </form>
  );
}

/** What to do next on this package, so nobody has to guess after each step. */
function NextStep({ bid, canEdit, project, organization, token, go, onOpenContract }: {
  bid: BidPackage; canEdit: boolean; project: ProjectDetail; organization: Organization; token: string;
  go: (tab: PackageTab) => void; onOpenContract: (contractId: string) => void;
}) {
  const contracts = useContracts(token, organization.id, project.id);
  const contract = (contracts.data ?? []).find((c) => c.package_id === bid.id && c.status !== "terminated");
  const link = (label: string, tab: PackageTab) => <> <button type="button" className="link-btn" onClick={() => go(tab)}>{label}</button></>;
  const missing = [!bid.scope && "a scope", bid.lines.length === 0 && "budget lines",
    (!bid.deadline || new Date(bid.deadline) <= new Date()) && "a future deadline"].filter(Boolean);
  const asked = waiting(bid);
  let step: React.ReactNode = null;
  if (bid.status === "draft") {
    step = missing.length ? <>Add {missing.join(", ")}, then invite vendors.{link("Details", "details")}</>
      : <>Invite vendors. After that only the deadline can change, and new files go out as addenda.{link("Vendors", "vendors")}</>;
  } else if (bid.status === "open") {
    const bids = `${bid.bids_received} of ${bid.invitations.length} vendors have bid`;
    step = asked ? <>{asked} question{asked === 1 ? " is" : "s are"} waiting for an answer. {bids}.{link("Questions", "questions")}</>
      : <>Bidding is open until {bid.deadline && formatDateTime(bid.deadline)}. {bids}. Vendors who haven't bid get a reminder 2 days before.</>;
  } else if (bid.status === "closed") {
    step = bid.bids_received ? <>The deadline has passed. Open the bids to compare them.{link("Bids", "bids")}</>
      : <>No bids came in. Move the deadline on Details, or cancel the package.</>;
  } else if (bid.status === "evaluating") {
    step = bid.award?.status === "in_review" ? <>The award to {bid.award.vendor_name} is waiting for approval in Approvals.</>
      : <>Compare the bids and recommend one for award. It goes for approval.{link("Bids", "bids")}</>;
  } else if (bid.status === "awarded") {
    step = !contract ? <>Awarded to {bid.award?.vendor_name}. Next, create the contract with the button above.</>
      : contract.status === "draft" ? <>Contract {contract.contract_number} is a draft. Open it to check the terms and get it signed.{" "}
        <button type="button" className="link-btn" onClick={() => onOpenContract(contract.id)}>Open contract</button></>
      : <>Done: contract {contract.contract_number} is {CONTRACT_STATUS[contract.status].label.toLowerCase()}.</>;
  }
  if (!step || (!canEdit && bid.status !== "awarded")) return null;
  return <Notice tone={bid.status === "awarded" && contract?.status === "executed" ? "success" : "info"}><strong>Next step: </strong>{step}</Notice>;
}

/** Questions vendors asked through their link. An answer goes to every invited vendor. */
function Questions({ bid, canEdit, path, token, refresh }: PartProps & { canEdit: boolean }) {
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const send = useMutation({
    mutationFn: async (id: string) => {
      await api.post(`${path}/${bid.id}/questions/${id}/answer`, { answer: drafts[id] }, { headers: authHeaders(token) });
    },
    onSuccess: refresh,
  });
  return (
    <div className="stack bid-section">
      <h3>Questions from vendors</h3>
      <p className="field-hint">Vendors ask through their bid link while bidding is open. Your answer is emailed to every invited vendor, without the asker's name.</p>
      {bid.questions.length === 0 && <p className="field-hint">No questions yet.</p>}
      <ul className="team-list">
        {bid.questions.map((q) => (
          <li key={q.id} className="question">
            <span className="cell-sub">{q.vendor_name} · {formatDateTime(q.asked_at)}</span>
            <p className="pre-line"><strong>Q:</strong> {q.question}</p>
            {q.answer
              ? <p className="pre-line"><strong>A:</strong> {q.answer} <span className="cell-sub">{q.answered_by} · {q.answered_at && formatDateTime(q.answered_at)}</span></p>
              : canEdit
                ? (
                  <form className="stack" onSubmit={async (e: FormEvent) => {
                    e.preventDefault();
                    if (await confirmAction("Send this answer to every invited vendor?", { confirm: "Send answer" })) send.mutate(q.id);
                  }}>
                    <textarea className="input textarea" rows={3} maxLength={10000} required placeholder="Your answer"
                      value={drafts[q.id] ?? ""} onChange={(e) => setDrafts({ ...drafts, [q.id]: e.target.value })} />
                    <div className="btn-row">
                      <button type="submit" className="btn btn-primary btn-sm" disabled={send.isPending || !(drafts[q.id] ?? "").trim()}>Answer all vendors</button>
                    </div>
                  </form>
                )
                : <Badge tone="neutral">Not answered</Badge>}
          </li>
        ))}
      </ul>
      {send.isError && <Notice>{getApiError(send.error)}</Notice>}
    </div>
  );
}

/** Numbered changes issued while bidding is open, each emailed to every invited vendor. */
function Addenda({ bid, canEdit, path, token, refresh }: PartProps & { canEdit: boolean }) {
  const [title, setTitle] = useState("");
  const [details, setDetails] = useState("");
  const [files, setFiles] = useState<File[]>([]);
  const [writing, setWriting] = useState(false);
  const issue = useMutation({
    mutationFn: async () => {
      const form = new FormData();
      form.append("title", title.trim());
      form.append("description", details);
      files.forEach((f) => form.append("files", f));
      await api.post(`${path}/${bid.id}/addenda`, form, { headers: authHeaders(token) });
    },
    onSuccess: async () => { setTitle(""); setDetails(""); setFiles([]); setWriting(false); await refresh(); },
  });
  return (
    <div className="stack bid-section">
      <div className="setting-row">
        <h3>Addenda</h3>
        {canEdit && <button type="button" className="btn btn-secondary btn-sm" onClick={() => setWriting(true)}>Issue addendum</button>}
      </div>
      {bid.addenda.length === 0 && <p className="field-hint">No addenda. Changed drawings or scope after inviting? Issue an addendum.</p>}
      <ul className="team-list">
        {bid.addenda.map((a) => (
          <li key={a.id} className="question">
            <span className="cell-title">{a.number}: {a.title}</span>
            <span className="cell-sub">Issued {formatDateTime(a.issued_at)}</span>
            {a.description && <p className="pre-line">{a.description}</p>}
          </li>
        ))}
      </ul>
      {canEdit && writing && (
        <SidePanel open center onOpenChange={(next) => { if (!next) setWriting(false); }} title={`Issue addendum ${bid.addenda.length + 1}`}
          description="It gets the next number and every invited vendor is emailed. Move the deadline too if they need more time.">
        <form className="stack" onSubmit={async (e: FormEvent) => {
          e.preventDefault();
          if (await confirmAction("Issue this addendum?", { detail: "Every invited vendor is emailed.", confirm: "Issue addendum" })) issue.mutate();
        }}>
          <Field label="Title" value={title} maxLength={200} required placeholder="Revised electrical drawings" onChange={(e) => setTitle(e.target.value)} />
          <label className="field">
            <span className="field-label">Details (optional)</span>
            <textarea className="input textarea" rows={3} maxLength={10000} value={details} onChange={(e) => setDetails(e.target.value)} />
          </label>
          <Field label="Files (optional)" type="file" multiple accept=".pdf,.png,.jpg,.jpeg,.xlsx"
            hint="PDF, PNG, JPEG or Excel, up to 25 MB each, 5 at most" onChange={(e) => setFiles(Array.from(e.target.files ?? []).slice(0, 5))} />
          {issue.isError && <Notice>{getApiError(issue.error)}</Notice>}
          <div className="btn-row">
            <button type="submit" className="btn btn-primary" disabled={issue.isPending || !title.trim()}>
              {issue.isPending ? <><Spinner />Issuing…</> : "Issue addendum"}
            </button>
            <button type="button" className="btn btn-secondary" onClick={() => setWriting(false)}>Cancel</button>
          </div>
        </form>
        </SidePanel>
      )}
    </div>
  );
}
