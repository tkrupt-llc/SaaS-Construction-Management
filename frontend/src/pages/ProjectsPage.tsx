import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type CompanyType, type Organization, type ProjectDetail, type ProjectFields, type ProjectRow, type ProjectStatus,
} from "../lib/api";
import { useProjectRoles, useProjects, useProjectTypes } from "../lib/queries";
import { formatDate } from "../lib/format";
import { Field, Icon, Notice, PageHeader, SelectField, Spinner, StatusChip, type ChipTone } from "../components/ui";
import { DataGrid, type GridColumn } from "../components/DataGrid";
import { SidePanel } from "../components/SidePanel";
import { ProjectPage } from "./ProjectPage";
import type { Intent } from "./Workspace";
import { useSegment } from "../lib/route";

export const PROJECT_STATUS: Record<ProjectStatus, { label: string; tone: ChipTone }> = {
  planning: { label: "Planning", tone: "grey" },
  active: { label: "Active", tone: "blue" },
  on_hold: { label: "On hold", tone: "amber" },
  completed: { label: "Completed", tone: "green" },
  cancelled: { label: "Cancelled", tone: "red" },
};

export const PROJECT_STATUSES = Object.keys(PROJECT_STATUS) as ProjectStatus[];

/** The descriptive fields as form strings ("" = not set). */
export type ProjectFieldDraft = Record<keyof ProjectFields, string>;

export const EMPTY_FIELDS: ProjectFieldDraft = {
  description: "", address: "", city: "", state: "", zip_code: "", client_name: "",
  general_contractor_name: "", construction_manager_name: "", start_date: "", estimated_end_date: "",
};

export function fieldsOf(project: ProjectFields): ProjectFieldDraft {
  return Object.fromEntries(Object.keys(EMPTY_FIELDS).map((key) => [key, project[key as keyof ProjectFields] ?? ""])) as ProjectFieldDraft;
}

export function fieldsPayload(draft: ProjectFieldDraft): ProjectFields {
  return Object.fromEntries(Object.entries(draft).map(([key, value]) => [key, value.trim() || null])) as ProjectFields;
}

/** The detail fields shared by the new-project panel and the project's Overview tab. */
export function ProjectFieldInputs({ draft, onChange, companyType, saved }: {
  draft: ProjectFieldDraft; onChange: (draft: ProjectFieldDraft) => void; companyType: CompanyType;
  /** The stored values: a field the company's type hides still shows when it has one. */
  saved?: ProjectFieldDraft;
}) {
  const set = (key: keyof ProjectFieldDraft) => (event: { target: { value: string } }) => onChange({ ...draft, [key]: event.target.value });
  return (
    <>
      <div className="form-grid">
        {(companyType !== "developer" || saved?.client_name) && (
          <Field label="Client" value={draft.client_name} onChange={set("client_name")} maxLength={255}
            hint="The owner or developer the project is for." />
        )}
        {(companyType !== "contractor" || saved?.general_contractor_name) && (
          <Field label="General contractor" value={draft.general_contractor_name} onChange={set("general_contractor_name")} maxLength={255}
            hint="Leave blank if it's your company." />
        )}
      </div>
      <Field label="Construction manager" value={draft.construction_manager_name} onChange={set("construction_manager_name")}
        maxLength={255} hint="The firm, if one is engaged; people on the team are added in Team." />
      <div className="form-grid">
        <Field label="Start date" type="date" value={draft.start_date} onChange={set("start_date")} />
        <Field label="Estimated end date" type="date" value={draft.estimated_end_date} onChange={set("estimated_end_date")}
          min={draft.start_date || undefined} />
      </div>
      <Field label="Address" value={draft.address} onChange={set("address")} maxLength={500} />
      <div className="form-grid">
        <Field label="City" value={draft.city} onChange={set("city")} maxLength={100} />
        <Field label="State or region" value={draft.state} onChange={set("state")} maxLength={50} />
        <Field label="ZIP or postal code" value={draft.zip_code} onChange={set("zip_code")} maxLength={20} />
      </div>
      <label className="field">
        <span className="field-label">Description</span>
        <textarea className="input textarea" rows={3} maxLength={5000} value={draft.description} onChange={set("description")} />
      </label>
    </>
  );
}

