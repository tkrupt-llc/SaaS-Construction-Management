import { useState, type DragEvent, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type Organization } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { Card, Field, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";
import { confirmAction } from "../components/Confirm";
import { OPPORTUNITY_STATUS, type DetailData, type ListRow, type OpportunityStatus } from "./OpportunitiesPage";

/** The CRM side of opportunities: the pipeline board, and each deal's next step, contacts and activity. */

export type OpportunityContact = { id: string; name: string; company: string | null; role: string | null; email: string | null; phone: string | null };
export type OpportunityActivity = {
  id: string; kind: "call" | "meeting" | "email" | "site_visit" | "note" | "next_step" | "stage"; body: string | null;
  from_status: OpportunityStatus | null; to_status: OpportunityStatus | null; happened_on: string; created_at: string; by: string | null;
};

const day = (iso: string) => formatDate(`${iso.slice(0, 10)}T12:00:00`);
const today = () => new Date().toLocaleDateString("en-CA");
const STAGES: OpportunityStatus[] = ["new", "under_evaluation", "on_hold", "feasibility_in_progress", "approved", "converted", "rejected"];
const OPEN: OpportunityStatus[] = ["new", "under_evaluation", "on_hold"];

export function NextStepText({ step, on }: { step: string | null; on: string | null }) {
  if (!step || !on) return null;
  const late = on < today();
  return <span className={late ? "text-danger" : undefined}>{step} · {late ? "was due " : ""}{day(on)}</span>;
}

/** One column per stage. Dragging moves a deal; the go / no-go stages run the real decision and conversion. */
export function OpportunityBoard({ rows, organization, token, canManage, onOpen }: {
  rows: ListRow[]; organization: Organization; token: string; canManage: boolean; onOpen: (id: string) => void;
}) {
  const queryClient = useQueryClient();
  const key = ["opportunities", organization.id];
  const [dragging, setDragging] = useState<ListRow | null>(null);
  const [over, setOver] = useState<OpportunityStatus | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const move = useMutation({
    mutationFn: async ({ o, to }: { o: ListRow; to: OpportunityStatus }) => {
      const headers = authHeaders(token);
      if (to === "feasibility_in_progress") await api.post(`/opportunities/${o.id}/go-no-go`, {}, { headers });
      else if (to === "converted") await api.post(`/opportunities/${o.id}/convert`, {}, { headers });
      else await api.patch(`/opportunities/${o.id}`, { status: to }, { headers });
    },
    onMutate: async ({ o, to }) => {
      setProblem(null);
      await queryClient.cancelQueries({ queryKey: key });
      const before = queryClient.getQueryData<ListRow[]>(key);
      queryClient.setQueryData<ListRow[]>(key, (list) => list?.map((x) => (x.id === o.id ? { ...x, status: to } : x)));
      return { before };
    },
    onError: (error, _v, context) => { queryClient.setQueryData(key, context?.before); setProblem(getApiError(error)); },
    onSettled: (_d, _e, { o }) => {
      void queryClient.invalidateQueries({ queryKey: key });
      void queryClient.invalidateQueries({ queryKey: ["opportunity", organization.id, o.id] });
    },
  });
  const drop = async (to: OpportunityStatus) => {
    const o = dragging;
    setOver(null);
    setDragging(null);
    if (!o || o.status === to || move.isPending) return;
    if (o.in_review) return setProblem(`${o.name} is waiting for its go / no-go decision. Withdraw the request in Approvals to move it.`);
    if (o.status === "approved" && to === "converted") {
      if (await confirmAction(`Convert ${o.name} to a project?`, { detail: "Creates the project with its type and phases, and starts a draft budget from the base case.", confirm: "Convert" })) move.mutate({ o, to });
      return;
    }
    if (!OPEN.includes(o.status)) return setProblem(`${o.name} has been decided, so it stays where it is.`);
    if (to === "feasibility_in_progress") {
      if (await confirmAction(`Ask for go / no-go on ${o.name}?`, { detail: "It goes to the approvers and can't be changed while they decide.", confirm: "Send for decision" })) move.mutate({ o, to });
      return;
    }
    if (to === "new") return setProblem("A deal can't go back to New.");
    if (!OPEN.includes(to)) return setProblem(`Drag it to ${OPPORTUNITY_STATUS.feasibility_in_progress.label} to ask for the decision first.`);
    move.mutate({ o, to });
  };
  return (
    <>
      {problem && <Notice>{problem}</Notice>}
      <div className="board">
        {STAGES.map((s) => {
          const deals = rows.filter((o) => o.status === s);
          const value = deals.reduce((sum, o) => sum + Number(o.base?.gross_development_value ?? 0), 0);
          return (
            <section key={s} className={`board-col${over === s ? " over" : ""}`} aria-label={OPPORTUNITY_STATUS[s].label}
              onDragOver={(e: DragEvent) => { if (dragging) { e.preventDefault(); setOver(s); } }}
              onDragLeave={(e: DragEvent) => { if (!e.currentTarget.contains(e.relatedTarget as Node | null)) setOver(null); }}
              onDrop={(e: DragEvent) => { e.preventDefault(); void drop(s); }}>
              <header className="board-head">
                <span><StatusChip tone={OPPORTUNITY_STATUS[s].tone}>{OPPORTUNITY_STATUS[s].label}</StatusChip> {deals.length}</span>
                <span className="cell-sub">{value > 0 ? `${formatMoney(value, organization.currency)} revenue` : "—"}</span>
              </header>
              {deals.map((o) => (
                <article key={o.id} className={`board-card${dragging?.id === o.id ? " dragging" : ""}`} draggable={canManage}
                  onDragStart={(e: DragEvent) => { e.dataTransfer.setData("text/plain", o.id); e.dataTransfer.effectAllowed = "move"; setDragging(o); }}
                  onDragEnd={() => { setDragging(null); setOver(null); }}>
                  <button type="button" className="row-link" onClick={() => onOpen(o.id)}>{o.name}</button>
                  <span className="cell-sub">{o.location ?? o.type_label}</span>
                  {!!o.base?.gross_development_value && <span className="cell-sub">
                    {formatMoney(o.base.gross_development_value, o.currency)}{o.base.margin_pct != null && ` · ${Number(o.base.margin_pct).toFixed(1)}% margin`}</span>}
                  {o.next_step && <span className="cell-sub board-step"><NextStepText step={o.next_step} on={o.next_step_on} /></span>}
                  {o.owner_name && <span className="cell-sub">{o.owner_name}</span>}
                </article>
              ))}
            </section>
          );
        })}
      </div>
    </>
  );
}

const KINDS: Record<OpportunityActivity["kind"], string> = {
  call: "Call", meeting: "Meeting", email: "Email", site_visit: "Site visit", note: "Note", next_step: "Done", stage: "Stage",
};
const label = (s: OpportunityStatus | null) => (s ? OPPORTUNITY_STATUS[s].label : "");

export function OpportunityCrm({ d, token, onSaved }: { d: DetailData; token: string; onSaved: (d: DetailData) => void }) {
  const o = d.opportunity;
  const path = `/opportunities/${o.id}`;
  const headers = authHeaders(token);
  const queryClient = useQueryClient();
  const [panel, setPanel] = useState<"step" | "activity" | "contact" | OpportunityContact | null>(null);
  const saved = (x: DetailData) => {
    onSaved(x);
    setPanel(null);
    void queryClient.invalidateQueries({ queryKey: ["my-open-items"] });
  };
  const run = useMutation({
    mutationFn: async (what: "done" | { remove: string }) => (what === "done"
      ? await api.put<DetailData>(`${path}/next-step`, { done: true }, { headers })
      : await api.delete<DetailData>(`${path}/${what.remove}`, { headers })).data,
    onSuccess: saved,
  });
  const remove = async (title: string, at: string) => { if (await confirmAction(title, { confirm: "Remove", danger: true })) run.mutate({ remove: at }); };
  const contact = panel && typeof panel === "object" ? panel : null;
  return (
    <>
      {run.isError && <Notice>{getApiError(run.error)}</Notice>}
      <Card title="Next step" actions={d.can_edit && (
        <div className="btn-row">
          {o.next_step && <button type="button" className="btn btn-sm btn-primary" disabled={run.isPending} onClick={() => run.mutate("done")}>Mark done</button>}
          <button type="button" className={`btn btn-sm ${o.next_step ? "btn-secondary" : "btn-primary"}`} onClick={() => setPanel("step")}>{o.next_step ? "Change" : "Set next step"}</button>
        </div>)}>
        {o.next_step ? <NextStepText step={o.next_step} on={o.next_step_on} /> : <p className="field-hint">Nothing planned. A next step shows on Home for the owner a week before its date.</p>}
      </Card>
      <Card flush title="Contacts" actions={d.can_edit && <button type="button" className="btn btn-sm btn-secondary" onClick={() => setPanel("contact")}>Add contact</button>}>
        {d.contacts.length === 0 ? <p className="field-hint padded">No contacts yet: the broker, the landowner, the lender.</p> : (
          <ul className="team-list">
            {d.contacts.map((k) => (
              <li key={k.id} className="team-row">
                <div className="person-text">
                  <span className="cell-title">{k.name}</span>
                  <span className="cell-sub">{[k.role, k.company].filter(Boolean).join(" · ")}</span>
                  <span className="cell-sub">
                    {k.email && <a href={`mailto:${k.email}`}>{k.email}</a>}{k.email && k.phone && " · "}{k.phone && <a href={`tel:${k.phone}`}>{k.phone}</a>}
                  </span>
                </div>
                {d.can_edit && <span className="btn-row">
                  <button type="button" className="btn btn-ghost btn-sm" onClick={() => setPanel(k)}>Edit</button>
                  <button type="button" className="btn btn-danger-ghost btn-sm" disabled={run.isPending} onClick={() => void remove(`Remove ${k.name}?`, `contacts/${k.id}`)}>Remove</button>
                </span>}
              </li>
            ))}
          </ul>
        )}
      </Card>
      <Card flush title="Activity" actions={d.can_edit && <button type="button" className="btn btn-sm btn-secondary" onClick={() => setPanel("activity")}>Log activity</button>}>
        {d.activities.length === 0 ? <p className="field-hint padded">Nothing logged yet. Calls, meetings and notes go here; stage changes add themselves.</p> : (
          <ul className="team-list">
            {d.activities.map((a) => (
              <li key={a.id} className="team-row">
                <div className="person-text">
                  <span className={a.kind === "stage" ? "cell-sub" : "pre-line"}>
                    {a.kind === "stage" ? `Moved from ${label(a.from_status)} to ${label(a.to_status)}` : <><strong>{KINDS[a.kind]}:</strong> {a.body}</>}</span>
                  <span className="cell-sub">{[day(a.happened_on), a.by].filter(Boolean).join(" · ")}</span>
                </div>
                {d.can_edit && a.kind !== "stage" && <button type="button" className="btn btn-danger-ghost btn-sm" disabled={run.isPending}
                  onClick={() => void remove("Remove this activity?", `activities/${a.id}`)}>Remove</button>}
              </li>
            ))}
          </ul>
        )}
      </Card>
      <SidePanel open={!!panel} onOpenChange={(v) => !v && setPanel(null)} center
        title={panel === "step" ? "Next step" : panel === "activity" ? "Log activity" : contact ? "Edit contact" : "Add contact"}>
        {panel === "step" && <StepForm d={d} path={path} token={token} onSaved={saved} onCancel={() => setPanel(null)} />}
        {panel === "activity" && <ActivityForm path={path} token={token} onSaved={saved} onCancel={() => setPanel(null)} />}
        {(panel === "contact" || contact) && <ContactForm current={contact} path={path} token={token} onSaved={saved} onCancel={() => setPanel(null)} />}
      </SidePanel>
    </>
  );
}

type FormProps = { path: string; token: string; onSaved: (d: DetailData) => void; onCancel: () => void };

function useSave(onSaved: (d: DetailData) => void, send: () => Promise<{ data: DetailData }>) {
  return useMutation({ mutationFn: async () => (await send()).data, onSuccess: onSaved });
}

function Buttons({ save, disabled, onCancel }: { save: { isPending: boolean; isError: boolean; error: unknown }; disabled?: boolean; onCancel: () => void }) {
  return (
    <>
      {save.isError && <Notice>{getApiError(save.error)}</Notice>}
      <div className="btn-row">
        <button type="submit" className="btn btn-primary" disabled={save.isPending || disabled}>{save.isPending ? <><Spinner />Saving…</> : "Save"}</button>
        <button type="button" className="btn btn-secondary" onClick={onCancel}>Cancel</button>
      </div>
    </>
  );
}

function StepForm({ d, path, token, onSaved, onCancel }: FormProps & { d: DetailData }) {
  const [step, setStep] = useState(d.opportunity.next_step ?? "");
  const [on, setOn] = useState(d.opportunity.next_step_on ?? "");
  const save = useSave(onSaved, () => api.put<DetailData>(`${path}/next-step`, { next_step: step.trim(), next_step_on: on }, { headers: authHeaders(token) }));
  return (
    <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); save.mutate(); }}>
      <Field label="What" value={step} maxLength={200} required placeholder="Call the broker about price" onChange={(e) => setStep(e.target.value)} />
      <Field label="By" type="date" value={on} required onChange={(e) => setOn(e.target.value)} />
      <Buttons save={save} disabled={!step.trim() || !on} onCancel={onCancel} />
    </form>
  );
}

