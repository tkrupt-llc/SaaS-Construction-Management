import { useMemo, useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type ProjectDetail, type ProjectSchedule, type ProjectTask } from "../lib/api";
import { formatDate } from "../lib/format";
import { useProjectCostCodes, useProjectWbs } from "../lib/queries";
import { Card, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

type Panel = { id: string | null } | null;

const day = (value: string | null) => (value ? formatDate(`${value}T12:00:00`) : "—");
const slip = (days: number | null) => (days === null ? "—" : days === 0 ? "On time" : days > 0 ? `${days} days late` : `${-days} days early`);

/** Task 7.9: the project's tasks and its schedule baseline. */
export function ProjectScheduleTab({ project, organizationId, token }: {
  project: ProjectDetail; organizationId: string; token: string;
}) {
  const queryClient = useQueryClient();
  const queryKey = ["project-schedule", organizationId, project.id];
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<ProjectSchedule>(`/projects/${project.id}/tasks`, { headers: authHeaders(token) })).data,
  });
  const [panel, setPanel] = useState<Panel>(null);
  const refresh = () => queryClient.invalidateQueries({ queryKey });
  const submit = useMutation({
    mutationFn: async () => { await api.post(`/projects/${project.id}/schedule/submit`, null, { headers: authHeaders(token) }); },
    onSuccess: refresh,
  });
  const groups = useMemo(() => {
    const found = new Map<string, ProjectTask[]>();
    for (const t of query.data?.tasks ?? []) {
      const name = t.phase_name ?? "No phase";
      found.set(name, [...(found.get(name) ?? []), t]);
    }
    return [...found.entries()];
  }, [query.data]);

  if (query.isLoading) return <div className="inline-loading"><Spinner />Loading schedule…</div>;
  if (query.isError || !query.data) return <Notice>{getApiError(query.error)}</Notice>;
  const { tasks, schedule, can_edit: canEdit } = query.data;
  const inReview = schedule.status === "in_review";
  const editable = canEdit && !inReview;
  const missingDates = tasks.some((t) => !t.start_date || !t.end_date);
  const task = panel?.id ? tasks.find((t) => t.id === panel.id) ?? null : null;
  const chip = inReview ? <StatusChip tone="amber">In review</StatusChip>
    : schedule.status === "approved" ? <StatusChip tone="green">Baseline approved</StatusChip>
      : <StatusChip tone="grey">No baseline</StatusChip>;

  return (
    <Card flush title={<span className="cell-title">Schedule {chip}</span>}
      description={inReview ? "Waiting for approval. Tasks can't be changed until a decision is made."
        : schedule.approved_at ? `Baseline approved ${formatDate(schedule.approved_at)}. Later dates are compared with it.`
          : "Add tasks with dates, then submit them as the baseline."}
      actions={editable && (
        <span className="btn-row">
          <button type="button" className="btn btn-secondary" onClick={() => setPanel({ id: null })}>
            <Icon name="plus" size={16} />Add task
          </button>
          <button type="button" className="btn btn-primary" disabled={submit.isPending || tasks.length === 0 || missingDates}
            title={missingDates ? "Every task needs a start and an end date" : undefined} onClick={() => submit.mutate()}>
            {submit.isPending ? <><Spinner />Submitting…</> : "Submit baseline"}
          </button>
        </span>
      )}>
      {submit.isError && <div className="padded"><Notice>{getApiError(submit.error)}</Notice></div>}
      {tasks.length === 0
        ? <EmptyState title="No tasks yet" description="Tasks connect the work to phases, cost codes and the people responsible." />
        : (
          <div className="table-wrap">
            <table className="table">
              <thead>
                <tr><th>Task</th><th>Responsible</th><th>Start</th><th>End</th><th>Baseline end</th><th>Slip</th></tr>
              </thead>
              <tbody>
                {groups.map(([name, rows]) => (
                  <GroupRows key={name} name={name} rows={rows} editable={editable} open={(id) => setPanel({ id })} />
                ))}
              </tbody>
            </table>
          </div>
        )}
      <TaskPanel key={panel ? panel.id ?? "new" : "closed"} open={!!panel} task={task} project={project} organizationId={organizationId}
        token={token} onClose={() => setPanel(null)} onSaved={refresh} />
    </Card>
  );
}

function GroupRows({ name, rows, editable, open }: { name: string; rows: ProjectTask[]; editable: boolean; open: (id: string) => void }) {
  return (
    <>
      <tr className="budget-group"><td colSpan={6}>{name}</td></tr>
      {rows.map((t) => {
        const detail = [t.cost_code && `${t.cost_code} ${t.cost_code_name}`, t.wbs_name].filter(Boolean).join(" · ");
        return (
          <tr key={t.id}>
            <td className="budget-line">
              {editable ? <button type="button" className="row-link" onClick={() => open(t.id)}>{t.name}</button> : t.name}
              {detail && <span className="cell-sub">{detail}</span>}
            </td>
            <td>{t.responsible_name ?? "—"}</td>
            <td>{day(t.start_date)}</td>
            <td>{day(t.end_date)}</td>
            <td>{day(t.baseline_end)}</td>
            <td className={t.slip_days !== null && t.slip_days > 0 ? "num-negative" : undefined}>{slip(t.slip_days)}</td>
          </tr>
        );
      })}
    </>
  );
}

