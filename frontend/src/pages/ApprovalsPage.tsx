import { useEffect, useMemo, useState, type FormEvent } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import {
  api, authHeaders, getApiError, type ApprovalAction, type ApprovalDecision, type ApprovalRequest,
  type ApprovalRequestRow, type ApprovalStatus, type Organization,
} from "../lib/api";
import { useApprovalRequest, useApprovalRequests, useMembers } from "../lib/queries";
import { formatDate, formatDateTime, formatMoney } from "../lib/format";
import { Notice, PageHeader, Spinner, StatusChip, type ChipTone } from "../components/ui";
import { DataGrid, type GridColumn } from "../components/DataGrid";
import { SidePanel } from "../components/SidePanel";
import { ApprovalSubject } from "./ApprovalSubject";
import type { Intent } from "./Workspace";
import { useSegment } from "../lib/route";

/** What each optional action is called on buttons and in the rules. */
export const ACTION_LABELS: Record<ApprovalAction, string> = {
  partial_approved: "Approve part",
  amount_adjusted: "Adjust amount",
  clarification_requested: "Request clarification",
  on_hold: "Put on hold",
};

const HISTORY_LABELS: Record<string, string> = {
  submitted: "Submitted", auto_approved: "Approved automatically", approved: "Approved",
  partial_approved: "Approved in part", amount_adjusted: "Adjusted the amount and approved", rejected: "Rejected",
  revision_requested: "Sent back for revision", clarification_requested: "Requested clarification",
  clarification_answered: "Answered", on_hold: "Put on hold", hold_released: "Released the hold", cancelled: "Withdrew",
  reassigned: "Reassigned",
};

const STATUS: Record<ApprovalStatus, { tone: ChipTone; label: string }> = {
  pending: { tone: "blue", label: "In review" },
  on_hold: { tone: "amber", label: "On hold" },
  approved: { tone: "green", label: "Approved" },
  rejected: { tone: "red", label: "Rejected" },
  revision_requested: { tone: "amber", label: "Revision requested" },
  cancelled: { tone: "grey", label: "Withdrawn" },
};

function RequestStatus({ request }: { request: Pick<ApprovalRequestRow, "status" | "awaiting_clarification"> }) {
  if (request.status === "pending" && request.awaiting_clarification) return <StatusChip tone="amber">Clarification requested</StatusChip>;
  const status = STATUS[request.status];
  return <StatusChip tone={status.tone}>{status.label}</StatusChip>;
}

/** The current step's time limit: paused, overdue or due on a date. */
function DueChip({ request }: { request: Pick<ApprovalRequestRow, "status" | "due_on" | "overdue_days" | "paused"> }) {
  if ((request.status !== "pending" && request.status !== "on_hold") || !request.due_on) return null;
  if (request.paused) return <StatusChip tone="grey">Paused</StatusChip>;
  if (request.overdue_days > 0) {
    return <StatusChip tone="red">Overdue {request.overdue_days} day{request.overdue_days === 1 ? "" : "s"}</StatusChip>;
  }
  return <StatusChip tone="blue">Due {formatDate(request.due_on)}</StatusChip>;
}

type List = "inbox" | "submitted" | "open" | "finished";
const LISTS: { id: List; label: string; manage?: boolean }[] = [
  { id: "inbox", label: "Waiting on me" },
  { id: "submitted", label: "Submitted by me" },
  { id: "open", label: "All under way", manage: true },
  { id: "finished", label: "All finished", manage: true },
];

/** Task 3.7: each person's approval inbox. Requests arrive from the modules
 *  (awards, change orders, invoices…) as they are built. */
