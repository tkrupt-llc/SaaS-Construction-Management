import { useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization, type Permission, type Role } from "../lib/api";
import { usePermissionCatalog, useRoles } from "../lib/queries";
import { Badge, Card, EmptyState, Field, Icon, Notice, Spinner } from "../components/ui";

type Editing = { mode: "new" } | { mode: "edit"; role: Role } | null;

export function RolesPage({ organization, token, canManage }: { organization: Organization; token: string; canManage: boolean }) {
  const rolesQuery = useRoles(token, organization.id);
  const catalogQuery = usePermissionCatalog(token);
  const [editing, setEditing] = useState<Editing>(null);
  const roles = rolesQuery.data ?? [];
  const catalog = catalogQuery.data ?? [];

  return (
    <div className="stack-lg">
      {!canManage && <Notice tone="info">You can see every role and what it allows. Changing roles needs the “Manage roles” permission.</Notice>}

      {editing && (
        <RoleEditor key={editing.mode === "edit" ? editing.role.id : "new"} organizationId={organization.id} token={token}
          role={editing.mode === "edit" ? editing.role : null} catalog={catalog}
          myPermissions={organization.membership.permissions} onDone={() => setEditing(null)} />
      )}

      <Card title={<>Roles{rolesQuery.isSuccess && <span className="count">{roles.length}</span>}</>}
        description="Each member has one role. A role grants a set of permissions."
        actions={canManage && !editing && (
          <button type="button" className="btn btn-primary btn-sm" onClick={() => setEditing({ mode: "new" })}>
            <Icon name="plus" size={14} />New role
          </button>
        )} flush>
        {rolesQuery.isLoading && <div className="inline-loading padded"><Spinner />Loading roles…</div>}
        {rolesQuery.isError && <div className="padded"><Notice>{getApiError(rolesQuery.error)}</Notice></div>}
        {rolesQuery.isSuccess && (
          <div className="table-wrap">
            <table className="table">
              <thead><tr><th>Role</th><th className="col-num">Members</th><th className="col-num">Permissions</th><th className="col-action"><span className="sr-only">Actions</span></th></tr></thead>
              <tbody>
                {roles.map((role) => (
                  <tr key={role.id}>
                    <td>
                      <span className="cell-title">{role.name}{role.is_system && <Badge tone="primary">Built in</Badge>}</span>
                      {role.description && <span className="cell-meta">{role.description}</span>}
                    </td>
                    <td className="col-num cell-meta">{role.member_count}</td>
                    <td className="col-num cell-meta">{role.permissions.length} of {catalog.length || "—"}</td>
                    <td className="col-action">
                      {canManage && !role.is_system && (
                        <button type="button" className="btn btn-ghost btn-sm" onClick={() => setEditing({ mode: "edit", role })}>Edit</button>
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Card>

      <PermissionMatrix roles={roles} catalog={catalog} loading={rolesQuery.isLoading || catalogQuery.isLoading} />
    </div>
  );
}

function groupByModule(catalog: Permission[]): [string, Permission[]][] {
  const groups = new Map<string, Permission[]>();
  for (const permission of catalog) groups.set(permission.module, [...(groups.get(permission.module) ?? []), permission]);
  return [...groups.entries()];
}

function RoleEditor({ organizationId, token, role, catalog, myPermissions, onDone }: {
  organizationId: string; token: string; role: Role | null; catalog: Permission[]; myPermissions: string[]; onDone: () => void;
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
    onSuccess: () => { refresh(); onDone(); },
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/roles/${role!.id}`, { headers: authHeaders(token) }); },
    onSuccess: () => { refresh(); onDone(); },
  });

  const toggle = (key: string) => {
    const next = new Set(selected);
    if (next.has(key)) next.delete(key); else next.add(key);
    setSelected(next);
  };
  const busy = save.isPending || remove.isPending;
  const error = save.error ?? remove.error;

  return (
    <form onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
      <Card title={role ? `Edit ${role.name}` : "New role"}
        description="You can only grant permissions you hold yourself."
        footer={
          <>
            <div className="card-footer-status">{error && <span className="text-danger">{getApiError(error)}</span>}</div>
            {role && (confirmDelete
              ? <button type="button" className="btn btn-danger-ghost" onClick={() => remove.mutate()} disabled={busy}>
                  {remove.isPending ? "Deleting…" : "Confirm delete"}
                </button>
              : <button type="button" className="btn btn-danger-ghost" onClick={() => setConfirmDelete(true)} disabled={busy}
                  title={role.member_count ? "Move its members to another role first" : undefined}>
                  Delete role
                </button>)}
            <button type="button" className="btn btn-ghost" onClick={onDone} disabled={busy}>Cancel</button>
            <button type="submit" className="btn btn-primary" disabled={busy || !name.trim()}>
              {save.isPending ? <><Spinner />Saving…</> : role ? "Save role" : "Create role"}
            </button>
          </>
        }>
        <fieldset className="stack" disabled={busy}>
          <div className="form-grid">
            <Field label="Name" value={name} onChange={(e) => setName(e.target.value)} placeholder="Cost Controller" maxLength={80} required />
            <Field label="Description" value={description} onChange={(e) => setDescription(e.target.value)}
              placeholder="What this role is for" maxLength={300} />
          </div>
          {groups.map(([module, permissions]) => (
            <div className="perm-group" key={module}>
              <span className="perm-group-title">{module}</span>
              {permissions.map((permission) => {
                const allowed = myPermissions.includes(permission.key);
                return (
                  <label className={`perm-item${allowed ? "" : " disabled"}`} key={permission.key}>
                    <input type="checkbox" checked={selected.has(permission.key)} disabled={!allowed}
                      onChange={() => toggle(permission.key)} />
                    <span className="perm-text">
                      <span className="perm-label">{permission.label}</span>
                      <span className="perm-description">
                        {allowed ? permission.description : "You don’t hold this permission, so you can’t grant it."}
                      </span>
                    </span>
                  </label>
                );
              })}
            </div>
          ))}
        </fieldset>
      </Card>
    </form>
  );
}

function PermissionMatrix({ roles, catalog, loading }: { roles: Role[]; catalog: Permission[]; loading: boolean }) {
  const groups = useMemo(() => groupByModule(catalog), [catalog]);
  return (
    <Card title="Permission matrix" description="What each role can do." flush>
      {loading && <div className="inline-loading padded"><Spinner />Loading…</div>}
      {!loading && roles.length === 0 && <EmptyState title="No roles yet" />}
      {!loading && roles.length > 0 && (
        <div className="table-wrap">
          <table className="table matrix">
            <thead>
              <tr><th>Permission</th>{roles.map((role) => <th key={role.id} className="check-cell">{role.name}</th>)}</tr>
            </thead>
            <tbody>
              {groups.map(([module, permissions]) => [
                <tr key={module} className="matrix-group"><td colSpan={roles.length + 1}>{module}</td></tr>,
                ...permissions.map((permission) => (
                  <tr key={permission.key}>
                    <td><span className="cell-title">{permission.label}</span><span className="cell-meta">{permission.description}</span></td>
                    {roles.map((role) => (
                      <td key={role.id} className="check-cell">
                        {role.permissions.includes(permission.key)
                          ? <span className="check-yes" aria-label="Allowed"><Icon name="check" size={14} /></span>
                          : <span className="check-no" aria-label="Not allowed"><Icon name="minus" size={14} /></span>}
                      </td>
                    ))}
                  </tr>
                )),
              ])}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}
