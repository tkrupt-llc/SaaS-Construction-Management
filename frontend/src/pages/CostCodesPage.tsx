import { useMemo, useState, type ChangeEvent, type FormEvent, type ReactNode } from "react";
import axios from "axios";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type CostCodeRow, type CostTypeRow, type ImportResult, type Organization,
} from "../lib/api";
import { useCostCodes, useCostTypes } from "../lib/queries";
import { Badge, Card, EmptyState, Field, Icon, Notice, PageHeader, SelectField, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

type TreeRow = { id: string; code: string | null; name: string; parent_id: string | null; level: number };

/** A flat list in tree order (parent, then its children) shown as an indented,
 *  collapsible tree. With a search, matching rows and their ancestors show. */
export function CostCodeTree<T extends TreeRow>({ rows, search = "", renderTitle, renderActions }: {
  rows: T[]; search?: string; renderTitle: (row: T) => ReactNode; renderActions?: (row: T) => ReactNode;
}) {
  const [collapsed, setCollapsed] = useState<Set<string>>(new Set());
  const hasChildren = useMemo(() => new Set(rows.map((r) => r.parent_id).filter(Boolean) as string[]), [rows]);
  const shown = useMemo(() => {
    const term = search.trim().toLowerCase();
    if (term) {
      const byId = new Map(rows.map((r) => [r.id, r]));
      const keep = new Set<string>();
      for (const r of rows) {
        if (`${r.code ?? ""} ${r.name}`.toLowerCase().includes(term)) {
          for (let at: T | undefined = r; at && !keep.has(at.id); at = at.parent_id ? byId.get(at.parent_id) : undefined) keep.add(at.id);
        }
      }
      return rows.filter((r) => keep.has(r.id));
    }
    const out: T[] = [];
    let hideBelow: number | null = null;
    for (const r of rows) {
      if (hideBelow !== null && r.level > hideBelow) continue;
      hideBelow = collapsed.has(r.id) ? r.level : null;
      out.push(r);
    }
    return out;
  }, [rows, search, collapsed]);
  const toggle = (id: string) => setCollapsed((prev) => {
    const next = new Set(prev);
    if (next.has(id)) next.delete(id); else next.add(id);
    return next;
  });

  return (
    <ul className="team-list code-tree">
      {shown.map((r) => (
        <li key={r.id} className="team-row" style={{ paddingLeft: 20 + (r.level - 1) * 24 }}>
          <span className="tree-toggle">
            {hasChildren.has(r.id) && !search.trim() && (
              <button type="button" className="icon-btn" aria-expanded={!collapsed.has(r.id)}
                aria-label={collapsed.has(r.id) ? `Expand ${r.name}` : `Collapse ${r.name}`}
                onClick={() => toggle(r.id)}><span aria-hidden="true">{collapsed.has(r.id) ? "▸" : "▾"}</span></button>
            )}
          </span>
          <div className="person-text">{renderTitle(r)}</div>
          {renderActions?.(r)}
        </li>
      ))}
    </ul>
  );
}

/** Downloads a file from the API with the signed-in user's token. */
export async function downloadFile(path: string, token: string, filename: string) {
  const response = await api.get<Blob>(path, { headers: authHeaders(token), responseType: "blob" });
  const url = URL.createObjectURL(response.data);
  const link = document.createElement("a");
  link.href = url;
  link.download = filename;
  link.click();
  URL.revokeObjectURL(url);
}

type Panel = { kind: "code"; id: string | null; parentId?: string | null } | { kind: "type"; id: string | null } | { kind: "import" } | null;

/** Task 7.2: the company's cost codes (one tree used by every project) and cost types. */
export function CostCodesPage({ organization, token }: { organization: Organization; token: string }) {
  const queryClient = useQueryClient();
  const codes = useCostCodes(token, organization.id);
  const types = useCostTypes(token, organization.id);
  const [panel, setPanel] = useState<Panel>(null);
  const [search, setSearch] = useState("");
  const [downloadError, setDownloadError] = useState<string | null>(null);
  const reorder = useMutation({
    mutationFn: async (ids: string[]) => { await api.put("/cost-types/order", { ids }, { headers: authHeaders(token) }); },
    onSettled: () => queryClient.invalidateQueries({ queryKey: ["cost-types", organization.id] }),
  });
  const download = (path: string, filename: string) => {
    setDownloadError(null);
    downloadFile(path, token, filename).catch((error) => setDownloadError(getApiError(error)));
  };
  const code = panel?.kind === "code" && panel.id ? codes.data?.find((c) => c.id === panel.id) ?? null : null;
  const type = panel?.kind === "type" && panel.id ? types.data?.find((t) => t.id === panel.id) ?? null : null;

  return (
    <>
      <PageHeader title="Cost codes"
        description="One list of cost codes for every project, and the cost types costs can carry. Projects add their own work breakdown and hide the codes they don't use." />
      <div className="stack-lg">
        {downloadError && <Notice>{downloadError}</Notice>}
        <Card title="Cost codes" flush description="What kind of cost: land, design, concrete, and so on. A code in use keeps its number; turn it off instead of deleting it."
          actions={(
            <>
              <button type="button" className="btn btn-ghost" onClick={() => download("/cost-codes/import/template", "cost-codes-template.xlsx")}>
                Download template
              </button>
              <button type="button" className="btn btn-ghost" onClick={() => download("/cost-codes/export", "cost-codes.xlsx")}>
                <Icon name="download" size={16} />Export
              </button>
              <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "import" })}>Import</button>
              <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "code", id: null, parentId: null })}>
                <Icon name="plus" size={16} />Add code
              </button>
            </>
          )}>
          <div className="padded">
            <Field label="Search" type="search" value={search} onChange={(e) => setSearch(e.target.value)} placeholder="Code or name" />
          </div>
          {codes.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
          {codes.isError && <div className="padded"><Notice>{getApiError(codes.error)}</Notice></div>}
          {codes.data?.length === 0 && <EmptyState title="No cost codes yet" description="Add codes one by one, or import a spreadsheet." />}
          {codes.data && (
            <CostCodeTree rows={codes.data} search={search} renderTitle={(c) => (
              <span className="cell-title">
                <span className="code-num">{c.code}</span>
                <button type="button" className="row-link" onClick={() => setPanel({ kind: "code", id: c.id })}>{c.name}</button>
                {!c.is_active && <Badge>Off</Badge>}
                {c.in_use && <Badge tone="primary">In use</Badge>}
              </span>
            )} />
          )}
        </Card>

        <Card title="Cost types" flush description="How money is spent. Optional on each budget line and cost, for reports such as overrun by labor or materials."
          actions={(
            <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "type", id: null })}>
              <Icon name="plus" size={16} />Add type
            </button>
          )}>
          {reorder.isError && <div className="padded"><Notice>{getApiError(reorder.error)}</Notice></div>}
          {types.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
          {types.isError && <div className="padded"><Notice>{getApiError(types.error)}</Notice></div>}
          <ul className="team-list">
            {types.data?.map((t, index) => (
              <li key={t.id} className="team-row">
                <div className="person-text">
                  <span className="cell-title">
                    <span className="code-num">{t.code}</span>
                    <button type="button" className="row-link" onClick={() => setPanel({ kind: "type", id: t.id })}>{t.name}</button>
                    {!t.is_active && <Badge>Off</Badge>}
                    {t.in_use && <Badge tone="primary">In use</Badge>}
                  </span>
                </div>
                <span className="team-roles">
                  {[-1, 1].map((by) => (
                    <button key={by} type="button" className="icon-btn" aria-label={by < 0 ? "Move up" : "Move down"}
                      title={by < 0 ? "Move up" : "Move down"}
                      disabled={reorder.isPending || (by < 0 ? index === 0 : index === types.data.length - 1)}
                      onClick={() => {
                        const ids = types.data.map((x) => x.id);
                        [ids[index], ids[index + by]] = [ids[index + by], ids[index]];
                        reorder.mutate(ids);
                      }}><span aria-hidden="true">{by < 0 ? "↑" : "↓"}</span></button>
                  ))}
                </span>
              </li>
            ))}
          </ul>
        </Card>
      </div>

      <CodePanel key={panel?.kind === "code" ? `${panel.id ?? "new"}-${panel.parentId ?? ""}` : "closed"} open={panel?.kind === "code"}
        code={code} parentId={panel?.kind === "code" ? panel.parentId ?? null : null} codes={codes.data ?? []}
        organizationId={organization.id} token={token} onClose={() => setPanel(null)}
        onAddChild={(parentId) => setPanel({ kind: "code", id: null, parentId })} />
      <TypePanel key={panel?.kind === "type" ? panel.id ?? "new" : "closed-type"} open={panel?.kind === "type"} type={type}
        organizationId={organization.id} token={token} onClose={() => setPanel(null)} />
      <ImportPanel key={panel?.kind === "import" ? "import" : "closed-import"} open={panel?.kind === "import"}
        organizationId={organization.id} token={token} onClose={() => setPanel(null)} />
    </>
  );
}