export function ApprovalsPage({ organization, token, canManage, intent, onIntentHandled }: {
  organization: Organization; token: string; canManage: boolean; intent: Intent | null; onIntentHandled: () => void;
}) {
  const [list, setList] = useState<List>("inbox");
  const [openPart, setOpenId] = useSegment(1);
  const openId = openPart ?? null;
  // Opened from a notification: show that request.
  useEffect(() => {
    if (intent?.kind !== "request") return;
    setOpenId(intent.id);
    onIntentHandled();
  }, [intent, onIntentHandled]);
  const requests = useApprovalRequests(token, organization.id, list, list === "inbox" || list === "submitted" || canManage);

  const columns = useMemo<GridColumn<ApprovalRequestRow>[]>(() => {
    const money = (amount: number | null) => formatMoney(amount, organization.currency);
    return [
    {
      id: "title", header: "Request", value: (r) => r.title,
      cell: (r) => (
        <div className="person-text">
          <button type="button" className="row-link" onClick={() => setOpenId(r.id)}>{r.title}</button>
          <span className="cell-meta">{r.process_label}</span>
        </div>
      ),
    },
    { id: "status", header: "Status", value: (r) => STATUS[r.status].label, cell: (r) => <RequestStatus request={r} /> },
    {
      id: "due", header: "Due", value: (r) => r.due_on ?? "", exportValue: (r) => r.due_on ?? "",
      cell: (r) => <DueChip request={r} />,
    },
    {
      id: "step", header: "Waiting on", value: (r) => r.current_step ?? "",
      cell: (r) => r.current_step
        ? <div className="person-text"><span>{r.current_step}</span><span className="cell-meta">{r.current_approver}</span></div>
        : <span className="cell-meta">—</span>,
    },
    { id: "amount", header: "Amount", value: (r) => r.current_amount, cell: (r) => money(r.current_amount), align: "right" },
    { id: "submitted_by", header: "Submitted by", value: (r) => r.submitted_by_name },
    {
      id: "submitted_at", header: "Submitted", value: (r) => r.submitted_at, exportValue: (r) => r.submitted_at,
      cell: (r) => formatDate(r.submitted_at),
    },
    ];
  }, [organization.currency]);

  return (
    <>
      <PageHeader title="Approvals" description="Requests waiting on your decision, and the ones you have submitted." />
      <div className="tabs" role="tablist" aria-label="Approval lists">
        {LISTS.filter((l) => !l.manage || canManage).map((l) => (
          <button key={l.id} type="button" role="tab" aria-selected={list === l.id}
            className={`tab${list === l.id ? " active" : ""}`} onClick={() => setList(l.id)}>{l.label}</button>
        ))}
      </div>
      <DataGrid key={list} data={requests.data ?? []} columns={columns} getRowId={(r) => r.id}
        searchPlaceholder="Search requests" itemLabel="requests" exportName={`approvals-${list}`}
        loading={requests.isLoading} error={requests.isError ? getApiError(requests.error) : undefined}
        emptyTitle={list === "inbox" ? "Nothing is waiting on you" : "No requests yet"}
        emptyDescription="Awards, change orders, invoices and other requests appear here as those modules are added."
        selectedId={openId} initialSort={{ id: "submitted_at", desc: list !== "inbox" }} />

      <RequestPanel key={openId ?? "closed"} id={openId} organization={organization} token={token}
        onClose={() => setOpenId(null)} />
    </>
  );
}

const NEEDS_REASON: ApprovalDecision[] = ["rejected", "clarification_requested"];
const NEEDS_AMOUNT: ApprovalDecision[] = ["partial_approved", "amount_adjusted"];
/** Hidden while approving is blocked (clarification requested, or one approval per person). */
const APPROVING: ApprovalDecision[] = ["approved", "partial_approved", "amount_adjusted", "clarification_requested"];