function ActivityForm({ path, token, onSaved, onCancel }: FormProps) {
  const [f, setF] = useState({ kind: "call", body: "", happened_on: today() });
  const save = useSave(onSaved, () => api.post<DetailData>(`${path}/activities`, f, { headers: authHeaders(token) }));
  return (
    <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); save.mutate(); }}>
      <div className="form-grid">
        <SelectField label="Type" value={f.kind} onChange={(e) => setF({ ...f, kind: e.target.value })}>
          {(["call", "meeting", "email", "site_visit", "note"] as const).map((k) => <option key={k} value={k}>{KINDS[k]}</option>)}
        </SelectField>
        <Field label="Date" type="date" value={f.happened_on} max={today()} required onChange={(e) => setF({ ...f, happened_on: e.target.value })} />
      </div>
      <label className="field">
        <span className="field-label">What happened</span>
        <textarea className="input textarea" rows={4} maxLength={5000} required value={f.body} onChange={(e) => setF({ ...f, body: e.target.value })} />
      </label>
      <Buttons save={save} disabled={!f.body.trim()} onCancel={onCancel} />
    </form>
  );
}

function ContactForm({ current, path, token, onSaved, onCancel }: FormProps & { current: OpportunityContact | null }) {
  const [f, setF] = useState({ name: current?.name ?? "", role: current?.role ?? "", company: current?.company ?? "", email: current?.email ?? "", phone: current?.phone ?? "" });
  const headers = authHeaders(token);
  const save = useSave(onSaved, () => (current
    ? api.put<DetailData>(`${path}/contacts/${current.id}`, f, { headers })
    : api.post<DetailData>(`${path}/contacts`, f, { headers })));
  const put = (k: keyof typeof f) => (e: { target: { value: string } }) => setF({ ...f, [k]: e.target.value });
  return (
    <form className="stack" onSubmit={(e: FormEvent) => { e.preventDefault(); save.mutate(); }}>
      <Field label="Name" value={f.name} maxLength={200} required onChange={put("name")} />
      <div className="form-grid">
        <Field label="Role" value={f.role} maxLength={100} placeholder="Broker, landowner, lender…" onChange={put("role")} />
        <Field label="Company" value={f.company} maxLength={200} onChange={put("company")} />
        <Field label="Email" type="email" value={f.email} maxLength={255} onChange={put("email")} />
        <Field label="Phone" type="tel" value={f.phone} maxLength={50} onChange={put("phone")} />
      </div>
      <Buttons save={save} disabled={!f.name.trim()} onCancel={onCancel} />
    </form>
  );
}