function TaskPanel({ open, task, project, organizationId, token, onClose, onSaved }: {
  open: boolean; task: ProjectTask | null; project: ProjectDetail; organizationId: string; token: string; onClose: () => void; onSaved: () => void;
}) {
  const wbs = useProjectWbs(token, organizationId, project.id);
  const codes = useProjectCostCodes(token, organizationId, project.id);
  const [name, setName] = useState(task?.name ?? "");
  const [description, setDescription] = useState(task?.description ?? "");
  const [phase, setPhase] = useState(task?.phase_id ?? "");
  const [wbsItem, setWbsItem] = useState(task?.wbs_item_id ?? "");
  const [code, setCode] = useState(task?.cost_code_id ?? "");
  const [person, setPerson] = useState(task?.responsible_user_id ?? "");
  const [start, setStart] = useState(task?.start_date ?? "");
  const [end, setEnd] = useState(task?.end_date ?? "");
  const done = () => { onSaved(); onClose(); };
  const save = useMutation({
    mutationFn: async () => {
      const body = {
        name, description, phase_id: phase || null, wbs_item_id: wbsItem || null, cost_code_id: code || null,
        responsible_user_id: person || null, start_date: start || null, end_date: end || null,
      };
      if (task) await api.patch(`/projects/${project.id}/tasks/${task.id}`, body, { headers: authHeaders(token) });
      else await api.post(`/projects/${project.id}/tasks`, body, { headers: authHeaders(token) });
    },
    onSuccess: done,
  });
  const remove = useMutation({
    mutationFn: async () => { await api.delete(`/projects/${project.id}/tasks/${task!.id}`, { headers: authHeaders(token) }); },
    onSuccess: done,
  });
  const busy = save.isPending || remove.isPending;

  return (
    <SidePanel wide open={open} onOpenChange={(next) => { if (!next) onClose(); }} title={task ? "Edit task" : "Add task"}
      footer={(
        <>
          {task && (
            <button type="button" className="btn btn-danger-ghost" disabled={busy} onClick={() => remove.mutate()}>
              {remove.isPending ? "Removing…" : "Remove task"}
            </button>
          )}
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={busy}>Cancel</button>
          <button type="submit" form="task-form" className="btn btn-primary" disabled={busy || !name.trim()}>
            {save.isPending ? <><Spinner />Saving…</> : "Save task"}
          </button>
        </>
      )}>
      <form id="task-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={busy}>
          <Field label="Task name" value={name} maxLength={255} onChange={(e) => setName(e.target.value)} required />
          <Field label="Description (optional)" value={description} maxLength={2000} onChange={(e) => setDescription(e.target.value)} />
          <div className="form-grid">
            <Field label="Start date" type="date" value={start} onChange={(e) => setStart(e.target.value)} />
            <Field label="End date" type="date" value={end} min={start || undefined} onChange={(e) => setEnd(e.target.value)} />
          </div>
          <SelectField label="Responsible (optional)" value={person} onChange={(e) => setPerson(e.target.value)}>
            <option value="">None</option>
            {project.team.map((m) => <option key={m.user_id} value={m.user_id}>{m.name || m.email}</option>)}
          </SelectField>
          <SelectField label="Phase (optional)" value={phase} onChange={(e) => setPhase(e.target.value)}>
            <option value="">None</option>
            {project.phases.map((p) => <option key={p.id} value={p.id}>{p.name}</option>)}
          </SelectField>
          <SelectField label="Work breakdown (optional)" value={wbsItem} onChange={(e) => setWbsItem(e.target.value)}>
            <option value="">None</option>
            {(wbs.data ?? []).filter((w) => w.is_active || w.id === wbsItem).map((w) => (
              <option key={w.id} value={w.id}>{"  ".repeat(w.level - 1)}{w.name}</option>
            ))}
          </SelectField>
          <SelectField label="Cost code (optional)" value={code} onChange={(e) => setCode(e.target.value)}>
            <option value="">None</option>
            {(codes.data ?? []).filter((c) => (c.is_active && !c.hidden) || c.id === code).map((c) => (
              <option key={c.id} value={c.id}>{c.code} {c.name}</option>
            ))}
          </SelectField>
          {task?.baseline_end && <p className="field-hint">Baseline: {day(task.baseline_start)} to {day(task.baseline_end)}.</p>}
          {(save.error ?? remove.error) && <Notice>{getApiError(save.error ?? remove.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}
