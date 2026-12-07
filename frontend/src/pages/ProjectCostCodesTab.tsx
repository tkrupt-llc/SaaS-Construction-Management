import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ProjectDetail, type WbsItemRow } from "../lib/api";
import { useProjectCostCodes, useProjectWbs } from "../lib/queries";
import { Badge, Card, EmptyState, Field, Icon, Notice, SelectField, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { CostCodeTree } from "./CostCodesPage";
import { showBranch } from "../lib/codeTree";

type Panel = { kind: "item"; id: string | null; parentId?: string | null } | { kind: "codes" } | null;

/** Task 7.2: the project's work breakdown (shown on the Phases tab) and the company
 *  cost codes it uses (shown in Settings). The team reads both; those who can edit
 *  the project change them. */
export function ProjectCostCodesTab({ part, project, organizationId, token, canManageCompanyCodes = false }: {
  part: "work" | "codes"; project: ProjectDetail; organizationId: string; token: string; canManageCompanyCodes?: boolean;
}) {
  const queryClient = useQueryClient();
  const wbs = useProjectWbs(token, organizationId, project.id);
  const codes = useProjectCostCodes(token, organizationId, project.id);
  const [panel, setPanel] = useState<Panel>(null);
  const reorder = useMutation({
    mutationFn: async (body: { parent_id: string | null; ids: string[] }) => {
      await api.put(`/projects/${project.id}/wbs/order`, body, { headers: authHeaders(token) });
    },
    onSettled: () => queryClient.invalidateQueries({ queryKey: ["project-wbs", organizationId, project.id] }),
  });
  const siblings = (item: WbsItemRow) => (wbs.data ?? []).filter((w) => w.parent_id === item.parent_id);
  const move = (item: WbsItemRow, by: number) => {
    const ids = siblings(item).map((w) => w.id);
    const index = ids.indexOf(item.id);
    [ids[index], ids[index + by]] = [ids[index + by], ids[index]];
    reorder.mutate({ parent_id: item.parent_id, ids });
  };
  const item = panel?.kind === "item" && panel.id ? wbs.data?.find((w) => w.id === panel.id) ?? null : null;
  const used = (codes.data ?? []).filter((c) => !c.hidden);
  const hiddenCount = (codes.data ?? []).length - used.length;

  return (
    <div className="stack-lg">
      {part === "work" && <Card title="Work breakdown" flush
        description="Which part of the project a cost belongs to, such as a building, a level or the site works."
        actions={project.can_edit && (
          <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "item", id: null, parentId: null })}>
            <Icon name="plus" size={16} />Add item
          </button>
        )}>
        {reorder.isError && <div className="padded"><Notice>{getApiError(reorder.error)}</Notice></div>}
        {wbs.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
        {wbs.isError && <div className="padded"><Notice>{getApiError(wbs.error)}</Notice></div>}
        {wbs.data?.length === 0 && (
          <EmptyState title="No work breakdown yet"
            description="Add areas such as buildings or zones to track costs by part of the project." />
        )}
        {wbs.data && wbs.data.length > 0 && (
          <CostCodeTree rows={wbs.data}
            renderTitle={(w) => (
              <span className="cell-title">
                {w.code && <span className="code-num">{w.code}</span>}
                {project.can_edit
                  ? <button type="button" className="row-link" onClick={() => setPanel({ kind: "item", id: w.id })}>{w.name}</button>
                  : <span>{w.name}</span>}
                {!w.is_active && <Badge>Off</Badge>}
              </span>
            )}
            renderActions={project.can_edit ? (w) => {
              const list = siblings(w);
              const index = list.findIndex((x) => x.id === w.id);
              return (
                <span className="team-roles">
                  <button type="button" className="icon-btn" aria-label="Move up" title="Move up"
                    disabled={reorder.isPending || index === 0} onClick={() => move(w, -1)}><span aria-hidden="true">↑</span></button>
                  <button type="button" className="icon-btn" aria-label="Move down" title="Move down"
                    disabled={reorder.isPending || index === list.length - 1} onClick={() => move(w, 1)}><span aria-hidden="true">↓</span></button>
                </span>
              );
            } : undefined} />
        )}
      </Card>}

      {part === "codes" && <Card title="Cost codes" flush
        description={`The company's cost codes this project uses${hiddenCount ? ` (${hiddenCount} hidden)` : ""}.${canManageCompanyCodes ? " The company list is edited under Settings, Cost codes." : ""}`}
        actions={project.can_edit && (
          <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "codes" })}>Choose codes</button>
        )}>
        {codes.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
        {codes.isError && <div className="padded"><Notice>{getApiError(codes.error)}</Notice></div>}
        {codes.data && used.length === 0 && <EmptyState title="No cost codes in use" />}
        {used.length > 0 && (
          <CostCodeTree rows={used} renderTitle={(c) => (
            <span className="cell-title">
              <span className="code-num">{c.code}</span>
              <span>{c.name}</span>
              {!c.is_active && <Badge>Off</Badge>}
            </span>
          )} />
        )}
      </Card>}

      <ItemPanel key={panel?.kind === "item" ? `${panel.id ?? "new"}-${panel.parentId ?? ""}` : "closed"} open={panel?.kind === "item"}
        item={item} parentId={panel?.kind === "item" ? panel.parentId ?? null : null} items={wbs.data ?? []}
        project={project} organizationId={organizationId} token={token} onClose={() => setPanel(null)}
        onAddChild={(parentId) => setPanel({ kind: "item", id: null, parentId })} />
      {codes.data && (
        <ChooseCodesPanel key={panel?.kind === "codes" ? "codes" : "closed-codes"} open={panel?.kind === "codes"}
          codes={codes.data} project={project} organizationId={organizationId} token={token} onClose={() => setPanel(null)} />
      )}
    </div>
  );
}

