import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type CompanyType, type Organization, type ProjectDetail, type ProjectStatus, type ProjectTeamMember,
} from "../lib/api";
import { useMembers, useProject, useProjectRoles, useProjectTax, useSettings, useTaxCodes } from "../lib/queries";
import { Avatar, Badge, Card, Detail, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { formatDate } from "../lib/format";
import { SettingsForm } from "../components/SettingsForm";
import { SidePanel } from "../components/SidePanel";
import { ApprovalRulesList } from "./ApprovalRulesPage";
import { ProjectBidsTab } from "./ProjectBidsTab";
import { ProjectBudgetTab } from "./ProjectBudgetTab";
import { ProjectContractsTab } from "./ProjectContractsTab";
import { ProjectDocumentsTab } from "./ProjectDocumentsTab";
import { ProjectCostCodesTab } from "./ProjectCostCodesTab";
import { ProjectScheduleTab } from "./ProjectScheduleTab";
import { formatRate } from "./TaxCodesPage";
import { PROJECT_STATUS, PROJECT_STATUSES, ProjectFieldInputs, fieldsOf, fieldsPayload, type ProjectFieldDraft } from "./ProjectsPage";
import { navigate, useSegment } from "../lib/route";
import { ProjectCloseoutTab } from "./ProjectCloseoutTab";
import { ProjectFundingTab } from "./ProjectFundingTab";
import { ProjectDashboard } from "../components/Dashboard";
import { ProjectReport } from "./ProjectReport";

type Tab = "overview" | "phases" | "budget" | "funding" | "bids" | "contracts" | "documents" | "schedule" | "team" | "closeout" | "settings";

/** One project: its details, work phases, budget, bids, team and settings. */
const TABS: Tab[] = ["overview", "phases", "budget", "funding", "bids", "contracts", "documents", "schedule", "team", "closeout", "settings"];

export function ProjectPage({ organization, token, projectId, can, onBack }: {
  organization: Organization; token: string; projectId: string; can: (permission: string) => boolean; onBack: () => void;
}) {
  const query = useProject(token, organization.id, projectId);
  const [tabPart, setTab] = useSegment(2);
  const tab: Tab = TABS.includes(tabPart as Tab) ? tabPart as Tab : "overview";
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

  if (tabPart === "report") {
    return <ProjectReport organization={organization} token={token} projectId={project.id} onBack={() => setTab(null)} />;
  }

  // Mirrors fn_funding_can_see: people who run or oversee the project.
  const seesFunding = project.can_edit || can("projects.view_all") || can("payments.manage");
  const tabs: { id: Tab; label: string }[] = [
    { id: "overview", label: "Overview" },
    { id: "phases", label: "Phases" },
    { id: "budget", label: "Budget" },
    ...(seesFunding ? [{ id: "funding" as const, label: "Funding" }] : []),
    { id: "bids", label: "Bids" },
    { id: "contracts", label: "Contracts" },
    { id: "documents", label: "Documents" },
    { id: "schedule", label: "Schedule" },
    { id: "team", label: `Team (${project.team.length})` },
    { id: "closeout", label: "Closeout" },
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
        <div className="page-actions">
          <button type="button" className="btn btn-secondary" onClick={() => setTab("report")}>Report</button>
          {project.can_edit && (
            <button type="button" className="btn btn-secondary" disabled={archive.isPending}
              onClick={() => archive.mutate(project.archived_at ? "restore" : "archive")}>
              {project.archived_at ? "Restore" : "Archive"}
            </button>
          )}
        </div>
      </header>
      {archive.isError && <Notice>{getApiError(archive.error)}</Notice>}
      {project.status === "completed" && <Notice tone="info">This project is closed, so it can't change. Its final account is on the Closeout tab.</Notice>}
      <div className="tabs" role="tablist" aria-label="Project">
        {tabs.map((t) => (
          <button key={t.id} type="button" role="tab" aria-selected={tab === t.id}
            className={`tab${tab === t.id ? " active" : ""}`} onClick={() => setTab(t.id === "overview" ? null : t.id)}>{t.label}</button>
        ))}
      </div>
      {tab === "overview" && <ProjectDashboard organization={organization} token={token} projectId={project.id} />}
      {tab === "overview" && <OverviewTab key={project.id} companyType={organization.company_type} project={project} token={token} onSaved={refresh} />}
      {tab === "phases" && (
        <div className="stack-lg">
          <PhasesTab project={project} token={token} onSaved={refresh} />
          <ProjectCostCodesTab part="work" project={project} organizationId={organization.id} token={token} />
        </div>
      )}
      {tab === "budget" && <ProjectBudgetTab project={project} organization={organization} token={token} />}
      {tab === "funding" && seesFunding && <ProjectFundingTab project={project} organization={organization} token={token} />}
      {tab === "bids" && <ProjectBidsTab project={project} organization={organization} token={token}
        onOpenContract={(id) => navigate(`/projects/${projectId}/contracts/${id}`)} />}
      {tab === "contracts" && <ProjectContractsTab project={project} organization={organization} token={token} />}
      {tab === "documents" && <ProjectDocumentsTab project={project} organization={organization} token={token} />}
      {tab === "schedule" && <ProjectScheduleTab project={project} organizationId={organization.id} token={token} />}
      {tab === "team" && <TeamTab project={project} organization={organization} token={token} canViewMembers={can("members.view")}
        onSaved={refresh} />}
      {tab === "closeout" && <ProjectCloseoutTab project={project} organization={organization} token={token} onClosed={refresh} />}
      {tab === "settings" && (
        <ProjectSettings organization={organization} token={token} project={project} canManageCompanyCodes={can("cost_codes.manage")}
          canManageApprovals={can("approvals.manage")} canViewMembers={can("members.view")} />
      )}
    </>
  );
}

function OverviewTab({ project, token, companyType, onSaved }: { companyType: CompanyType; project: ProjectDetail; token: string; onSaved: (p: ProjectDetail) => void }) {
  const [editing, setEditing] = useState(false);
  const [saved, setSaved] = useState(false);
  if (editing) {
    return <OverviewForm companyType={companyType} project={project} token={token} onCancel={() => setEditing(false)}
      onSaved={(updated) => { setEditing(false); setSaved(true); onSaved(updated); }} />;
  }
  const status = PROJECT_STATUS[project.status];
  const location = [project.address, project.city, project.state, project.zip_code].filter(Boolean).join(", ");
  return (
    <Card title="Project details"
      description={saved ? <span className="text-success">Changes saved.</span> : undefined}
      actions={project.can_edit && (
        <button type="button" className="btn btn-ghost btn-sm" onClick={() => { setSaved(false); setEditing(true); }}>Edit</button>
      )}>
      <dl className="details">
        <Detail label="Project name" value={project.name} />
        <Detail label="Status" value={<StatusChip tone={status.tone}>{status.label}</StatusChip>} />
        <Detail label="Project type" value={project.type_name} />
        <Detail label="Current phase" value={project.phase_name} />
        <Detail label="Client" value={project.client_name} />
        <Detail label="General contractor" value={project.general_contractor_name} />
        <Detail label="Construction manager" value={project.construction_manager_name} />
        <Detail label="Start date" value={project.start_date && formatDay(project.start_date)} />
        <Detail label="Estimated end date" value={project.estimated_end_date && formatDay(project.estimated_end_date)} />
        <Detail label="Location" value={location} />
        <Detail label="Description" value={project.description && <span className="pre-line">{project.description}</span>} />
      </dl>
    </Card>
  );
}

/** A date-only value ("2026-11-11"), read as a local day so it does not shift a day west of UTC. */
function formatDay(day: string): string {
  return formatDate(`${day}T00:00:00`);
}

function OverviewForm({ project, token, companyType, onCancel, onSaved }: {
  companyType: CompanyType;
  project: ProjectDetail; token: string; onCancel: () => void; onSaved: (p: ProjectDetail) => void;
}) {
  const [name, setName] = useState(project.name);
  const [status, setStatus] = useState<ProjectStatus>(project.status);
  const [fields, setFields] = useState<ProjectFieldDraft>(fieldsOf(project));
  const save = useMutation({
    mutationFn: async () => (await api.patch<ProjectDetail>(`/projects/${project.id}`, {
      name: name.trim(), status, ...fieldsPayload(fields),
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });

  return (
    <form onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
      <Card title="Edit project details"
        footer={(
          <>
            <div className="card-footer-status">
              {save.isError && <span className="text-danger">{getApiError(save.error)}</span>}
            </div>
            <button type="button" className="btn btn-ghost" onClick={onCancel} disabled={save.isPending}>Cancel</button>
            <button type="submit" className="btn btn-primary" disabled={save.isPending || !name.trim()}>
              {save.isPending ? <><Spinner />Saving…</> : "Save changes"}
            </button>
          </>
        )}>
        <fieldset className="stack" disabled={save.isPending}>
          <div className="form-grid">
            <Field label="Project name" value={name} onChange={(e) => setName(e.target.value)} maxLength={255} required autoFocus />
            <SelectField label="Status" value={status} onChange={(e) => setStatus(e.target.value as ProjectStatus)}
              hint="Completed is set by closing the project on its Closeout tab.">
              {PROJECT_STATUSES.filter((s) => s !== "completed").map((s) => <option key={s} value={s}>{PROJECT_STATUS[s].label}</option>)}
            </SelectField>
          </div>
          <Field label="Project type" value={project.type_name ?? "—"} disabled
            hint="The type sets the phases a project starts with; it can't be changed afterwards." />
          <ProjectFieldInputs draft={fields} onChange={setFields} companyType={companyType} saved={fieldsOf(project)} />
        </fieldset>
      </Card>
    </form>
  );
}

let nextPhaseKey = 1;
type DraftPhase = { key: number; id?: string; name: string };

/** The project's own work phases, in order, and which one it is in now. */
function PhasesTab({ project, token, onSaved }: { project: ProjectDetail; token: string; onSaved: (p: ProjectDetail) => void }) {
  const [editing, setEditing] = useState(false);
  const [saved, setSaved] = useState(false);
  const setCurrent = useMutation({
    mutationFn: async (phaseId: string) => (await api.patch<ProjectDetail>(`/projects/${project.id}`, {
      current_phase_id: phaseId,
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  if (editing) {
    return <PhasesForm project={project} token={token} onCancel={() => setEditing(false)}
      onSaved={(updated) => { setEditing(false); setSaved(true); onSaved(updated); }} />;
  }
  return (
    <Card title="Work phases"
      description={saved ? <span className="text-success">Phases saved.</span>
        : "Budgets, bid packages, milestones and tasks are grouped under these. Progress itself is the status."}
      actions={project.can_edit && (
        <button type="button" className="btn btn-ghost btn-sm" onClick={() => { setSaved(false); setEditing(true); }}>Edit</button>
      )}>
      <ol className="rule-steps">
        {project.phases.map((phase, index) => {
          const isCurrent = phase.id === project.current_phase_id;
          return (
            <li key={phase.id} className="chain-step-head">
              <span className="rule-step-number">{index + 1}</span>
              <span className="phase-name">{phase.name}</span>
              {isCurrent && <Badge tone="primary">Current</Badge>}
              {!isCurrent && project.can_edit && (
                <button type="button" className="btn btn-ghost btn-sm" disabled={setCurrent.isPending}
                  onClick={() => { setSaved(false); setCurrent.mutate(phase.id); }}>Make current</button>
              )}
            </li>
          );
        })}
      </ol>
      {setCurrent.isError && <Notice>{getApiError(setCurrent.error)}</Notice>}
    </Card>
  );
}

function PhasesForm({ project, token, onCancel, onSaved }: {
  project: ProjectDetail; token: string; onCancel: () => void; onSaved: (p: ProjectDetail) => void;
}) {
  const [phases, setPhases] = useState<DraftPhase[]>(() => project.phases.map((p) => ({ key: nextPhaseKey++, id: p.id, name: p.name })));
  const save = useMutation({
    mutationFn: async () => (await api.put<ProjectDetail>(`/projects/${project.id}/phases`, {
      phases: phases.map((p) => ({ id: p.id, name: p.name.trim() })),
    }, { headers: authHeaders(token) })).data,
    onSuccess: onSaved,
  });
  const move = (index: number, by: number) => {
    const next = [...phases];
    [next[index], next[index + by]] = [next[index + by], next[index]];
    setPhases(next);
  };
  const changed = JSON.stringify(phases.map((p) => [p.id, p.name])) !== JSON.stringify(project.phases.map((p) => [p.id, p.name]));

  return (
    <form onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
      <Card title="Edit work phases"
        description="They started from the project type; changing them here changes only this project."
        footer={(
          <>
            <div className="card-footer-status">{save.isError && <span className="text-danger">{getApiError(save.error)}</span>}</div>
            <button type="button" className="btn btn-ghost" onClick={onCancel} disabled={save.isPending}>Cancel</button>
            <button type="submit" className="btn btn-primary" disabled={!changed || save.isPending || phases.some((p) => !p.name.trim())}>
              {save.isPending ? <><Spinner />Saving…</> : "Save phases"}
            </button>
          </>
        )}>
        <fieldset className="stack" disabled={save.isPending}>
          <ol className="rule-steps">
            {phases.map((phase, index) => {
              const isCurrent = !!phase.id && phase.id === project.current_phase_id;
              return (
                <li key={phase.key} className="chain-step-head">
                  <span className="rule-step-number">{index + 1}</span>
                  <input className="input" aria-label={`Phase ${index + 1} name`} value={phase.name} maxLength={100} required
                    onChange={(e) => setPhases(phases.map((p) => (p.key === phase.key ? { ...p, name: e.target.value } : p)))} />
                  {isCurrent && <Badge tone="primary">Current</Badge>}
                  <button type="button" className="icon-btn" aria-label="Move up" title="Move up" disabled={index === 0}
                    onClick={() => move(index, -1)}><span aria-hidden="true">↑</span></button>
                  <button type="button" className="icon-btn" aria-label="Move down" title="Move down"
                    disabled={index === phases.length - 1} onClick={() => move(index, 1)}><span aria-hidden="true">↓</span></button>
                  <button type="button" className="icon-btn" aria-label="Remove phase"
                    title={isCurrent ? "Make another phase current first" : "Remove phase"}
                    disabled={isCurrent || phases.length === 1}
                    onClick={() => setPhases(phases.filter((p) => p.key !== phase.key))}><Icon name="x" size={14} /></button>
                </li>
              );
            })}
          </ol>
          {phases.length < 30 && (
            <button type="button" className="btn btn-ghost chain-add"
              onClick={() => setPhases([...phases, { key: nextPhaseKey++, name: "" }])}><Icon name="plus" size={16} />Add phase</button>
          )}
        </fieldset>
      </Card>
    </form>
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

function ProjectSettings({ organization, token, project, canManageCompanyCodes, canManageApprovals, canViewMembers }: {
  organization: Organization; token: string; project: ProjectDetail; canManageCompanyCodes: boolean; canManageApprovals: boolean;
  canViewMembers: boolean;
}) {
  const projectId = project.id;
  const settings = useSettings(token, organization.id, { projectId });
  const any = (settings.data ?? []).some((s) => s.allowed_levels.includes("project"));
  return (
    <div className="stack-lg">
      <ProjectTaxCard organizationId={organization.id} token={token} projectId={projectId} canEdit={project.can_edit} />
      <ProjectCostCodesTab part="codes" project={project} organizationId={organization.id} token={token} canManageCompanyCodes={canManageCompanyCodes} />
      {any &&<SettingsForm organizationId={organization.id} token={token} projectId={projectId} />}
      {canManageApprovals && (
        <ApprovalRulesList organization={organization} token={token} canViewMembers={canViewMembers} projectId={projectId} />
      )}
    </div>
  );
}

/** The project's tax code (Task 7.3): the company default, or one it picks. */
function ProjectTaxCard({ organizationId, token, projectId, canEdit }: {
  organizationId: string; token: string; projectId: string; canEdit: boolean;
}) {
  const queryClient = useQueryClient();
  const tax = useProjectTax(token, organizationId, projectId);
  const codes = useTaxCodes(token, organizationId);
  const save = useMutation({
    mutationFn: async (taxCodeId: string | null) => {
      await api.put(`/projects/${projectId}/tax`, { tax_code_id: taxCodeId }, { headers: authHeaders(token) });
    },
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ["project-tax", organizationId, projectId] });
      queryClient.invalidateQueries({ queryKey: ["tax-codes", organizationId] });
    },
  });
  const fallback = codes.data?.find((c) => c.is_default);

  return (
    <Card title="Tax" description="Budgets, contracts and invoices on this project will start from this code.">
      {(tax.isLoading || codes.isLoading) && <div className="inline-loading"><Spinner />Loading…</div>}
      {(tax.error ?? codes.error) && <Notice>{getApiError(tax.error ?? codes.error)}</Notice>}
      {tax.data && codes.data && (canEdit ? (
        <SelectField label="Tax code" value={tax.data.tax_code_id ?? ""} disabled={save.isPending}
          onChange={(e) => save.mutate(e.target.value || null)}>
          <option value="">Company default{fallback ? ` (${fallback.name}, ${formatRate(fallback.rate)})` : ""}</option>
          {codes.data.filter((c) => c.is_active || c.id === tax.data.tax_code_id).map((c) => (
            <option key={c.id} value={c.id}>{c.name} ({formatRate(c.rate)})</option>
          ))}
        </SelectField>
      ) : (
        <dl className="details"><Detail label="Tax code" value={`${tax.data.effective.name} (${formatRate(tax.data.effective.rate)})`} /></dl>
      ))}
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
    </Card>
  );
}
