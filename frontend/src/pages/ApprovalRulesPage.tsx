import { useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type ApprovalAction, type ApprovalDayType, type ApprovalProcessRules, type Organization,
} from "../lib/api";
import { useApprovalRules, useMembers, useProjectRoles, useRoles } from "../lib/queries";
import { formatDate, formatMoney } from "../lib/format";
import { Badge, Card, Icon, Notice, PageHeader, Spinner } from "../components/ui";
import { SettingsForm } from "../components/SettingsForm";
import { SidePanel } from "../components/SidePanel";
import { ACTION_LABELS } from "./ApprovalsPage";

export const APPROVAL_MODULES = ["Approvals"];

type AmountRange = { above: number | null; upTo: number | null };

/** "above 10,000 up to 50,000"; above is exclusive, up to inclusive. */
function rangeText({ above, upTo }: AmountRange, money: (n: number) => string) {
  if (above === null && upTo === null) return "every amount";
  if (upTo === null) return `above ${money(above!)}`;
  if (above === null) return `up to ${money(upTo)}`;
  return `above ${money(above)} up to ${money(upTo)}`;
}

/** Amounts no step covers; a request for one of them is approved automatically. */
function uncoveredRanges(steps: AmountRange[]): AmountRange[] {
  const gaps: AmountRange[] = [];
  const from = (reach: number) => (reach === -Infinity ? null : reach);
  let reach = -Infinity;  // every amount up to and including reach is covered
  for (const step of [...steps].sort((a, b) => (a.above ?? -Infinity) - (b.above ?? -Infinity))) {
    const lower = step.above ?? -Infinity;
    if (lower > reach) gaps.push({ above: from(reach), upTo: lower });
    reach = Math.max(reach, step.upTo ?? Infinity);
    if (reach === Infinity) return gaps;
  }
  gaps.push({ above: from(reach), upTo: null });
  return gaps;
}

function GapNotice({ steps, money }: { steps: AmountRange[]; money: (n: number) => string }) {
  const gaps = uncoveredRanges(steps);
  if (!gaps.length) return null;
  return (
    <Notice tone="info">
      No step covers amounts {gaps.map((gap) => rangeText(gap, money)).join(", ")}. Requests for those amounts are approved
      automatically.
    </Notice>
  );
}

/** Task 3.7: who approves each process, in order, from what amount and with
 *  which actions. */
export function ApprovalRulesPage({ organization, token, canViewMembers }: {
  organization: Organization; token: string; canViewMembers: boolean;
}) {
  return (
    <>
      <PageHeader title="Approval rules"
        description="Who approves each kind of request, in order. Requests already under way keep the steps they started with." />
      <div className="stack-lg">
        <ApprovalRulesList organization={organization} token={token} canViewMembers={canViewMembers} />
        <SettingsForm organizationId={organization.id} token={token} modules={APPROVAL_MODULES} />
      </div>
    </>
  );
}

/** Each process's chain. With projectId, the project's: its own steps where it
 *  has them, else the organization's, which editing turns into the project's own. */
