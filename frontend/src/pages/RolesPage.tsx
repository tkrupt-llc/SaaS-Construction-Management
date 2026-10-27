import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type Permission, type Role } from "../lib/api";
import { usePermissionCatalog, useRoles } from "../lib/queries";
import { Badge, Card, EmptyState, Field, Icon, Notice, PageHeader, Spinner } from "../components/ui";
import { DataGrid, type GridColumn } from "../components/DataGrid";
import { SidePanel } from "../components/SidePanel";
import type { Intent } from "./Workspace";

type Panel = { kind: "new" } | { kind: "role"; id: string } | null;

export function RolesPage({ organization, token, canManage, intent, onIntentHandled }: {
  organization: Organization; token: string; canManage: boolean; intent: Intent | null; onIntentHandled: () => void;
}) {
  const rolesQuery = useRoles(token, organization.id);
  const catalogQuery = usePermissionCatalog(token);
  const [panel, setPanel] = useState<Panel>(null);
  const roles = rolesQuery.data ?? [];
  const catalog = catalogQuery.data ?? [];

  // Opened from the command bar.
  useEffect(() => {
    if (!intent) return;
    if (intent.kind === "role") setPanel({ kind: "role", id: intent.id });
    onIntentHandled();
  }, [intent, onIntentHandled]);

  const role = panel?.kind === "role" ? roles.find((r) => r.id === panel.id) ?? null : null;

  const columns = useMemo<GridColumn<Role>[]>(() => [
    {
      id: "name", header: "Role", value: (r) => r.name,
      cell: (r) => (
        <div className="person-text">
          <span className="cell-title">
            <button type="button" className="row-link" onClick={() => setPanel({ kind: "role", id: r.id })}>{r.name}</button>
            {r.is_system && <Badge tone="primary">Built in</Badge>}
          </span>
          {r.description && <span className="cell-meta">{r.description}</span>}
        </div>
      ),
    },
    { id: "members", header: "Members", value: (r) => r.member_count, align: "right" },
    {
      id: "permissions", header: "Permissions", value: (r) => r.permissions.length, align: "right",
      exportValue: (r) => r.permissions.join(" "),
      cell: (r) => <span className="cell-meta">{r.permissions.length} of {catalog.length || "—"}</span>,
    },
  ], [catalog.length]);

  return (
    <>
      <PageHeader title="Roles & permissions" description="Each member has one role. A role grants a set of permissions."
        actions={canManage && (
          <button type="button" className="btn btn-primary" onClick={() => setPanel({ kind: "new" })}>
            <Icon name="plus" size={16} />New role
          </button>
        )} />
      <div className="stack-lg">
        <DataGrid title="Roles" data={roles} columns={columns} getRowId={(r) => r.id}
          searchText={(r) => `${r.name} ${r.description ?? ""}`} searchPlaceholder="Search roles" itemLabel="roles"
          exportName="roles" loading={rolesQuery.isLoading} error={rolesQuery.isError ? getApiError(rolesQuery.error) : undefined}
          emptyTitle="No roles yet" selectedId={role?.id ?? null} />
        <PermissionMatrix roles={roles} catalog={catalog} loading={rolesQuery.isLoading || catalogQuery.isLoading} />
      </div>

      <RolePanel key={panel?.kind === "role" ? panel.id : panel?.kind ?? "closed"} open={panel?.kind === "new" || !!role}
        role={role} organizationId={organization.id} token={token} catalog={catalog}
        myPermissions={organization.membership.permissions} editable={canManage && !role?.is_system}
        onClose={() => setPanel(null)} />
    </>
  );
}

function groupByModule(catalog: Permission[]): [string, Permission[]][] {
  const groups = new Map<string, Permission[]>();
  for (const permission of catalog) groups.set(permission.module, [...(groups.get(permission.module) ?? []), permission]);
  return [...groups.entries()];
}

/** Create or edit a role; the built-in Admin role (or any role, without
 *  roles.manage) opens read-only. */