/** The ids of a code and everything under it (it cannot move under any of them). */
function selfAndBelow(codes: CostCodeRow[], id: string): Set<string> {
  const out = new Set([id]);
  for (const c of codes) if (c.parent_id && out.has(c.parent_id)) out.add(c.id);   // tree order: parents come first
  return out;
}

function CodePanel({ open, code, parentId, codes, organizationId, token, onClose, onAddChild }: {
  open: boolean; code: CostCodeRow | null; parentId: string | null; codes: CostCodeRow[]; organizationId: string;
  token: string; onClose: () => void; onAddChild: (parentId: string) => void;
}) {
  const queryClient = useQueryClient();
  const [number, setNumber] = useState(code?.code ?? "");
  const [name, setName] = useState(code?.name ?? "");
  const [parent, setParent] = useState(code ? code.parent_id ?? "" : parentId ?? "");
  const [active, setActive] = useState(code?.is_active ?? true);
  const blocked = code ? selfAndBelow(codes, code.id) : new Set<string>();
  const hasChildren = !!code && codes.some((c) => c.parent_id === code.id);
  const done = () => { queryClient.invalidateQueries({ queryKey: ["cost-codes", organizationId] }); queryClient.invalidateQueries({ queryKey: ["project-cost-codes", organizationId] }); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { code: number.trim(), name: name.trim(), parent_id: parent || null, is_active: active };
      if (code) await api.patch(`/cost-codes/${code.id}`, body, { headers: authHeaders(token) });
      else await api.post("/cost-codes", body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/cost-codes/${code!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;
  const deleteBlocked = code?.in_use ? "In use: turn it off instead" : hasChildren ? "Delete its sub-codes first" : undefined;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={code ? `${code.code} ${code.name}` : "New cost code"}
      footer={(
        <>
          {code && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || !!deleteBlocked} title={deleteBlocked}
              onClick={() => remove.mutate()}>{remove.isPending ? "Deleting…" : "Delete code"}</button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="cost-code-form" className="btn btn-primary" disabled={busy || !number.trim() || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : code ? "Save code" : "Add code"}
          </button>
        </>
      )}>
      <form id="cost-code-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <div className="form-grid">
            <Field label="Code" value={number} onChange={(e) => setNumber(e.target.value)} maxLength={30} required autoFocus={!code}
              disabled={code?.in_use} hint={code?.in_use ? "In use: the number can't change." : "For example 05 or 05.10."} />
            <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={200} required />
          </div>
          <SelectField label="Parent" value={parent} onChange={(e) => setParent(e.target.value)} disabled={hasChildren}
            hint={hasChildren ? "Move or delete its sub-codes before moving this code." : undefined}>
            <option value="">None (top level)</option>
            {codes.filter((c) => !blocked.has(c.id) && c.level < 6).map((c) => (
              <option key={c.id} value={c.id}>{"  ".repeat(c.level - 1)}{c.code} {c.name}</option>
            ))}
          </SelectField>
          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Active (can be chosen on new budget lines and costs)
          </label>
          {code && (
            <button type="button" className="btn btn-ghost chain-add" disabled={code.level >= 6}
              onClick={() => onAddChild(code.id)}><Icon name="plus" size={16} />Add sub-code</button>
          )}
          {code && deleteBlocked && <p className="field-hint">Can't delete: {deleteBlocked.toLowerCase()}.</p>}
          {code && code.level >= 6 && <p className="field-hint">Codes go six levels deep, so this one can't have sub-codes.</p>}
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

function TypePanel({ open, type, organizationId, token, onClose }: {
  open: boolean; type: CostTypeRow | null; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [code, setCode] = useState(type?.code ?? "");
  const [name, setName] = useState(type?.name ?? "");
  const [active, setActive] = useState(type?.is_active ?? true);
  const done = () => { queryClient.invalidateQueries({ queryKey: ["cost-types", organizationId] }); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { code: code.trim(), name: name.trim(), is_active: active };
      if (type) await api.patch(`/cost-types/${type.id}`, body, { headers: authHeaders(token) });
      else await api.post("/cost-types", body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/cost-types/${type!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={type ? type.name : "New cost type"}
      footer={(
        <>
          {type && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || type.in_use}
              title={type.in_use ? "In use: turn it off instead" : undefined} onClick={() => remove.mutate()}>
              {remove.isPending ? "Deleting…" : "Delete type"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="cost-type-form" className="btn btn-primary" disabled={busy || !code.trim() || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : type ? "Save type" : "Add type"}
          </button>
        </>
      )}>
      <form id="cost-type-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <div className="form-grid">
            <Field label="Short code" value={code} onChange={(e) => setCode(e.target.value)} maxLength={10} required autoFocus={!type}
              placeholder="R" />
            <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={100} required placeholder="Rental" />
          </div>
          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Active (can be chosen on new records)
          </label>
          {type?.in_use && <p className="field-hint">Can't delete: in use. Turn it off instead.</p>}
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

const ACTION_LABEL = { add: "Add", update: "Update", error: "Error" } as const;

function ImportPanel({ open, organizationId, token, onClose }: {
  open: boolean; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [file, setFile] = useState<File | null>(null);
  const [preview, setPreview] = useState<ImportResult | null>(null);
  const send = async (path: string, chosen: File) => {
    const form = new FormData();
    form.append("file", chosen);
    return (await api.post<ImportResult>(path, form, {
      headers: { ...authHeaders(token), "Content-Type": "multipart/form-data" },
    })).data;
  };
  const check = useMutation({
    mutationFn: (chosen: File) => send("/cost-codes/import/preview", chosen),
    onSuccess: setPreview,
  });
  const apply = useMutation({
    mutationFn: () => send("/cost-codes/import", file!),
    onSuccess: () => { queryClient.invalidateQueries({ queryKey: ["cost-codes", organizationId] }); queryClient.invalidateQueries({ queryKey: ["project-cost-codes", organizationId] }); onClose(); },
    onError: (error) => {   // rows changed since the preview: show the new results
      if (axios.isAxiosError(error) && error.response?.status === 422 && typeof error.response.data?.detail === "object") {
        setPreview(error.response.data.detail as ImportResult);
      }
    },
  });
  const choose = (event: ChangeEvent<HTMLInputElement>) => {
    const chosen = event.target.files?.[0] ?? null;
    setFile(chosen);
    setPreview(null);
    if (chosen) check.mutate(chosen);
  };
  const changes = preview ? preview.added + preview.updated : 0;

  return (
    <SidePanel wide open={open} onOpenChange={(next) => { if (!next) onClose(); }} title="Import cost codes"
      description="Columns: Code, Name, Parent code (blank for a top-level code) and Active (yes or no). Codes are matched by code: a match is updated, a new code is added. Nothing is deleted."
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={apply.isPending}>Cancel</button>
          <button type="button" className="btn btn-primary" disabled={!preview || preview.errors > 0 || changes === 0 || apply.isPending}
            onClick={() => apply.mutate()}>
            {apply.isPending ? <><Spinner />Importing…</> : `Import ${changes} code${changes === 1 ? "" : "s"}`}
          </button>
        </>
      )}>
      <div className="stack">
        <label className="field">
          <span className="field-label">Spreadsheet (.xlsx or .csv, up to 2,000 rows)</span>
          <input type="file" accept=".xlsx,.csv" onChange={choose} />
        </label>
        {check.isPending && <div className="inline-loading"><Spinner />Checking the file…</div>}
        {check.isError && <Notice>{getApiError(check.error)}</Notice>}
        {apply.isError && !(axios.isAxiosError(apply.error) && typeof apply.error.response?.data?.detail === "object")
          && <Notice>{getApiError(apply.error)}</Notice>}
        {preview && (
          <>
            <Notice tone={preview.errors ? "error" : "info"}>
              {preview.errors
                ? `${preview.errors} row${preview.errors === 1 ? " has an error" : "s have errors"}. Fix the file and choose it again: nothing is imported while any row has an error.`
                : `${preview.added} to add, ${preview.updated} to update.`}
            </Notice>
            <div className="table-wrap">
              <table className="table">
                <thead><tr><th>Row</th><th>Code</th><th>Name</th><th>Action</th></tr></thead>
                <tbody>
                  {preview.rows.map((r) => (
                    <tr key={r.row_number}>
                      <td>{r.row_number}</td>
                      <td className="code-num">{r.code}</td>
                      <td>{r.name}</td>
                      <td>{r.action === "error" ? <span className="text-danger">{r.error}</span> : ACTION_LABEL[r.action]}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
      </div>
    </SidePanel>
  );
}