export function ApprovalRulesList({ organization, token, canViewMembers, projectId }: {
  organization: Organization; token: string; canViewMembers: boolean; projectId?: string;
}) {
  const queryClient = useQueryClient();
  const rules = useApprovalRules(token, organization.id, projectId);
  const [editing, setEditing] = useState<string | null>(null);
  const process = rules.data?.find((p) => p.key === editing) ?? null;
  const money = (amount: number) => formatMoney(amount, organization.currency);
  const useCompanyRules = useMutation({
    mutationFn: async (key: string) => {
      await api.delete(`/approvals/rules/${key}`, { headers: authHeaders(token), params: { project_id: projectId } });
    },
    onSuccess: () => queryClient.invalidateQueries({ queryKey: ["approval-rules", organization.id] }),
  });

  return (
    <>
      {rules.isLoading && <div className="inline-loading"><Spinner />Loading rules…</div>}
      {rules.isError && <Notice>{getApiError(rules.error)}</Notice>}
      {useCompanyRules.isError && <Notice>{getApiError(useCompanyRules.error)}</Notice>}
      {rules.data?.map((p) => (
          <Card key={p.key} description={p.description}
            title={<>{p.label}{projectId && (
              <> <Badge tone={p.source === "project" ? "primary" : "neutral"}>
                {p.source === "project" ? "This project's steps" : "Company rules"}
              </Badge></>
            )}</>}
            actions={p.can_edit && (
              <>
                {projectId && p.source === "project" && (
                  <button type="button" className="btn btn-ghost" disabled={useCompanyRules.isPending}
                    onClick={() => useCompanyRules.mutate(p.key)}>Use company rules</button>
                )}
                <button type="button" className="btn btn-secondary" onClick={() => setEditing(p.key)}>
                  {projectId && p.source !== "project" ? "Set steps for this project" : "Edit steps"}
                </button>
              </>
            )}
            footer={p.updated_by && (
              <span className="card-footer-status cell-meta">Last changed by {p.updated_by} on {formatDate(p.updated_at!)}</span>
            )}>
            <ol className="rule-steps">
              {p.steps.map((step) => (
                <li key={step.position} className="rule-step">
                  <span className="rule-step-number">{step.position}</span>
                  <div className="rule-step-text">
                    <span className="cell-title">
                      {step.name}
                      {step.approver_inactive && <Badge>No longer a member</Badge>}
                    </span>
                    <span className="cell-meta">
                      {step.approver_label}
                      {step.approvals_needed !== 1 && ` · ${neededText(step.approvals_needed)}`}
                      {p.has_amount && ` · ${rangeText({ above: step.applies_above, upTo: step.applies_up_to }, money)}`}
                      {step.due_days !== null && ` · within ${dueText(step.due_days, step.due_day_type!)}`}
                      {step.allowed_actions.length > 0 && ` · can also ${step.allowed_actions.map((a) => ACTION_LABELS[a].toLowerCase()).join(", ")}`}
                    </span>
                  </div>
                </li>
              ))}
            </ol>
            {p.has_amount && <GapNotice steps={p.steps.map((s) => ({ above: s.applies_above, upTo: s.applies_up_to }))} money={money} />}
          </Card>
      ))}

      <ChainEditor key={editing ?? "closed"} process={process} organization={organization} token={token}
        canViewMembers={canViewMembers} projectId={projectId} onClose={() => setEditing(null)} />
    </>
  );
}

type DraftStep = {
  id: number;
  name: string;
  /** "role:<key>", "project_role:<id>" or "user:<id>" */
  approver: string;
  appliesAbove: string;
  appliesUpTo: string;
  /** Days to complete; "" = no time limit. */
  dueDays: string;
  dueType: ApprovalDayType;
  actions: ApprovalAction[];
  /** Approvals needed: "1" to "10", or "0" for everyone who holds the role. */
  needed: string;
};

function neededText(needed: number) {
  return needed === 0 ? "everyone with the role approves" : `${needed} approvals needed`;
}

function dueText(days: number, type: ApprovalDayType) {
  return `${days} ${type} day${days === 1 ? "" : "s"}`;
}

let nextDraftId = 1;