function RolePanel({ open, role, organizationId, token, catalog, myPermissions, editable, onClose }: {
  open: boolean; role: Role | null; organizationId: string; token: string; catalog: Permission[];
  myPermissions: string[]; editable: boolean; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const [name, setName] = useState(role?.name ?? "");
  const [description, setDescription] = useState(role?.description ?? "");
  const [selected, setSelected] = useState<Set<string>>(new Set(role?.permissions ?? []));
  const [confirmDelete, setConfirmDelete] = useState(false);
  const groups = useMemo(() => groupByModule(catalog), [catalog]);

  const refresh = () => {
    queryClient.invalidateQueries({ queryKey: ["roles", organizationId] });
    queryClient.invalidateQueries({ queryKey: ["organization"] });  // your own permissions may have changed
  };
  const save = useMutation({
    mutationFn: async () => {
      const body = { name, description, permissions: [...selected] };
      return role
        ? (await api.patch<Role>(`/roles/${role.id}`, body, { headers: authHeaders(token) })).data
        : (await api.post<Role>("/roles", body, { headers: authHeaders(token) })).data;
    },
    onSuccess: () => { refresh(); onClose(); },
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/roles/${role!.id}`, { headers: authHeaders(token) }); },
    onSuccess: () => { refresh(); onClose(); },
  });

  const toggle = (key: string) => {
    const next = new Set(selected);
    if (next.has(key)) next.delete(key); else next.add(key);
    setSelected(next);
  };
  const busy = save.isPending || remove.isPending;
  const error = save.error ?? remove.error;
  const title = role ? role.name : "New role";

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={title}
      description={editable ? "You can only grant permissions you hold yourself." : role?.description ?? undefined}
      footer={editable && (
        <>
          {role && (confirmDelete
            ? <button type="button" className="btn btn-danger-ghost" onClick={() => remove.mutate()} disabled={busy}>
                {remove.isPending ? "Deleting…" : "Confirm delete"}
              </button>
            : <button type="button" className="btn btn-danger-ghost" onClick={() => setConfirmDelete(true)} disabled={busy}
                title={role.member_count ? "Move its members to another role first" : undefined}>
                Delete role
              </button>)}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="role-form" className="btn btn-primary" disabled={busy || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : role ? "Save role" : "Create role"}
          </button>
        </>
      )}>
      <form id="role-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy || !editable}>
          {editable && (
            <>
              <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} placeholder="Cost Controller" maxLength={80} required autoFocus={!role} />
              <Field label="Description" value={description} onChange={(e) => setDescription(e.target.value)}
                placeholder="What this role is for" maxLength={300} />
            </>
          )}
          {role && !editable && (
            <p className="form-note">{role.is_system ? "The built-in Admin role always holds every permission." : `${role.member_count} members have this role.`}</p>
          )}
          {groups.map(([module, permissions]) => (
            <div className="perm-group" key={module}>
              <span className="perm-group-title">{module}</span>
              {permissions.map((permission) => {
                const allowed = editable && myPermissions.includes(permission.key);
                return (
                  <label className={`perm-item${allowed ? "" : " disabled"}`} key={permission.key}>
                    <input type="checkbox" checked={selected.has(permission.key)} disabled={!allowed}
                      onChange={() => toggle(permission.key)} />
                    <span className="perm-text">
                      <span className="perm-label">{permission.label}</span>
                      <span className="perm-description">
                        {editable && !allowed ? "You don’t hold this permission, so you can’t grant it." : permission.description}
                      </span>
                    </span>
                  </label>
                );
              })}
            </div>
          ))}
          {error && <Notice>{getApiError(error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

function PermissionMatrix({ roles, catalog, loading }: { roles: Role[]; catalog: Permission[]; loading: boolean }) {
  return (
    <Card title="Permission matrix" description="What each role can do." flush>
      {loading && <div className="inline-loading padded"><Spinner />Loading…</div>}
      {!loading && roles.length === 0 && <EmptyState title="No roles yet" />}
      {!loading && roles.length > 0 && (
        <div className="table-wrap">
          <table className="table matrix">
            <thead>
              <tr><th className="grid-sticky">Permission</th>{roles.map((role) => <th key={role.id} className="check-cell">{role.name}</th>)}</tr>
            </thead>
            <tbody>
              {catalog.map((permission) => (
                <tr key={permission.key}>
                  <td className="grid-sticky"><span className="cell-title">{permission.label}</span><span className="cell-meta">{permission.description}</span></td>
                  {roles.map((role) => (
                    <td key={role.id} className="check-cell">
                      {role.permissions.includes(permission.key)
                        ? <span className="check-yes" aria-label="Allowed"><Icon name="check" size={14} /></span>
                        : <span className="check-no" aria-label="Not allowed"><Icon name="minus" size={14} /></span>}
                    </td>
                  ))}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}