function ItemPanel({ open, item, parentId, items, project, organizationId, token, onClose, onAddChild }: {
  open: boolean; item: WbsItemRow | null; parentId: string | null; items: WbsItemRow[]; project: ProjectDetail;
  organizationId: string; token: string; onClose: () => void; onAddChild: (parentId: string) => void;
}) {
  const queryClient = useQueryClient();
  const [code, setCode] = useState(item?.code ?? "");
  const [name, setName] = useState(item?.name ?? "");
  const [parent, setParent] = useState(item ? item.parent_id ?? "" : parentId ?? "");
  const [active, setActive] = useState(item?.is_active ?? true);
  const below = new Set(item ? [item.id] : []);
  for (const w of items) if (w.parent_id && below.has(w.parent_id)) below.add(w.id);   // tree order: parents first
  const hasChildren = !!item && items.some((w) => w.parent_id === item.id);
  const done = () => { queryClient.invalidateQueries({ queryKey: ["project-wbs", organizationId, project.id] }); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { code: code.trim() || null, name: name.trim(), parent_id: parent || null, is_active: active };
      if (item) await api.patch(`/projects/${project.id}/wbs/${item.id}`, body, { headers: authHeaders(token) });
      else await api.post(`/projects/${project.id}/wbs`, body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/projects/${project.id}/wbs/${item!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;
  const deleteBlocked = item?.in_use ? "In use: turn it off instead" : hasChildren ? "Delete its sub-items first" : undefined;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={item ? item.name : "New work breakdown item"}
      footer={(
        <>
          {item && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || !!deleteBlocked} title={deleteBlocked}
              onClick={() => remove.mutate()}>{remove.isPending ? "Deleting…" : "Delete item"}</button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="wbs-item-form" className="btn btn-primary" disabled={busy || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : item ? "Save item" : "Add item"}
          </button>
        </>
      )}>
      <form id="wbs-item-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <div className="form-grid">
            <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={200} required autoFocus={!item}
              placeholder="Tower A" />
            <Field label="Code (optional)" value={code} onChange={(e) => setCode(e.target.value)} maxLength={30} placeholder="A" />
          </div>
          <SelectField label="Part of" value={parent} onChange={(e) => setParent(e.target.value)} disabled={hasChildren}
            hint={hasChildren ? "Move or delete its sub-items before moving this item." : undefined}>
            <option value="">Nothing (top level)</option>
            {items.filter((w) => !below.has(w.id) && w.level < 4).map((w) => (
              <option key={w.id} value={w.id}>{"  ".repeat(w.level - 1)}{w.code ? `${w.code} ` : ""}{w.name}</option>
            ))}
          </SelectField>
          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Active (can be chosen on new budget lines and costs)
          </label>
          {item && (
            <button type="button" className="btn btn-ghost chain-add" disabled={item.level >= 4}
              onClick={() => onAddChild(item.id)}><Icon name="plus" size={16} />Add sub-item</button>
          )}
          {item && deleteBlocked && <p className="field-hint">Can't delete: {deleteBlocked.toLowerCase()}.</p>}
          {item && item.level >= 4 && <p className="field-hint">Items go four levels deep, so this one can't have sub-items.</p>}
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

function ChooseCodesPanel({ open, codes, project, organizationId, token, onClose }: {
  open: boolean; codes: { id: string; code: string; name: string; parent_id: string | null; level: number; hidden_directly: boolean }[];
  project: ProjectDetail; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [hidden, setHidden] = useState<Set<string>>(() => new Set(codes.filter((c) => c.hidden_directly).map((c) => c.id)));
  const parentOf = new Map(codes.map((c) => [c.id, c.parent_id]));
  const hiddenAbove = (id: string) => {
    for (let at = parentOf.get(id); at; at = parentOf.get(at)) if (hidden.has(at)) return true;
    return false;
  };
  const toggle = (id: string, used: boolean) => setHidden((prev) => {
    if (used) return showBranch(codes, prev, id);
    const next = new Set(prev);
    next.add(id);
    return next;
  });
  const save = useMutation({
    mutationFn: async () => {
      // Store only the top-most hidden codes: hiding a code hides everything under it.
      const ids = [...hidden].filter((id) => !hiddenAbove(id));
      const rows = (await api.put(`/projects/${project.id}/cost-codes/hidden`, { cost_code_ids: ids },
        { headers: authHeaders(token) })).data;
      return rows;
    },
    onSuccess: (rows) => {
      queryClient.setQueryData(["project-cost-codes", organizationId, project.id], rows);
      onClose();
    },
  });

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title="Choose cost codes"
      description="Untick the codes this project doesn't use. Unticking a code also hides the codes under it."
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={save.isPending}>Cancel</button>
          <button type="button" className="btn btn-primary" disabled={save.isPending} onClick={() => save.mutate()}>
            {save.isPending ? <><Spinner />Saving…</> : "Save codes"}
          </button>
        </>
      )}>
      <div className="stack">
        <ul className="team-list code-tree">
          {codes.map((c) => {
            const used = !hidden.has(c.id) && !hiddenAbove(c.id);
            return (
              <li key={c.id} className="team-row" style={{ paddingLeft: 8 + (c.level - 1) * 24 }}>
                <label className="check-inline">
                  <input type="checkbox" checked={used} onChange={(e) => toggle(c.id, e.target.checked)} />
                  <span className="code-num">{c.code}</span>{c.name}
                </label>
              </li>
            );
          })}
        </ul>
        {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      </div>
    </SidePanel>
  );
}
