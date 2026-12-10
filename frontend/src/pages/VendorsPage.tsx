import { useMemo, useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BidPackage, type Organization, type VendorRow } from "../lib/api";
import { formatDate, formatDateTime, formatMoney } from "../lib/format";
import { useTrades, useVendors } from "../lib/queries";
import { Badge, Card, Detail, EmptyState, Field, Icon, Notice, PageHeader, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { ImportPanel, VENDOR_IMPORT } from "../components/ImportPanel";
import { BID_STATUS } from "./bidStatus";
import { confirmAction } from "../components/Confirm";

const day = (iso: string) => formatDate(`${iso}T12:00:00`);

/** How close an expiry date is, as Procore marks it: expired from the day after, expiring soon within 14 days. */
export function ExpiryMark({ label, date, missing }: { label: string; date: string | null; missing?: boolean }) {
  if (!date) return missing ? <StatusChip tone="grey">{label}: not given</StatusChip> : null;
  const now = new Date();
  const days = Math.round((Date.parse(`${date}T00:00:00Z`) - Date.UTC(now.getFullYear(), now.getMonth(), now.getDate())) / 86_400_000);
  if (days < 0) return <StatusChip tone="red">{label} expired</StatusChip>;
  if (days <= 14) return <StatusChip tone="amber">{label} expiring soon</StatusChip>;
  return null;
}

export function average(v: VendorRow): string | null {
  const scores = [v.rating_performance, v.rating_quality, v.rating_payment].filter((s): s is number => s !== null);
  return scores.length ? (scores.reduce((a, b) => a + b, 0) / scores.length).toFixed(1) : null;
}

/** Task 8.2: the company's vendors. Everyone reads them; Manage vendors edits. */
export function VendorsPage({ organization, token, canManage, onOpenPackage }: {
  organization: Organization; token: string; canManage: boolean; onOpenPackage: (projectId: string, packageId: string) => void;
}) {
  const query = useVendors(token, organization.id);
  // panel: the add or edit form. page: the vendor being viewed.
  const [panel, setPanel] = useState<{ id: string | null } | null>(null);
  const [page, setPage] = useState<string | null>(null);
  const [importing, setImporting] = useState(false);
  const [search, setSearch] = useState("");
  const [trade, setTrade] = useState("");
  const [state, setState] = useState("active");
  const vendors = useMemo(() => query.data ?? [], [query.data]);
  const tradesInUse = useMemo(() => {
    const found = new Map(vendors.flatMap((v) => v.trades).map((t) => [t.id, t.name]));
    return [...found.entries()].sort((a, b) => a[1].localeCompare(b[1]));
  }, [vendors]);
  const text = search.trim().toLowerCase();
  const shown = vendors.filter((v) =>
    (state === "all" || v.is_active === (state === "active"))
    && (!trade || v.trades.some((t) => t.id === trade))
    && (!text || [v.company_name, ...v.contacts.flatMap((c) => [c.full_name, c.email])].join(" ").toLowerCase().includes(text)));
  const vendor = vendors.find((v) => v.id === panel?.id) ?? null;
  const viewed = vendors.find((v) => v.id === page) ?? null;
  const form = (
    <VendorPanel key={panel?.id ?? (panel ? "new" : "closed")} open={panel !== null} vendor={vendor}
      organizationId={organization.id} token={token} onClose={() => setPanel(null)} />
  );

  if (viewed) {
    return (
      <>
        <VendorPage key={viewed.id} vendor={viewed} canManage={canManage} organization={organization} token={token}
          onBack={() => setPage(null)} onEdit={() => setPanel({ id: viewed.id })} onOpenPackage={onOpenPackage} />
        {form}
      </>
    );
  }

  return (
    <>
      <PageHeader title="Vendors" description="The subcontractors, suppliers and consultants your company works with."
        actions={canManage && (
          <>
            <button type="button" className="btn btn-secondary" onClick={() => setImporting(true)}>Import</button>
            <button type="button" className="btn btn-primary" onClick={() => setPanel({ id: null })}>
              <Icon name="plus" size={16} />Add vendor
            </button>
          </>
        )} />
      <Card flush>
        <div className="padded vendor-filters">
          <Field label="Search" value={search} placeholder="Name, contact or email" onChange={(e) => setSearch(e.target.value)} />
          <SelectField label="Trade" value={trade} onChange={(e) => setTrade(e.target.value)}>
            <option value="">All trades</option>
            {tradesInUse.map(([id, name]) => <option key={id} value={id}>{name}</option>)}
          </SelectField>
          <SelectField label="Status" value={state} onChange={(e) => setState(e.target.value)}>
            <option value="active">Active</option>
            <option value="off">Off</option>
            <option value="all">All</option>
          </SelectField>
        </div>
        {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
        {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
        {query.isSuccess && shown.length === 0 && (
          <EmptyState title={vendors.length ? "No vendors match" : "No vendors yet"}
            description={vendors.length ? "Change the search or filters." : "Add the firms you invite to bid, or import them from a spreadsheet."} />
        )}
        {shown.length > 0 && (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Vendor</th><th>Trades</th><th>Primary contact</th><th>Rating</th><th>Warnings</th></tr></thead>
              <tbody>
                {shown.map((v) => {
                  const primary = v.contacts.find((c) => c.is_primary);
                  return (
                    <tr key={v.id}>
                      <td>
                        <span className="cell-title">
                          <button type="button" className="row-link" onClick={() => setPage(v.id)}>{v.company_name}</button>
                          {!v.is_active && <Badge>Off</Badge>}
                        </span>
                      </td>
                      <td>{v.trades.map((t) => t.name).join(", ") || "—"}</td>
                      <td>{primary ? <>{primary.full_name}<span className="cell-sub">{primary.email}</span></> : "—"}</td>
                      <td>{average(v) ?? "—"}</td>
                      <td className="vendor-marks">
                        <ExpiryMark label="Insurance" date={v.insurance_expires_on} missing />
                        <ExpiryMark label="License" date={v.license_expires_on} />
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
        )}
      </Card>
      {form}
      {importing && <ImportPanel open kind={VENDOR_IMPORT} organizationId={organization.id} token={token} onClose={() => setImporting(false)} />}
    </>
  );
}

type ContactDraft = { key: number; id: string | null; full_name: string; email: string; phone: string; is_primary: boolean };
let nextKey = 1;

/** Adding or editing a vendor. Only those who manage vendors open it. */
function VendorPanel({ open, vendor, organizationId, token, onClose }: {
  open: boolean; vendor: VendorRow | null; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const trades = useTrades(token, organizationId);
  const [f, setF] = useState({
    company_name: vendor?.company_name ?? "", address: vendor?.address ?? "", city: vendor?.city ?? "", state: vendor?.state ?? "", license_number: vendor?.license_number ?? "",
    license_expires_on: vendor?.license_expires_on ?? "", insurance_expires_on: vendor?.insurance_expires_on ?? "",
    rating_performance: String(vendor?.rating_performance ?? ""), rating_quality: String(vendor?.rating_quality ?? ""),
    rating_payment: String(vendor?.rating_payment ?? ""), rating_note: vendor?.rating_note ?? "",
  });
  const [active, setActive] = useState(vendor?.is_active ?? true);
  const [picked, setPicked] = useState<string[]>(vendor?.trades.map((t) => t.id) ?? []);
  const [contacts, setContacts] = useState<ContactDraft[]>(() =>
    (vendor?.contacts ?? []).map((c) => ({ ...c, key: nextKey++, phone: c.phone ?? "" })));
  const set = (key: keyof typeof f) => (e: { target: { value: string } }) => setF({ ...f, [key]: e.target.value });
  const score = (value: string) => (value === "" ? null : Number(value));
  const save = useMutation({
    mutationFn: async () => {
      const body = {
        ...f, license_expires_on: f.license_expires_on || null, insurance_expires_on: f.insurance_expires_on || null,
        rating_performance: score(f.rating_performance), rating_quality: score(f.rating_quality), rating_payment: score(f.rating_payment),
        is_active: active, trade_ids: picked,
        contacts: contacts.map(({ id, full_name, email, phone, is_primary }) => ({ id, full_name, email, phone: phone || null, is_primary })),
      };
      if (vendor) await api.patch(`/vendors/${vendor.id}`, body, { headers: authHeaders(token) });
      else await api.post("/vendors", body, { headers: authHeaders(token) });
    },
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ["vendors", organizationId] });
      queryClient.invalidateQueries({ queryKey: ["trades", organizationId] });
      onClose();
    },
  });
  const change = (key: number, part: Partial<ContactDraft>) => setContacts(contacts.map((c) => (c.key === key ? { ...c, ...part } : c)));
  const options = (trades.data ?? []).filter((t) => t.is_active || picked.includes(t.id));

  return (
    <SidePanel wide open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={vendor ? vendor.company_name : "New vendor"}
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={save.isPending}>Cancel</button>
          <button type="submit" form="vendor-form" className="btn btn-primary" disabled={save.isPending || !f.company_name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : vendor ? "Save vendor" : "Add vendor"}
          </button>
        </>
      )}>
      <form id="vendor-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={save.isPending}>
          <Field label="Company name" value={f.company_name} maxLength={255} required autoFocus={!vendor} onChange={set("company_name")} />
          <Field label="Address (optional)" value={f.address} maxLength={500} onChange={set("address")} />
          <div className="form-grid">
            <Field label="City (optional)" value={f.city} maxLength={100} onChange={set("city")} />
            <Field label="State (optional)" value={f.state} maxLength={50} onChange={set("state")} />
          </div>

          <h3>Trades</h3>
          {trades.isError && <Notice>{getApiError(trades.error)}</Notice>}
          <div className="vendor-trades">
            {options.map((t) => (
              <label key={t.id} className="check-inline">
                <input type="checkbox" checked={picked.includes(t.id)}
                  onChange={(e) => setPicked(e.target.checked ? [...picked, t.id] : picked.filter((id) => id !== t.id))} />
                {t.name}
              </label>
            ))}
          </div>

          <h3>Contacts</h3>
          <p className="field-hint">People at this company. Bid invitations go to them.</p>
          {contacts.map((c) => (
            <div key={c.key} className="vendor-contact">
              <div className="form-grid">
                <Field label="Contact name" value={c.full_name} maxLength={255} required onChange={(e) => change(c.key, { full_name: e.target.value })} />
                <Field label="Email" type="email" value={c.email} maxLength={255} required onChange={(e) => change(c.key, { email: e.target.value })} />
                <Field label="Phone (optional)" value={c.phone} maxLength={50} onChange={(e) => change(c.key, { phone: e.target.value })} />
              </div>
              <div className="btn-row">
                <label className="check-inline">
                  <input type="radio" name="primary-contact" checked={c.is_primary}
                    onChange={() => setContacts(contacts.map((x) => ({ ...x, is_primary: x.key === c.key })))} />
                  Primary
                </label>
                <button type="button" className="btn btn-danger-ghost btn-sm"
                  onClick={() => setContacts(contacts.filter((x) => x.key !== c.key))}>Remove</button>
              </div>
            </div>
          ))}
          <button type="button" className="btn btn-secondary" disabled={contacts.length >= 20}
            onClick={() => setContacts([...contacts, { key: nextKey++, id: null, full_name: "", email: "", phone: "", is_primary: contacts.length === 0 }])}>
            <Icon name="plus" size={16} />Add contact
          </button>

          <h3>License and insurance</h3>
          <div className="form-grid">
            <Field label="License number" value={f.license_number} maxLength={80} onChange={set("license_number")} />
            <Field label="License expires" type="date" value={f.license_expires_on} onChange={set("license_expires_on")} />
            <Field label="Insurance expires" type="date" value={f.insurance_expires_on} onChange={set("insurance_expires_on")} />
          </div>

          <h3>Rating</h3>
          <div className="form-grid">
            {([["rating_performance", "Past performance"], ["rating_quality", "Quality"], ["rating_payment", "Payment terms"]] as const).map(([key, label]) => (
              <SelectField key={key} label={label} value={f[key]} onChange={set(key)}>
                <option value="">Not rated</option>
                {[1, 2, 3, 4, 5].map((n) => <option key={n} value={n}>{n}{n === 1 ? " (poor)" : n === 5 ? " (excellent)" : ""}</option>)}
              </SelectField>
            ))}
          </div>
          <label className="field">
            <span className="field-label">Rating note</span>
            <textarea className="input textarea" rows={2} maxLength={2000} value={f.rating_note} onChange={set("rating_note")} />
          </label>

          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Active (can be invited to bid)
          </label>
          {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

type VendorDocument = { id: string; document_type: string; file_name: string; file_size: number; uploaded_at: string };
const TYPES: Record<string, string> = { w9: "W-9", insurance_certificate: "Insurance certificate", license: "License", other: "Other" };

/** Task 8.3, simplified: files on the vendor. Only Manage vendors reaches this. */
function VendorDocuments({ vendorId, token }: { vendorId: string; token: string }) {
  const queryClient = useQueryClient();
  const queryKey = ["vendor-documents", vendorId];
  const path = `/vendors/${vendorId}/documents`;
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<VendorDocument[]>(path, { headers: authHeaders(token) })).data,
  });
  const [type, setType] = useState("insurance_certificate");
  const refresh = () => queryClient.invalidateQueries({ queryKey });
  const upload = useMutation({
    mutationFn: async (file: File) => {
      const form = new FormData();
      form.append("document_type", type);
      form.append("file", file);
      await api.post(path, form, { headers: authHeaders(token) });
    },
    onSuccess: refresh,
  });
  const open = useMutation({
    mutationFn: async (id: string) => {
      const { url } = (await api.get<{ url: string }>(`${path}/${id}/link`, { headers: authHeaders(token) })).data;
      window.location.assign(url);
    },
  });
  const remove = useMutation({
    mutationFn: async (id: string) => { await api.delete(`${path}/${id}`, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const error = upload.error ?? open.error ?? remove.error ?? query.error;

  return (
    <div className="stack">
      <p className="field-hint">Only people who manage vendors can see these. Changes here are saved straight away.</p>
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      <ul className="team-list">
        {query.data?.map((d) => (
          <li key={d.id} className="team-row">
            <div className="person-text">
              <button type="button" className="row-link" disabled={open.isPending} onClick={() => open.mutate(d.id)}>{d.file_name}</button>
              <span className="cell-sub">{TYPES[d.document_type] ?? d.document_type} · {Math.max(1, Math.round(d.file_size / 1024))} KB · {formatDate(d.uploaded_at)}</span>
            </div>
            <button type="button" className="btn btn-danger-ghost btn-sm" disabled={remove.isPending}
              onClick={async () => { if (await confirmAction(`Remove ${d.file_name}?`, { confirm: "Remove", danger: true })) remove.mutate(d.id); }}>Remove</button>
          </li>
        ))}
      </ul>
      <div className="form-grid">
        <SelectField label="Document type" value={type} onChange={(e) => setType(e.target.value)}>
          {Object.entries(TYPES).map(([key, label]) => <option key={key} value={key}>{label}</option>)}
        </SelectField>
        <Field label="Add a file" type="file" accept=".pdf,.png,.jpg,.jpeg" disabled={upload.isPending} hint="PDF, PNG or JPEG, up to 10 MB"
          onChange={(e) => { const file = e.target.files?.[0]; if (file) upload.mutate(file); e.target.value = ""; }} />
      </div>
      {upload.isPending && <div className="inline-loading"><Spinner />Uploading…</div>}
      {error && <Notice>{getApiError(error)}</Notice>}
    </div>
  );
}

type VendorTab = "details" | "contacts" | "license" | "documents" | "bids";
type VendorBid = {
  invitation_id: string; package_id: string; package_name: string; project_id: string; project_name: string;
  status: BidPackage["status"]; deadline: string | null; sent_at: string | null; opened_at: string | null;
  submitted_at: string | null; won: boolean; award_amount: number | null;
};
const RATINGS = [["rating_performance", "Past performance"], ["rating_quality", "Quality"], ["rating_payment", "Payment terms"]] as const;

/** One vendor, with tabs. Editing opens the form beside it. */
function VendorPage({ vendor, canManage, organization, token, onBack, onEdit, onOpenPackage }: {
  vendor: VendorRow; canManage: boolean; organization: Organization; token: string;
  onBack: () => void; onEdit: () => void; onOpenPackage: (projectId: string, packageId: string) => void;
}) {
  const [tab, setTab] = useState<VendorTab>("details");
  const bids = useQuery({
    queryKey: ["vendor-bids", organization.id, vendor.id],
    queryFn: async () => (await api.get<VendorBid[]>(`/vendors/${vendor.id}/bids`, { headers: authHeaders(token) })).data,
  });
  const rating = average(vendor);
  const won = (bids.data ?? []).filter((b) => b.won).length;
  const tabs: { id: VendorTab; label: string }[] = [
    { id: "details", label: "Details" },
    { id: "contacts", label: `Contacts (${vendor.contacts.length})` },
    { id: "license", label: "License and insurance" },
    ...(canManage ? [{ id: "documents" as const, label: "Documents" }] : []),
    { id: "bids", label: `Bids${bids.data ? ` (${bids.data.length})` : ""}` },
  ];
  const address = [vendor.address, vendor.city, vendor.state, vendor.zip_code].filter(Boolean).join(", ");

  return (
    <div className="stack">
      <div className="page-back"><button type="button" className="link-btn" onClick={onBack}>← Vendors</button></div>
      <div className="package-head">
        <div>
          <h2 className="package-title">{vendor.company_name}{!vendor.is_active && <Badge>Off</Badge>}</h2>
          <p className="field-hint">{[vendor.trades.map((t) => t.name).join(", "), rating && `Rating ${rating} of 5`,
            bids.data && `${bids.data.length} invited, ${won} won`].filter(Boolean).join(" · ")}</p>
          <div className="vendor-marks">
            <ExpiryMark label="Insurance" date={vendor.insurance_expires_on} missing />
            <ExpiryMark label="License" date={vendor.license_expires_on} />
          </div>
        </div>
        {canManage && <button type="button" className="btn btn-secondary" onClick={onEdit}>Edit vendor</button>}
      </div>
      <div className="tabs" role="tablist" aria-label="Vendor">
        {tabs.map((t) => (
          <button key={t.id} type="button" role="tab" aria-selected={tab === t.id}
            className={`tab${tab === t.id ? " active" : ""}`} onClick={() => setTab(t.id)}>{t.label}</button>
        ))}
      </div>

      {tab === "details" && (
        <Card>
          <dl className="details">
            <Detail label="Status" value={vendor.is_active ? "Active: can be invited to bid" : "Off: can't be invited"} />
            <Detail label="Trades" value={vendor.trades.map((t) => t.name).join(", ") || "—"} />
            <Detail label="Address" value={address || "—"} />
            <Detail label="Phone" value={vendor.phone || "—"} />
            {RATINGS.map(([key, label]) => <Detail key={key} label={label} value={vendor[key] ? `${vendor[key]} of 5` : "Not rated"} />)}
            {vendor.rating_note && <Detail label="Rating note" value={<span className="pre-line">{vendor.rating_note}</span>} />}
          </dl>
        </Card>
      )}

      {tab === "contacts" && (
        <Card flush>
          {vendor.contacts.length === 0
            ? <EmptyState title="No contacts" description="Add a primary contact with an email so the vendor can be invited." />
            : (
              <ul className="team-list">
                {vendor.contacts.map((c) => (
                  <li key={c.id} className="team-row">
                    <div className="person-text">
                      <span className="cell-title">{c.full_name}{c.is_primary && <Badge tone="primary">Primary</Badge>}</span>
                      <span className="cell-sub">{[c.email, c.phone].filter(Boolean).join(" · ")}</span>
                    </div>
                  </li>
                ))}
              </ul>
            )}
        </Card>
      )}

      {tab === "license" && (
        <Card>
          <dl className="details">
            <Detail label="License number" value={vendor.license_number || "—"} />
            <Detail label="License expires" value={vendor.license_expires_on ? day(vendor.license_expires_on) : "—"} />
            <Detail label="Insurance expires" value={vendor.insurance_expires_on ? day(vendor.insurance_expires_on) : "Not given"} />
          </dl>
          {canManage && <p className="field-hint">Keep the certificates on the Documents tab.</p>}
        </Card>
      )}

      {tab === "documents" && canManage && <Card><VendorDocuments vendorId={vendor.id} token={token} /></Card>}

      {tab === "bids" && (
        <Card flush>
          {bids.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
          {bids.isError && <div className="padded"><Notice>{getApiError(bids.error)}</Notice></div>}
          {bids.isSuccess && bids.data.length === 0 && <EmptyState title="Not invited yet" description="Packages this vendor is invited to appear here." />}
          {bids.isSuccess && bids.data.length > 0 && (
            <div className="table-wrap">
              <table className="table">
                <thead><tr><th>Package</th><th>Invited</th><th>Their bid</th><th>Status</th></tr></thead>
                <tbody>
                  {bids.data.map((b) => (
                    <tr key={b.invitation_id}>
                      <td>
                        <button type="button" className="row-link" onClick={() => onOpenPackage(b.project_id, b.package_id)}>{b.package_name}</button>
                        <span className="cell-sub">{b.project_name}</span>
                      </td>
                      <td>{b.sent_at ? formatDateTime(b.sent_at) : "—"}</td>
                      <td>{b.submitted_at ? formatDateTime(b.submitted_at) : b.opened_at ? "Opened, no bid" : "No bid"}</td>
                      <td>
                        <StatusChip tone={BID_STATUS[b.status].tone}>{BID_STATUS[b.status].label}</StatusChip>
                        {b.status === "awarded" && <span className="cell-sub">{b.won ? `Won, ${formatMoney(b.award_amount ?? 0, organization.currency)}` : "Not selected"}</span>}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </Card>
      )}
    </div>
  );
}