function ChainEditor({ process, organization, token, canViewMembers, projectId, onClose }: {
  process: ApprovalProcessRules | null; organization: Organization; token: string; canViewMembers: boolean;
  projectId?: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const roles = useRoles(token, organization.id, !!process).data ?? [];
  const projectRoles = useProjectRoles(token, organization.id, !!process).data ?? [];
  const members = useMembers(token, organization.id, !!process && canViewMembers).data ?? [];
  const [steps, setSteps] = useState<DraftStep[]>(() => (process?.steps ?? []).map((s) => ({
    id: nextDraftId++, name: s.name,
    approver: s.approver_role ? `role:${s.approver_role}`
      : s.approver_project_role_id ? `project_role:${s.approver_project_role_id}` : `user:${s.approver_user_id}`,
    appliesAbove: s.applies_above === null ? "" : String(s.applies_above),
    appliesUpTo: s.applies_up_to === null ? "" : String(s.applies_up_to),
    dueDays: s.due_days === null ? "" : String(s.due_days),
    dueType: s.due_day_type ?? "business",
    actions: s.allowed_actions,
    needed: String(s.approvals_needed ?? 1),
  })));

  const save = useMutation({
    mutationFn: async () => (await api.put(`/approvals/rules/${process!.key}`, {
      project_id: projectId ?? null,
      steps: steps.map((s) => ({
        name: s.name.trim(),
        approver_role: s.approver.startsWith("role:") ? s.approver.slice(5) : null,
        approver_user_id: s.approver.startsWith("user:") ? s.approver.slice(5) : null,
        approver_project_role_id: s.approver.startsWith("project_role:") ? s.approver.slice(13) : null,
        applies_above: s.appliesAbove === "" ? null : Number(s.appliesAbove),
        applies_up_to: s.appliesUpTo === "" ? null : Number(s.appliesUpTo),
        due_days: s.dueDays === "" ? null : Number(s.dueDays),
        due_day_type: s.dueDays === "" ? null : s.dueType,
        allowed_actions: s.actions,
        approvals_needed: s.approver.startsWith("user:") ? 1 : Number(s.needed),
      })),
    }, { headers: authHeaders(token) })).data,
    onSuccess: () => {
      queryClient.invalidateQueries({ queryKey: ["approval-rules", organization.id] });
      onClose();
    },
  });

  const update = (id: number, change: Partial<DraftStep>) => setSteps(steps.map((s) => (s.id === id ? { ...s, ...change } : s)));
  const move = (index: number, by: number) => {
    const next = [...steps];
    [next[index], next[index + by]] = [next[index + by], next[index]];
    setSteps(next);
  };
  const add = () => setSteps([...steps, {
    id: nextDraftId++, name: "", approver: "role:admin", appliesAbove: "", appliesUpTo: "", dueDays: "", dueType: "business", actions: process?.actions ?? [], needed: "1",
  }]);

  // A named approver who has left still shows, so the rule can be seen and changed.
  const knownUsers = new Set(members.map((m) => `user:${m.user_id}`));
  const strayApprovers = steps.filter((s) => s.approver.startsWith("user:") && !knownUsers.has(s.approver));

  return (
    <SidePanel wide open={!!process} onOpenChange={(next) => { if (!next) onClose(); }}
      title={process ? `${process.label} approval steps` : ""}
      description={projectId
        ? "These steps apply to this project's requests only. Approve and reject are always available."
        : "Steps run in order. Approve and reject are always available; choose which other actions each step offers."}
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={save.isPending}>Cancel</button>
          <button type="submit" form="chain-form" className="btn btn-primary" disabled={save.isPending || !steps.length}>
            {save.isPending ? <><Spinner />Saving…</> : "Save steps"}
          </button>
        </>
      )}>
      {process && (
        <form id="chain-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
          <fieldset className="stack" disabled={save.isPending}>
            {steps.map((step, index) => (
              <div className="chain-step" key={step.id}>
                <div className="chain-step-head">
                  <span className="rule-step-number">{index + 1}</span>
                  <input className="input" aria-label={`Step ${index + 1} name`} placeholder="Step name, e.g. Finance review"
                    value={step.name} maxLength={80} required onChange={(e) => update(step.id, { name: e.target.value })} />
                  <button type="button" className="icon-btn" aria-label="Move up" title="Move up" disabled={index === 0}
                    onClick={() => move(index, -1)}><span aria-hidden="true">↑</span></button>
                  <button type="button" className="icon-btn" aria-label="Move down" title="Move down" disabled={index === steps.length - 1}
                    onClick={() => move(index, 1)}><span aria-hidden="true">↓</span></button>
                  <button type="button" className="icon-btn" aria-label="Remove step" title="Remove step" disabled={steps.length === 1}
                    onClick={() => setSteps(steps.filter((s) => s.id !== step.id))}><Icon name="x" size={14} /></button>
                </div>
                <div className="chain-step-fields">
                  <label className="field">
                    <span className="field-label">Approved by</span>
                    <select className="input select" value={step.approver} onChange={(e) => update(step.id, { approver: e.target.value })}>
                      <optgroup label="Anyone with the role">
                        {roles.map((r) => <option key={r.key} value={`role:${r.key}`}>{r.name}</option>)}
                      </optgroup>
                      {projectRoles.length > 0 && (
                        <optgroup label="Project role (on the request's project)">
                          {projectRoles.filter((r) => r.is_active || step.approver === `project_role:${r.id}`).map((r) => (
                            <option key={r.id} value={`project_role:${r.id}`}>{r.name} (this project)</option>
                          ))}
                        </optgroup>
                      )}
                      {(members.length > 0 || strayApprovers.length > 0) && (
                        <optgroup label="A named person">
                          {members.map((m) => <option key={m.user_id} value={`user:${m.user_id}`}>{m.full_name || m.email}</option>)}
                          {strayApprovers.map((s) => (
                            <option key={s.approver} value={s.approver}>
                              {process.steps.find((p) => `user:${p.approver_user_id}` === s.approver)?.approver_label ?? "Current person"}
                            </option>
                          ))}
                        </optgroup>
                      )}
                    </select>
                  </label>
                  <label className="field">
                    <span className="field-label">Approvals needed</span>
                    <select className="input select" value={step.approver.startsWith("user:") ? "1" : step.needed}
                      disabled={step.approver.startsWith("user:")}
                      title={step.approver.startsWith("user:") ? "A step for one person needs one approval" : undefined}
                      onChange={(e) => update(step.id, { needed: e.target.value })}>
                      <option value="1">Any one</option>
                      {[2, 3, 4, 5].map((n) => <option key={n} value={String(n)}>{n} people</option>)}
                      <option value="0">Everyone with the role</option>
                    </select>
                  </label>
                </div>
                <div className="chain-step-fields">
                  <label className="field">
                    <span className="field-label">Days to complete</span>
                    <input className="input" type="number" min="1" max="365" step="1" placeholder="No limit"
                      value={step.dueDays} onChange={(e) => update(step.id, { dueDays: e.target.value })} />
                  </label>
                  <label className="field">
                    <span className="field-label">Counted in</span>
                    <select className="input select" value={step.dueType} disabled={step.dueDays === ""}
                      onChange={(e) => update(step.id, { dueType: e.target.value as ApprovalDayType })}>
                      <option value="business">Business days</option>
                      <option value="calendar">Calendar days</option>
                    </select>
                  </label>
                </div>
                {process.has_amount && (
                  <div className="chain-step-fields">
                    <label className="field">
                      <span className="field-label">Only when the amount is above</span>
                      <input className="input" type="number" min="0" step="0.01" placeholder="No minimum"
                        value={step.appliesAbove} onChange={(e) => update(step.id, { appliesAbove: e.target.value })} />
                    </label>
                    <label className="field">
                      <span className="field-label">And at most</span>
                      <input className="input" type="number" step="0.01" placeholder="No maximum"
                        min={step.appliesAbove === "" ? "0" : String(Number(step.appliesAbove) + 0.01)}
                        value={step.appliesUpTo} onChange={(e) => update(step.id, { appliesUpTo: e.target.value })} />
                    </label>
                  </div>
                )}
                {process.actions.length > 0 && (
                  <div className="chain-step-actions">
                    {process.actions.map((action) => (
                      <label key={action} className="check-inline">
                        <input type="checkbox" checked={step.actions.includes(action)}
                          onChange={(e) => update(step.id, {
                            actions: e.target.checked ? [...step.actions, action] : step.actions.filter((a) => a !== action),
                          })} />
                        {ACTION_LABELS[action]}
                      </label>
                    ))}
                  </div>
                )}
              </div>
            ))}
            {steps.length < 10 && (
              <button type="button" className="btn btn-ghost chain-add" onClick={add}><Icon name="plus" size={16} />Add step</button>
            )}
            {process.has_amount && (
              <GapNotice money={(n) => formatMoney(n, organization.currency)} steps={steps.map((s) => ({
                above: s.appliesAbove === "" ? null : Number(s.appliesAbove),
                upTo: s.appliesUpTo === "" ? null : Number(s.appliesUpTo),
              }))} />
            )}
            {!canViewMembers && <p className="form-note">Naming a person as approver needs the View members permission.</p>}
            {save.isError && <Notice>{getApiError(save.error)}</Notice>}
          </fieldset>
        </form>
      )}
    </SidePanel>
  );
}
