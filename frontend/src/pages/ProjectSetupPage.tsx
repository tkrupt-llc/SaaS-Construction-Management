import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type ProjectRole, type ProjectType } from "../lib/api";
import { useProjectRoles, useProjectTypes } from "../lib/queries";
import { Badge, Card, EmptyState, Field, Icon, Notice, PageHeader, Spinner } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

type Panel = { kind: "type"; id: string | null } | { kind: "role"; id: string | null } | null;

/** Task 7.1: the company's project types (with the phases a new project starts
 *  with) and project roles. */
export function ProjectSetupPage({ organization, token }: { organization: Organization; token: string }) {
  const queryClient = useQueryClient();
  const types = useProjectTypes(token, organization.id);
  const roles = useProjectRoles(token, organization.id);
  const [panel, setPanel] = useState<Panel>(null);
  const reorder = useMutation({
    mutationFn: async (body: { types?: string[]; roles?: string[] }) => {
      await api.put("/projects/setup/order", body, { headers: authHeaders(token) });
    },
    onSettled: () => {
      queryClient.invalidateQueries({ queryKey: ["project-types", organization.id] });
      queryClient.invalidateQueries({ queryKey: ["project-roles", organization.id] });
    },
  });
  const moved = <T extends { id: string }>(rows: T[], index: number, by: number) => {
    const ids = rows.map((r) => r.id);
    [ids[index], ids[index + by]] = [ids[index + by], ids[index]];
    return ids;
  };
  const type = panel?.kind === "type" && panel.id ? types.data?.find((t) => t.id === panel.id) ?? null : null;
  const role = panel?.kind === "role" && panel.id ? roles.data?.find((r) => r.id === panel.id) ?? null : null;

  return (
    <>
      <PageHeader title="Project setup" description="The project types and project roles your company uses." />
      <div className="stack-lg">
        {reorder.isError && <Notice>{getApiError(reorder.error)}</Notice>}
        <Card title="Project types" flush
          description="A new project copies its type's phases; changing them here affects new projects only."
          actions={(
            <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "type", id: null })}>
              <Icon name="plus" size={16} />Add type
            </button>
          )}>
          {types.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
          {types.isError && <div className="padded"><Notice>{getApiError(types.error)}</Notice></div>}
          {types.data?.length === 0 && <EmptyState title="No project types yet" />}
          <ul className="team-list">
            {types.data?.map((t, index) => (
              <li key={t.id} className="team-row">
                <div className="person-text">
                  <span className="cell-title">
                    <button type="button" className="row-link" onClick={() => setPanel({ kind: "type", id: t.id })}>{t.name}</button>
                    {!t.is_active && <Badge>Off</Badge>}
                  </span>
                  <span className="chip-list">{t.phases.map((p) => <Badge key={p.id}>{p.name}</Badge>)}</span>
                </div>
                <OrderButtons index={index} count={types.data.length} disabled={reorder.isPending}
                  onMove={(by) => reorder.mutate({ types: moved(types.data, index, by) })} />
              </li>
            ))}
          </ul>
        </Card>

        <Card title="Project roles" flush
          description="Who does what on a project. Roles grant no permissions: they place people on the team and receive approval steps. A role that manages the project lets its holders edit the project and its team."
          actions={(
            <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "role", id: null })}>
              <Icon name="plus" size={16} />Add role
            </button>
          )}>
          {roles.isLoading && <div className="inline-loading padded"><Spinner />Loading…</div>}
          {roles.isError && <div className="padded"><Notice>{getApiError(roles.error)}</Notice></div>}
          <ul className="team-list">
            {roles.data?.map((r, index) => (
              <li key={r.id} className="team-row">
                <div className="person-text">
                  <span className="cell-title">
                    <button type="button" className="row-link" onClick={() => setPanel({ kind: "role", id: r.id })}>{r.name}</button>
                    {r.manages_project && <Badge tone="primary">Manages the project</Badge>}
                    {!r.is_active && <Badge>Off</Badge>}
                  </span>
                </div>
                <OrderButtons index={index} count={roles.data.length} disabled={reorder.isPending}
                  onMove={(by) => reorder.mutate({ roles: moved(roles.data, index, by) })} />
              </li>
            ))}
          </ul>
        </Card>
      </div>

      <TypePanel key={panel?.kind === "type" ? panel.id ?? "new" : "closed"} open={panel?.kind === "type"} type={type}
        organizationId={organization.id} token={token} onClose={() => setPanel(null)} />
      <RolePanel key={panel?.kind === "role" ? panel.id ?? "new" : "closed-role"} open={panel?.kind === "role"} role={role}
        otherManagingRoles={(roles.data ?? []).filter((r) => r.id !== role?.id && r.manages_project && r.is_active).length}
        organizationId={organization.id} token={token} onClose={() => setPanel(null)} />
    </>
  );
}

function OrderButtons({ index, count, disabled, onMove }: { index: number; count: number; disabled: boolean; onMove: (by: number) => void }) {
  return (
    <span className="team-roles">
      <button type="button" className="icon-btn" aria-label="Move up" title="Move up" disabled={disabled || index === 0}
        onClick={() => onMove(-1)}><span aria-hidden="true">↑</span></button>
      <button type="button" className="icon-btn" aria-label="Move down" title="Move down" disabled={disabled || index === count - 1}
        onClick={() => onMove(1)}><span aria-hidden="true">↓</span></button>
    </span>
  );
}