/** Task 7.1: the projects the user can see (their teams', or all with View all projects). */
export function ProjectsPage({ organization, token, can, intent, onIntentHandled }: {
  organization: Organization; token: string; can: (permission: string) => boolean;
  intent: Intent | null; onIntentHandled: () => void;
}) {
  const [openPart, setOpenId] = useSegment(1);
  const openId = openPart ?? null;
  const [creating, setCreating] = useState(false);
  const [status, setStatus] = useState<ProjectStatus | "">("");
  const [type, setType] = useState("");
  const [archived, setArchived] = useState(false);
  const projects = useProjects(token, organization.id, { status, type, archived });
  const types = useProjectTypes(token, organization.id).data ?? [];
  const canCreate = can("projects.create");

  // Opened from the command bar.
  useEffect(() => {
    if (!intent) return;
    if (intent.kind === "new_project" && canCreate) setCreating(true);
    onIntentHandled();
  }, [intent, onIntentHandled, canCreate]);

  const columns = useMemo<GridColumn<ProjectRow>[]>(() => [
    {
      id: "name", header: "Project", value: (p) => p.name,
      cell: (p) => <button type="button" className="row-link" onClick={() => setOpenId(p.id)}>{p.name}</button>,
    },
    { id: "type", header: "Type", value: (p) => p.type_name ?? "" },
    { id: "phase", header: "Current phase", value: (p) => p.phase_name ?? "" },
    {
      id: "status", header: "Status", value: (p) => PROJECT_STATUS[p.status].label,
      cell: (p) => <StatusChip tone={PROJECT_STATUS[p.status].tone}>{PROJECT_STATUS[p.status].label}</StatusChip>,
    },
    { id: "managers", header: "Managed by", value: (p) => p.managers.join(", ") },
    { id: "start", header: "Start", value: (p) => p.start_date ?? "", cell: (p) => (p.start_date ? formatDate(p.start_date) : "—") },
    {
      id: "end", header: "Estimated end", value: (p) => p.estimated_end_date ?? "",
      cell: (p) => (p.estimated_end_date ? formatDate(p.estimated_end_date) : "—"),
    },
  ], []);

  if (openId) {
    return <ProjectPage key={openId} organization={organization} token={token} projectId={openId} can={can}
      onBack={() => setOpenId(null)} />;
  }

  return (
    <>
      <PageHeader title="Projects"
        description={can("projects.view_all") || can("projects.manage_all")
          ? "Every project in the organization." : "The projects whose team you are on."}
        actions={canCreate && (
          <button type="button" className="btn btn-primary" onClick={() => setCreating(true)}>
            <Icon name="plus" size={16} />New project
          </button>
        )} />
      <DataGrid data={projects.data ?? []} columns={columns} getRowId={(p) => p.id}
        searchPlaceholder="Search projects" itemLabel="projects" exportName="projects"
        loading={projects.isLoading} error={projects.isError ? getApiError(projects.error) : undefined}
        emptyTitle={archived ? "No archived projects" : "No projects yet"}
        emptyDescription={canCreate ? "Create a project to start. You join its team as you create it."
          : "Projects appear here once someone adds you to their team."}
        initialSort={{ id: "name" }}
        filters={(
          <>
            <label className="grid-filter">
              Status
              <select className="input select" value={status} onChange={(e) => setStatus(e.target.value as ProjectStatus | "")}>
                <option value="">All</option>
                {PROJECT_STATUSES.map((s) => <option key={s} value={s}>{PROJECT_STATUS[s].label}</option>)}
              </select>
            </label>
            <label className="grid-filter">
              Type
              <select className="input select" value={type} onChange={(e) => setType(e.target.value)}>
                <option value="">All</option>
                {types.map((t) => <option key={t.id} value={t.id}>{t.name}</option>)}
              </select>
            </label>
            <label className="check-inline">
              <input type="checkbox" checked={archived} onChange={(e) => setArchived(e.target.checked)} />
              Show archived
            </label>
          </>
        )} />

      <NewProjectPanel key={creating ? "open" : "closed"} open={creating} organization={organization} token={token}
        onClose={() => setCreating(false)} onCreated={(id) => { setCreating(false); setOpenId(id); }} />
    </>
  );
}