function RequestPanel({ id, organization, token, onClose }: {
  id: string | null; organization: Organization; token: string; onClose: () => void;
}) {
  const queryClient = useQueryClient();
  const query = useApprovalRequest(token, organization.id, id);
  const request = query.data;
  const money = (amount: number | null) => formatMoney(amount, organization.currency);

  const refresh = (updated: ApprovalRequest) => {
    queryClient.setQueryData(["approval", organization.id, id], updated);
    queryClient.invalidateQueries({ queryKey: ["approvals", organization.id] });
  };

  return (
    <SidePanel open={!!id} wide onOpenChange={(next) => { if (!next) onClose(); }}
      title={request?.title ?? "Request"}
      description={request ? `${request.process_label} · submitted by ${request.submitted_by_name} on ${formatDate(request.submitted_at)}` : undefined}>
      {query.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {query.isError && <Notice>{getApiError(query.error)}</Notice>}
      {request && (
        <div className="stack">
          <div className="request-summary">
            <RequestStatus request={request} />
            <DueChip request={request} />
            {request.has_amount && (
              <span className="request-amount">
                {money(request.current_amount)}
                {request.current_amount !== request.requested_amount && (
                  <span className="cell-meta"> of {money(request.requested_amount)} requested</span>
                )}
              </span>
            )}
          </div>

          <ApprovalSubject subject={request.subject} currency={organization.currency} token={token} runId={request.id}
            canOpenOpportunity={organization.membership.permissions.some((p) => p === "opportunities.manage" || p === "opportunities.view_all")} />

          <ol className="approval-steps">
            {request.steps.map((step) => (
              <li key={step.position} className={`approval-step ${step.status}`}>
                <span className="approval-step-dot" aria-hidden="true" />
                <div className="approval-step-text">
                  <span className="cell-title">{step.name}</span>
                  <span className="cell-meta">
                    {step.status === "approved"
                      ? `Approved by ${step.approved_by_names.length > 1 ? step.approved_by_names.join(", ") : step.decided_by_name ?? "—"}${request.has_amount ? ` · ${money(step.approved_amount)}` : ""}`
                      : step.status === "current" && (request.status === "pending" || request.status === "on_hold")
                        ? step.approvals_needed > 1
                          ? `${step.approvals_given} of ${step.approvals_needed} approvals from ${step.approver_label}${step.approved_by_names.length ? ` · approved by ${step.approved_by_names.join(", ")}` : ""}`
                          : `Waiting on ${step.approver_label}`
                        : step.approver_label}
                  </span>
                </div>
              </li>
            ))}
          </ol>

          {/* Keyed on the state, so the choices reset after a hold or a step change. */}
          {request.can_decide && <DecisionForm key={`${request.status}-${request.current_position}`} request={request}
            token={token} money={money} onDone={refresh} />}
          {request.can_answer && <AnswerForm request={request} token={token} onDone={refresh} />}

          <div>
            <h3 className="panel-section-title">History</h3>
            <ul className="approval-history">
              {request.history.map((entry) => (
                <li key={entry.id}>
                  <div className="approval-history-head">
                    <span className="cell-title">{HISTORY_LABELS[entry.action] ?? entry.action}</span>
                    {entry.amount !== null && request.has_amount && <span>{money(entry.amount)}</span>}
                  </div>
                  <span className="cell-meta">
                    {entry.actor_name ?? "System"}
                    {entry.on_behalf_of_name && `, on behalf of ${entry.on_behalf_of_name}`}
                    {" · "}{formatDateTime(entry.created_at)}
                  </span>
                  {entry.assigned_to_name && <span className="cell-meta">Reassigned to {entry.assigned_to_name}</span>}
                  {entry.notes && <p className="approval-note">{entry.notes}</p>}
                </li>
              ))}
            </ul>
          </div>

          {request.can_reassign && <ReassignForm key={request.current_position} request={request}
            organization={organization} token={token} onDone={refresh} />}
          {request.can_cancel && <CancelButton request={request} token={token} onDone={refresh} />}
        </div>
      )}
    </SidePanel>
  );
}

function DecisionForm({ request, token, money, onDone }: {
  request: ApprovalRequest; token: string; money: (amount: number | null) => string; onDone: (r: ApprovalRequest) => void;
}) {
  const onHold = request.status === "on_hold";
  const allowed = request.allowed_actions;
  // On hold, only releasing it, ending it or requesting clarification is possible.
  const offered: { value: ApprovalDecision; label: string }[] = onHold
    ? [
        { value: "hold_released", label: "Release the hold" },
        { value: "rejected", label: "Reject" },
        ...allowed.filter((a) => a === "clarification_requested")
          .map((a) => ({ value: a, label: ACTION_LABELS[a] })),
      ]
    : [
        { value: "approved", label: "Approve" },
        ...allowed.map((a) => ({ value: a as ApprovalDecision, label: ACTION_LABELS[a] })),
        { value: "rejected", label: "Reject" },
      ];
  const choices = offered.filter((choice) => !request.approve_blocked || !APPROVING.includes(choice.value));
  const [action, setAction] = useState<ApprovalDecision>(choices[0].value);
  const [amount, setAmount] = useState("");
  const [notes, setNotes] = useState("");
  const needsReason = NEEDS_REASON.includes(action);
  const needsAmount = NEEDS_AMOUNT.includes(action);

  const decide = useMutation({
    mutationFn: async () => (await api.post<ApprovalRequest>(`/approvals/requests/${request.id}/decision`, {
      action, amount: needsAmount ? Number(amount) : null, notes: notes.trim() || null,
    }, { headers: authHeaders(token) })).data,
    onSuccess: (updated) => { setNotes(""); setAmount(""); onDone(updated); },
  });

  return (
    <form className="decision-form" onSubmit={(event: FormEvent) => { event.preventDefault(); decide.mutate(); }}>
      <h3 className="panel-section-title">Your decision</h3>
      <fieldset className="stack" disabled={decide.isPending}>
        {request.approve_blocked && <Notice tone="info">{request.approve_blocked}</Notice>}
        <div className="decision-choices" role="radiogroup" aria-label="Decision">
          {choices.map((choice) => (
            <label key={choice.value} className={`decision-choice${action === choice.value ? " active" : ""}`}>
              <input type="radio" name="decision" value={choice.value} checked={action === choice.value}
                onChange={() => setAction(choice.value)} />
              {choice.label}
            </label>
          ))}
        </div>
        {needsAmount && (
          <label className="field">
            <span className="field-label">Amount</span>
            <input className="input" type="number" min="0.01" step="0.01" required value={amount}
              onChange={(e) => setAmount(e.target.value)}
              placeholder={action === "partial_approved" ? `Less than ${money(request.current_amount)}` : `Up to ${money(request.max_amount)}`} />
          </label>
        )}
        <label className="field">
          <span className="field-label">{needsReason ? "Reason (sent to the submitter)" : "Note (optional)"}</span>
          <textarea className="input textarea" rows={3} maxLength={2000} required={needsReason} value={notes}
            onChange={(e) => setNotes(e.target.value)} />
        </label>
        {decide.isError && <Notice>{getApiError(decide.error)}</Notice>}
        <div className="decision-actions">
          <button type="submit" className={`btn ${action === "rejected" ? "btn-danger" : "btn-primary"}`}>
            {decide.isPending ? <><Spinner />Saving…</> : choices.find((c) => c.value === action)?.label}
          </button>
        </div>
      </fieldset>
    </form>
  );
}

function AnswerForm({ request, token, onDone }: { request: ApprovalRequest; token: string; onDone: (r: ApprovalRequest) => void }) {
  const [notes, setNotes] = useState("");
  const question = [...request.history].reverse().find((h) => h.action === "clarification_requested");
  const answer = useMutation({
    mutationFn: async () => (await api.post<ApprovalRequest>(`/approvals/requests/${request.id}/answer`, { notes },
      { headers: authHeaders(token) })).data,
    onSuccess: (updated) => { setNotes(""); onDone(updated); },
  });
  return (
    <form className="decision-form" onSubmit={(event: FormEvent) => { event.preventDefault(); answer.mutate(); }}>
      <h3 className="panel-section-title">{question?.actor_name ?? "An approver"} requested clarification</h3>
      {question?.notes && <p className="approval-note">{question.notes}</p>}
      <fieldset className="stack" disabled={answer.isPending}>
        <textarea className="input textarea" rows={3} maxLength={2000} required value={notes} aria-label="Your answer"
          onChange={(e) => setNotes(e.target.value)} />
        {answer.isError && <Notice>{getApiError(answer.error)}</Notice>}
        <div className="decision-actions">
          <button type="submit" className="btn btn-primary" disabled={!notes.trim()}>
            {answer.isPending ? <><Spinner />Sending…</> : "Send answer"}
          </button>
        </div>
      </fieldset>
    </form>
  );
}

function CancelButton({ request, token, onDone }: { request: ApprovalRequest; token: string; onDone: (r: ApprovalRequest) => void }) {
  const [confirming, setConfirming] = useState(false);
  const cancel = useMutation({
    mutationFn: async () => (await api.post<ApprovalRequest>(`/approvals/requests/${request.id}/cancel`, {},
      { headers: authHeaders(token) })).data,
    onSuccess: onDone,
  });
  return (
    <div className="decision-actions">
      {cancel.isError && <span className="text-danger">{getApiError(cancel.error)}</span>}
      {confirming
        ? <button type="button" className="btn btn-danger-ghost" disabled={cancel.isPending} onClick={() => cancel.mutate()}>
            {cancel.isPending ? "Withdrawing…" : "Confirm withdraw"}
          </button>
        : <button type="button" className="btn btn-danger-ghost" onClick={() => setConfirming(true)}>Withdraw request</button>}
    </div>
  );
}

/** Those who manage approvals move the current step to another member. */
function ReassignForm({ request, organization, token, onDone }: {
  request: ApprovalRequest; organization: Organization; token: string; onDone: (r: ApprovalRequest) => void;
}) {
  const [open, setOpen] = useState(false);
  const [userId, setUserId] = useState("");
  const [reason, setReason] = useState("");
  const members = useMembers(token, organization.id, open).data ?? [];
  const reassign = useMutation({
    mutationFn: async () => (await api.post<ApprovalRequest>(`/approvals/requests/${request.id}/reassign`,
      { user_id: userId, reason }, { headers: authHeaders(token) })).data,
    onSuccess: (updated) => { setOpen(false); setUserId(""); setReason(""); onDone(updated); },
  });
  if (!open) {
    return (
      <div className="decision-actions">
        <button type="button" className="btn btn-secondary" onClick={() => setOpen(true)}>Reassign</button>
      </div>
    );
  }
  return (
    <form className="decision-form" onSubmit={(event: FormEvent) => { event.preventDefault(); reassign.mutate(); }}>
      <h3 className="panel-section-title">Reassign this step</h3>
      <fieldset className="stack" disabled={reassign.isPending}>
        <label className="field">
          <span className="field-label">Move to</span>
          <select className="input select" required value={userId} onChange={(e) => setUserId(e.target.value)}>
            <option value="" disabled>Choose a member</option>
            {members.filter((m) => m.user_id !== request.submitted_by).map((m) => (
              <option key={m.user_id} value={m.user_id}>{m.full_name || m.email}</option>
            ))}
          </select>
        </label>
        <textarea className="input textarea" rows={2} maxLength={2000} required value={reason}
          aria-label="Reason" placeholder="Why it is moving, e.g. on site all week"
          onChange={(e) => setReason(e.target.value)} />
        {reassign.isError && <Notice>{getApiError(reassign.error)}</Notice>}
        <div className="decision-actions">
          <button type="button" className="btn btn-ghost" onClick={() => setOpen(false)}>Cancel</button>
          <button type="submit" className="btn btn-primary" disabled={!userId || !reason.trim()}>
            {reassign.isPending ? <><Spinner />Reassigning…</> : "Reassign"}
          </button>
        </div>
      </fieldset>
    </form>
  );
}