let nextKey = 1;

function TypePanel({ open, type, organizationId, token, onClose }: {
  open: boolean; type: ProjectType | null; organizationId: string; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [name, setName] = useState(type?.name ?? "");
  const [active, setActive] = useState(type?.is_active ?? true);
  const [phases, setPhases] = useState(() => (type?.phases.length ? type.phases.map((p) => p.name) : [""])
    .map((phaseName) => ({ key: nextKey++, name: phaseName })));
  const done = () => { queryClient.invalidateQueries({ queryKey: ["project-types", organizationId] }); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = { name: name.trim(), is_active: active, phases: phases.map((p) => p.name.trim()) };
      if (type) await api.put(`/projects/setup/types/${type.id}`, body, { headers: authHeaders(token) });
      else await api.post("/projects/setup/types", body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/projects/setup/types/${type!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const move = (index: number, by: number) => {
    const next = [...phases];
    [next[index], next[index + by]] = [next[index + by], next[index]];
    setPhases(next);
  };
  const busy = save.isPending || remove.isPending;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={type ? type.name : "New project type"}
      description="New projects of this type start with these phases."
      footer={(
        <>
          {type && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || type.in_use} onClick={() => remove.mutate()}
              title={type.in_use ? "Projects use this type: turn it off instead" : undefined}>
              {remove.isPending ? "Deleting…" : "Delete type"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="type-form" className="btn btn-primary"
            disabled={busy || !name.trim() || phases.some((p) => !p.name.trim())}>
            {save.isPending ? <><Spinner />Saving…</> : type ? "Save type" : "Add type"}
          </button>
        </>
      )}>
      <form id="type-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={100} required autoFocus={!type}
            placeholder="Solar farm" />
          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Offered for new projects
          </label>
          <div className="perm-group">
            <span className="perm-group-title">Starter phases</span>
            <ol className="rule-steps">
              {phases.map((phase, index) => (
                <li key={phase.key} className="chain-step-head">
                  <span className="rule-step-number">{index + 1}</span>
                  <input className="input" aria-label={`Phase ${index + 1} name`} value={phase.name} maxLength={100} required
                    onChange={(e) => setPhases(phases.map((p) => (p.key === phase.key ? { ...p, name: e.target.value } : p)))} />
                  <button type="button" className="icon-btn" aria-label="Move up" disabled={index === 0}
                    onClick={() => move(index, -1)}><span aria-hidden="true">↑</span></button>
                  <button type="button" className="icon-btn" aria-label="Move down" disabled={index === phases.length - 1}
                    onClick={() => move(index, 1)}><span aria-hidden="true">↓</span></button>
                  <button type="button" className="icon-btn" aria-label="Remove phase" disabled={phases.length === 1}
                    onClick={() => setPhases(phases.filter((p) => p.key !== phase.key))}><Icon name="x" size={14} /></button>
                </li>
              ))}
            </ol>
            {phases.length < 30 && (
              <button type="button" className="btn btn-ghost chain-add"
                onClick={() => setPhases([...phases, { key: nextKey++, name: "" }])}><Icon name="plus" size={16} />Add phase</button>
            )}
          </div>
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

function RolePanel({ open, role, otherManagingRoles, organizationId, token, onClose }: {
  open: boolean; role: ProjectRole | null; otherManagingRoles: number; organizationId: string; token: string;
  onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [name, setName] = useState(role?.name ?? "");
  const [manages, setManages] = useState(role?.manages_project ?? false);
  const [active, setActive] = useState(role?.is_active ?? true);
  const done = () => {
    queryClient.invalidateQueries({ queryKey: ["project-roles", organizationId] });
    queryClient.invalidateQueries({ queryKey: ["project", organizationId] });   // who may edit can change
    onClose();
  };
  const save = useMutation({
    mutationFn: async () => {
      const body = { name: name.trim(), manages_project: manages, is_active: active };
      if (role) await api.put(`/projects/setup/roles/${role.id}`, body, { headers: authHeaders(token) });
      else await api.post("/projects/setup/roles", body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/projects/setup/roles/${role!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;
  // Turning off the last role that manages projects leaves only Manage all projects able to edit them.
  const losesLastManager = !!role?.manages_project && role.is_active && !(manages && active) && otherManagingRoles === 0;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={role ? role.name : "New project role"}
      footer={(
        <>
          {role && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy || role.in_use} onClick={() => remove.mutate()}
              title={role.in_use ? "Team members hold this role: turn it off instead" : undefined}>
              {remove.isPending ? "Deleting…" : "Delete role"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="project-role-form" className="btn btn-primary" disabled={busy || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : role ? "Save role" : "Add role"}
          </button>
        </>
      )}>
      <form id="project-role-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={100} required autoFocus={!role}
            placeholder="Quantity surveyor" />
          <label className="perm-item">
            <input type="checkbox" checked={manages} onChange={(e) => setManages(e.target.checked)} />
            <span className="perm-text">
              <span className="perm-label">Manages the project</span>
              <span className="perm-description">Holders can edit the project, its phases and its team.</span>
            </span>
          </label>
          <label className="check-inline">
            <input type="checkbox" checked={active} onChange={(e) => setActive(e.target.checked)} />
            Can be given to team members
          </label>
          {losesLastManager && (
            <Notice tone="info">
              No other role manages projects. After this change, only people with Manage all projects can edit
              projects, their phases and their teams.
            </Notice>
          )}
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}
