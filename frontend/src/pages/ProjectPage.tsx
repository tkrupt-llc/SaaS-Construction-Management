import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type Organization, type ProjectDetail, type ProjectStatus, type ProjectTeamMember,
} from "../lib/api";
import { useMembers, useProject, useProjectRoles, useSettings } from "../lib/queries";
import { Avatar, Badge, Card, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { SettingsForm } from "../components/SettingsForm";
import { SidePanel } from "../components/SidePanel";
import { ApprovalRulesList } from "./ApprovalRulesPage";
import { PROJECT_STATUS, PROJECT_STATUSES, ProjectFieldInputs, fieldsOf, fieldsPayload, type ProjectFieldDraft } from "./ProjectsPage";

type Tab = "overview" | "phases" | "team" | "approvals" | "settings";

/** One project: its details, work phases, team, approval rules and settings. */
export function ProjectPage({ organization, token, projectId, can, onBack }: {
  organization: Organization; token: string; projectId: string; can: (permission: string) => boolean; onBack: () => void;
}) {
  const query = useProject(token, organization.id, projectId);
  const [tab, setTab] = useState<Tab>("overview");
  const queryClient = useQueryClient();
  const project = query.data;
  const refresh = (updated?: ProjectDetail) => {
    if (updated) queryClient.setQueryData(["project", organization.id, projectId], updated);
    queryClient.invalidateQueries({ queryKey: ["projects", organization.id] });
  };
  const archive = useMutation({
    mutationFn: async (action: "archive" | "restore") =>
      (await api.post<ProjectDetail>(`/projects/${projectId}/${action}`, {}, { headers: authHeaders(token) })).data,
    onSuccess: refresh,
  });

  const back = <button type="button" className="link-btn" onClick={onBack}>← Projects</button>;
  if (query.isLoading) return <><div className="page-back">{back}</div><div className="inline-loading"><Spinner />Loading project…</div></>;
  if (query.isError || !project) {
    return <><div className="page-back">{back}</div><Notice>{query.isError ? getApiError(query.error) : "Project not found"}</Notice></>;
  }

  const tabs: { id: Tab; label: string }[] = [
    { id: "overview", label: "Overview" },
    { id: "phases", label: "Phases" },
    { id: "team", label: `Team (${project.team.length})` },
    ...(can("approvals.manage") ? [{ id: "approvals" as Tab, label: "Approval rules" }] : []),
    { id: "settings", label: "Settings" },
  ];
  const status = PROJECT_STATUS[project.status];

  return (
    <>
      <div className="page-back">{back}</div>
      <header className="page-header">
        <div>
          <h1>{project.name} <StatusChip tone={status.tone}>{status.label}</StatusChip>
            {project.archived_at && <> <Badge>Archived</Badge></>}</h1>
          <p>{[project.type_name, project.phase_name && `Now in ${project.phase_name}`].filter(Boolean).join(" · ")}</p>
        </div>
        {project.can_edit && (
          <div className="page-actions">
            <button type="button" className="btn btn-secondary" disabled={archive.isPending}
              onClick={() => archive.mutate(project.archived_at ? "restore" : "archive")}>
              {project.archived_at ? "Restore" : "Archive"}
            </button>
          </div>
        )}
      </header>
      {archive.isError && <Notice>{getApiError(archive.error)}</Notice>}
      <div className="tabs" role="tablist" aria-label="Project">
        {tabs.map((t) => (
          <button key={t.id} type="button" role="tab" aria-selected={tab === t.id}
            className={`tab${tab === t.id ? " active" : ""}`} onClick={() => setTab(t.id)}>{t.label}</button>
        ))}
      </div>
      {tab === "overview" && <OverviewTab key={project.id} project={project} token={token} onSaved={refresh} />}
      {tab === "phases" && <PhasesTab key={project.phases.map((p) => p.id + p.name).join()} project={project} token={token} onSaved={refresh} />}
      {tab === "team" && <TeamTab project={project} organization={organization} token={token} canViewMembers={can("members.view")}
        onSaved={refresh} />}
      {tab === "approvals" && (
        <div className="stack-lg">
          <ApprovalRulesList organization={organization} token={token} canViewMembers={can("members.view")} projectId={project.id} />
        </div>
      )}
      {tab === "settings" && <ProjectSettings organization={organization} token={token} projectId={project.id} />}
    </>
  );
}

function OverviewTab({ project, token, onSaved }: { project: ProjectDetail; token: string; onSaved: (p: ProjectDetail) => void }) {
  const [name, setName] = useState(project.name);
  const [status, setStatus] = useState<ProjectStatus>(project.status);
  const [fields, setFields] = useState<ProjectFieldDraft>(fieldsOf(project));
  const [saved, setSaved] = useState(false);
  const save = useMutation({
    mutationFn: async () => (await api.patch<ProjectDetail>(`/projects/${project.id}`, {
      name: name.trim(), status, ...fieldsPayload(fields),
    }, { headers: authHeaders(token) })).data,
    onSuccess: (updated) => { setSaved(true); onSaved(updated); },
  });

  return (
    <form onSubmit={(event: FormEvent) => { event.preventDefault(); setSaved(false); save.mutate(); }}>
      <Card title="Project details"
        description={project.can_edit ? undefined : "Only someone who manages the project can change these."}
        footer={project.can_edit && (
          <>
            <div className="card-footer-status">
              {save.isError && <span className="text-danger">{getApiError(save.error)}</span>}
              {saved && !save.isPending && <span className="text-success">Changes saved.</span>}
            </div>
            <button type="submit" className="btn btn-primary" disabled={save.isPending || !name.trim()}>
              {save.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        <fieldset className="stack" disabled={!project.can_edit || save.isPending}>
          <div className="form-grid">
            <Field label="Project name" value={name} onChange={(e) => setName(e.target.value)} maxLength={255} required />
            <SelectField label="Status" value={status} onChange={(e) => setStatus(e.target.value as ProjectStatus)}>
              {PROJECT_STATUSES.map((s) => <option key={s} value={s}>{PROJECT_STATUS[s].label}</option>)}
            </SelectField>
          </div>
          <Field label="Project type" value={project.type_name ?? "—"} disabled
            hint="The type sets the phases a project starts with; it can't be changed afterwards." />
          <ProjectFieldInputs draft={fields} onChange={setFields} />
        </fieldset>
      </Card>
    </form>
  );
}

let nextPhaseKey = 1;
type DraftPhase = { key: number; id?: string; name: string };

/** The project's own work phases, in order, and which one it is in now. */
function PhasesTab({ project, token, onSaved }: { project: ProjectDetail; token: string; onSaved: (p: ProjectDetail) => void }) {
  const [phases, setPhases] = useState<DraftPhase[]>(() => project.phases.map((p) => ({ key: nextPhaseKey++, id: p.id, name: p.name })));
  const save = useMutation({
    mutationFn: async () => (await api.put<ProjectDetail>(`/projects/${project.id}/phases`, {
      phases: phases.map((p) => ({ id: p.id, name: p.name.trim() })),
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  const setCurrent = useMutation({
    mutationFn: async (phaseId: string) => (await api.patch<ProjectDetail>(`/projects/${project.id}`, {
      current_phase_id: phaseId || null,
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  const move = (index: number, by: number) => {
    const next = [...phases];
    [next[index], next[index + by]] = [next[index + by], next[index]];
    setPhases(next);
  };
  const changed = JSON.stringify(phases.map((p) => [p.id, p.name])) !== JSON.stringify(project.phases.map((p) => [p.id, p.name]));
  const editable = project.can_edit;

  return (
    <div className="stack-lg">
      <Card title="Current phase" description="Where the project mainly is now. Progress itself is the status.">
        <SelectField label="Current phase" value={project.current_phase_id ?? ""} disabled={!editable || setCurrent.isPending}
          onChange={(e) => setCurrent.mutate(e.target.value)}>
          <option value="">Not set</option>
          {project.phases.map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
        </SelectField>
        {setCurrent.isError && <Notice>{getApiError(setCurrent.error)}</Notice>}
      </Card>
      <form onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <Card title="Work phases"
          description="Budgets, bid packages, milestones and tasks are grouped under these. They started from the project type; changing them here changes only this project."
          footer={editable && (
            <>
              <div className="card-footer-status">{save.isError && <span className="text-danger">{getApiError(save.error)}</span>}</div>
              {changed && (
                <button type="button" className="btn btn-ghost" disabled={save.isPending}
                  onClick={() => setPhases(project.phases.map((p) => ({ key: nextPhaseKey++, id: p.id, name: p.name })))}>Discard</button>
              )}
              <button type="submit" className="btn btn-primary" disabled={!changed || save.isPending || phases.some((p) => !p.name.trim())}>
                {save.isPending ? <><Spinner />Saving…</> : "Save phases"}
              </button>
            </>
          )}>
          <fieldset className="stack" disabled={!editable || save.isPending}>
            <ol className="rule-steps">
              {phases.map((phase, index) => {
                const isCurrent = !!phase.id && phase.id === project.current_phase_id;
                return (
                  <li key={phase.key} className="chain-step-head">
                    <span className="rule-step-number">{index + 1}</span>
                    <input className="input" aria-label={`Phase ${index + 1} name`} value={phase.name} maxLength={100} required
                      onChange={(e) => setPhases(phases.map((p) => (p.key === phase.key ? { ...p, name: e.target.value } : p)))} />
                    {isCurrent && <Badge tone="primary">Current</Badge>}
                    {editable && (
                      <>
                        <button type="button" className="icon-btn" aria-label="Move up" title="Move up" disabled={index === 0}
                          onClick={() => move(index, -1)}><span aria-hidden="true">↑</span></button>
                        <button type="button" className="icon-btn" aria-label="Move down" title="Move down"
                          disabled={index === phases.length - 1} onClick={() => move(index, 1)}><span aria-hidden="true">↓</span></button>
                        <button type="button" className="icon-btn" aria-label="Remove phase"
                          title={isCurrent ? "Choose another current phase first" : "Remove phase"}
                          disabled={isCurrent || phases.length === 1}
                          onClick={() => setPhases(phases.filter((p) => p.key !== phase.key))}><Icon name="x" size={14} /></button>
                      </>
                    )}
                  </li>
                );
              })}
            </ol>
            {editable && phases.length < 30 && (
              <button type="button" className="btn btn-ghost chain-add"
                onClick={() => setPhases([...phases, { key: nextPhaseKey++, name: "" }])}><Icon name="plus" size={16} />Add phase</button>
            )}
          </fieldset>
        </Card>
      </form>
    </div>
  );
}

type TeamPanel = { kind: "add" } | { kind: "member"; userId: string } | null;

function TeamTab({ project, organization, token, canViewMembers, onSaved }: {
  project: ProjectDetail; organization: Organization; token: string; canViewMembers: boolean; onSaved: (p: ProjectDetail) => void;
}) {
  const [panel, setPanel] = useState<TeamPanel>(null);
  const member = panel?.kind === "member" ? project.team.find((m) => m.user_id === panel.userId) ?? null : null;

  return (
    <>
      <Card title="Team" flush
        description="Being on the team lets a member see the project. Project roles grant no permissions; a role that manages the project lets its holders edit it."
        actions={project.can_edit && canViewMembers && (
          <button type="button" className="btn btn-secondary" onClick={() => setPanel({ kind: "add" })}>
            <Icon name="plus" size={16} />Add member
          </button>
        )}>
        {project.team.length === 0 && <EmptyState title="No one is on the team yet" />}
        <ul className="team-list">
          {project.team.map((m) => (
            <li key={m.user_id} className="team-row">
              <Avatar name={m.name || m.email || "?"} size="sm" />
              <div className="person-text">
                {project.can_edit
                  ? <button type="button" className="row-link" onClick={() => setPanel({ kind: "member", userId: m.user_id })}>{m.name}</button>
                  : <span className="cell-title">{m.name}</span>}
                {m.email && m.email !== m.name && <span className="cell-meta">{m.email}</span>}
              </div>
              <span className="team-roles">
                {m.roles.length === 0 && <span className="cell-meta">No project role</span>}
                {m.roles.map((r) => <Badge key={r.id} tone={r.manages_project ? "primary" : "neutral"}>{r.name}</Badge>)}
              </span>
            </li>
          ))}
        </ul>
        {project.can_edit && !canViewMembers && (
          <p className="form-note padded">Adding people needs the View members permission.</p>
        )}
      </Card>
      <TeamMemberPanel key={panel ? (panel.kind === "member" ? panel.userId : "add") : "closed"} open={!!panel} member={member}
        project={project} organization={organization} token={token} canViewMembers={canViewMembers}
        onClose={() => setPanel(null)} onSaved={(updated) => { onSaved(updated); setPanel(null); }} />
    </>
  );
}

/** Add someone to the team, or change or remove a member's project roles. */
function TeamMemberPanel({ open, member, project, organization, token, canViewMembers, onClose, onSaved }: {
  open: boolean; member: ProjectTeamMember | null; project: ProjectDetail; organization: Organization; token: string;
  canViewMembers: boolean; onClose: () => void; onSaved: (p: ProjectDetail) => void;
}) {
  const members = useMembers(token, organization.id, open && !member && canViewMembers).data ?? [];
  const roles = useProjectRoles(token, organization.id, open).data ?? [];
  const onTeam = new Set(project.team.map((m) => m.user_id));
  const candidates = members.filter((m) => !onTeam.has(m.user_id));
  const [userId, setUserId] = useState("");
  const [selected, setSelected] = useState<Set<string>>(new Set(member?.roles.map((r) => r.id) ?? []));
  const chosenUser = member?.user_id ?? (userId || candidates[0]?.user_id || "");
  const headers = { headers: authHeaders(token) };

  const save = useMutation({
    mutationFn: async () => (await api.put<ProjectDetail>(`/projects/${project.id}/team/${chosenUser}`,
      { project_role_ids: [...selected] }, headers)).data,
    onSuccess: onSaved,
  });
  const remove = useMutation({
    mutationFn: async () => (await api.delete<ProjectDetail>(`/projects/${project.id}/team/${member!.user_id}`, headers)).data,
    onSuccess: onSaved,
  });
  const toggle = (id: string) => {
    const next = new Set(selected);
    if (next.has(id)) next.delete(id); else next.add(id);
    setSelected(next);
  };
  const busy = save.isPending || remove.isPending;
  const error = save.error ?? remove.error;

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }}
      title={member ? member.name ?? "Team member" : "Add to the team"}
      description={member ? member.email ?? undefined : "They will see this project and can be chosen for its approval steps."}
      footer={(
        <>
          {member && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy} onClick={() => remove.mutate()}>
              {remove.isPending ? "Removing…" : "Remove from team"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="team-member-form" className="btn btn-primary" disabled={busy || !chosenUser}>
            {save.isPending ? <><Spinner />Saving…</> : member ? "Save roles" : "Add to team"}
          </button>
        </>
      )}>
      <form id="team-member-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          {!member && (candidates.length
            ? (
              <SelectField label="Member" value={chosenUser} onChange={(e) => setUserId(e.target.value)}>
                {candidates.map((m) => <option key={m.user_id} value={m.user_id}>{m.full_name || m.email}</option>)}
              </SelectField>
            )
            : <p className="form-note">Everyone in the organization is already on this team.</p>)}
          <div className="perm-group">
            <span className="perm-group-title">Project roles</span>
            {roles.filter((r) => r.is_active || selected.has(r.id)).map((r) => (
              <label className="perm-item" key={r.id}>
                <input type="checkbox" checked={selected.has(r.id)} onChange={() => toggle(r.id)} />
                <span className="perm-text">
                  <span className="perm-label">{r.name}</span>
                  {r.manages_project && <span className="perm-description">Manages the project: can edit it and its team.</span>}
                </span>
              </label>
            ))}
          </div>
          {error && <Notice>{getApiError(error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}

function ProjectSettings({ organization, token, projectId }: { organization: Organization; token: string; projectId: string }) {
  const settings = useSettings(token, organization.id, { projectId });
  const any = (settings.data ?? []).some((s) => s.allowed_levels.includes("project"));
  if (settings.isLoading) return <div className="inline-loading"><Spinner />Loading settings…</div>;
  if (!any) return <EmptyState title="No settings can be changed per project yet" />;
  return (
    <div className="stack-lg">
      <SettingsForm organizationId={organization.id} token={token} projectId={projectId} />
    </div>
  );
}