export function NewProjectPanel({ open, organization, token, onClose, onCreated }: {
  open: boolean; organization: Organization; token: string; onClose: () => void; onCreated: (id: string) => void;
}) {
  const queryClient = useQueryClient();
  const types = (useProjectTypes(token, organization.id, open).data ?? []).filter((t) => t.is_active);
  const roles = (useProjectRoles(token, organization.id, open).data ?? []).filter((r) => r.is_active);
  const [name, setName] = useState("");
  const [typeId, setTypeId] = useState("");
  const [status, setStatus] = useState<ProjectStatus>("planning");
  // "" until chosen: defaults to the Project manager role once the roles load.
  const [myRole, setMyRole] = useState<string | null>(null);
  const [fields, setFields] = useState<ProjectFieldDraft>(EMPTY_FIELDS);
  const chosenType = typeId || types[0]?.id || "";
  const chosenRole = myRole ?? roles.find((r) => r.key === "project_manager")?.id ?? "";
  const type = types.find((t) => t.id === chosenType);

  const create = useMutation({
    mutationFn: async () => (await api.post<ProjectDetail>("/projects", {
      name: name.trim(), project_type_id: chosenType, status, my_project_role_id: chosenRole || null, ...fieldsPayload(fields),
    }, { headers: authHeaders(token) })).data,
    onSuccess: (project) => {
      queryClient.invalidateQueries({ queryKey: ["projects", organization.id] });
      queryClient.setQueryData(["project", organization.id, project.id], project);
      onCreated(project.id);
    },
  });

  return (
    <SidePanel open={open} onOpenChange={(next) => { if (!next) onClose(); }} title="New project"
      description="You join the project's team in the role you choose."
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={create.isPending}>Cancel</button>
          <button type="submit" form="new-project-form" className="btn btn-primary"
            disabled={create.isPending || !name.trim() || !chosenType}>
            {create.isPending ? <><Spinner />Creating…</> : "Create project"}
          </button>
        </>
      )}>
      <form id="new-project-form" onSubmit={(event: FormEvent) => { event.preventDefault(); create.mutate(); }}>
        <fieldset className="stack" disabled={create.isPending}>
          <Field label="Project name" value={name} onChange={(e) => setName(e.target.value)} maxLength={255} required autoFocus
            placeholder="Green Valley Residences" />
          <div className="form-grid">
            <SelectField label="Project type" value={chosenType} onChange={(e) => setTypeId(e.target.value)} required
              hint={type && `Starts with: ${type.phases.map((p) => p.name).join(", ")}`}>
              {types.map((t) => <option key={t.id} value={t.id}>{t.name}</option>)}
            </SelectField>
            <SelectField label="Status" value={status} onChange={(e) => setStatus(e.target.value as ProjectStatus)}>
              {PROJECT_STATUSES.filter((s) => s !== "completed").map((s) => <option key={s} value={s}>{PROJECT_STATUS[s].label}</option>)}
            </SelectField>
          </div>
          <SelectField label="Your role on this project" value={chosenRole} onChange={(e) => setMyRole(e.target.value)}
            hint="A role that manages the project lets you edit it and its team.">
            <option value="">No project role</option>
            {roles.map((r) => <option key={r.id} value={r.id}>{r.name}</option>)}
          </SelectField>
          <ProjectFieldInputs draft={fields} onChange={setFields} companyType={organization.company_type} />
          {create.isError && <Notice>{getApiError(create.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}
