import { useState, type FormEvent } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, getApiError, type BudgetChange, type BudgetLine, type ProjectDetail } from "../lib/api";
import { formatDate } from "../lib/format";
import { Card, EmptyState, Field, Icon, Notice, SelectField, Spinner, StatusChip } from "../components/ui";
import { SidePanel } from "../components/SidePanel";

const STATUS: Record<BudgetChange["status"], { label: string; tone: "grey" | "amber" | "green" | "red" }> = {
  in_review: { label: "In review", tone: "amber" },
  approved: { label: "Approved", tone: "green" },
  rejected: { label: "Rejected", tone: "red" },
  withdrawn: { label: "Withdrawn", tone: "grey" },
};

const lineLabel = (l: BudgetLine) =>
  [`${l.cost_code} ${l.cost_code_name}`, l.phase_name, l.wbs_name, l.cost_type_name].filter(Boolean).join(" · ");

/** Task 7.10: change requests to an approved budget. Approval updates the budget. */
export function ProjectBudgetChanges({ project, organizationId, token, lines, canEdit, money, onChanged }: {
  project: ProjectDetail; organizationId: string; token: string; lines: BudgetLine[]; canEdit: boolean;
  money: (amount: number) => string; onChanged: () => void;
}) {
  const queryClient = useQueryClient();
  const queryKey = ["budget-changes", organizationId, project.id];
  const query = useQuery({
    queryKey,
    queryFn: async () => (await api.get<BudgetChange[]>(`/projects/${project.id}/budget/changes`, { headers: authHeaders(token) })).data,
  });
  const [open, setOpen] = useState(false);
  const [formKey, setFormKey] = useState(0);
  const refresh = () => { queryClient.invalidateQueries({ queryKey }); onChanged(); };
  const withdraw = useMutation({
    mutationFn: async (runId: string) => {
      await api.post(`/approvals/requests/${runId}/cancel`, { notes: "Withdrawn from the budget" }, { headers: authHeaders(token) });
    },
    onSuccess: refresh,
  });
  const rows = query.data ?? [];

  return (
    <Card flush title="Budget changes" description="Approved changes update the budget. Moving money between lines keeps the project total the same."
      actions={canEdit && (
        <button type="button" className="btn btn-secondary" onClick={() => { setFormKey(formKey + 1); setOpen(true); }}>
          <Icon name="plus" size={16} />Request a change
        </button>
      )}>
      {query.isLoading && <div className="padded inline-loading"><Spinner />Loading…</div>}
      {query.isError && <div className="padded"><Notice>{getApiError(query.error)}</Notice></div>}
      {withdraw.isError && <div className="padded"><Notice>{getApiError(withdraw.error)}</Notice></div>}
      {query.isSuccess && rows.length === 0 && <EmptyState title="No changes yet" description="Changes to the approved budget appear here." />}
      {rows.length > 0 && (
        <div className="table-wrap">
          <table className="table">
            <thead>
              <tr><th>No.</th><th>Change</th><th>From</th><th>To</th><th className="num">Amount</th><th>Status</th><th /></tr>
            </thead>
            <tbody>
              {rows.map((c) => (
                <tr key={c.id}>
                  <td>{c.number}</td>
                  <td>
                    {c.title}
                    <span className="cell-sub">{c.reason}</span>
                    <span className="cell-sub">
                      {c.requested_by_name}, {formatDate(c.created_at)}{c.schedule_days > 0 ? ` · ${c.schedule_days} days on schedule` : ""}
                    </span>
                  </td>
                  <td>{c.from_line?.label ?? "Additional funding"}</td>
                  <td>{c.to_line.label}</td>
                  <td className="num">{money(c.amount)}</td>
                  <td><StatusChip tone={STATUS[c.status].tone}>{STATUS[c.status].label}</StatusChip></td>
                  <td>
                    {c.status === "in_review" && c.mine && c.run_id && (
                      <button type="button" className="btn btn-ghost" disabled={withdraw.isPending} onClick={() => withdraw.mutate(c.run_id!)}>
                        Withdraw
                      </button>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <RequestPanel key={formKey} open={open} project={project} token={token} lines={lines} money={money}
        onClose={() => setOpen(false)} onSaved={refresh} />
    </Card>
  );
}

function RequestPanel({ open, project, token, lines, money, onClose, onSaved }: {
  open: boolean; project: ProjectDetail; token: string; lines: BudgetLine[]; money: (amount: number) => string;
  onClose: () => void; onSaved: () => void;
}) {
  const contingency = lines.filter((l) => l.is_contingency);
  const [title, setTitle] = useState("");
  const [reason, setReason] = useState("");
  const [source, setSource] = useState("site_change");
  const [amount, setAmount] = useState("");
  const [days, setDays] = useState("");
  const [to, setTo] = useState("");
  const [funding, setFunding] = useState(contingency.length > 0 ? "contingency" : "line");
  const [from, setFrom] = useState("");
  const sources = funding === "contingency" ? contingency : lines;
  const needsSource = funding !== "additional";
  const save = useMutation({
    mutationFn: async () => {
      await api.post(`/projects/${project.id}/budget/changes`, {
        title, reason, source, amount: Number(amount), schedule_days: Number(days || 0), funding, to_line_id: to,
        from_line_id: needsSource ? from : null,
      }, { headers: authHeaders(token) });
    },
    onSuccess: () => { onSaved(); onClose(); },
  });
  const ready = title.trim() && reason.trim() && Number(amount) > 0 && to && (!needsSource || from);

  return (
    <SidePanel wide open={open} onOpenChange={(next) => { if (!next) onClose(); }} title="Request a budget change"
      footer={(
        <>
          <span className="grid-spacer" />
          <button type="button" className="btn btn-ghost" onClick={onClose} disabled={save.isPending}>Cancel</button>
          <button type="submit" form="budget-change-form" className="btn btn-primary" disabled={save.isPending || !ready}>
            {save.isPending ? <><Spinner />Submitting…</> : "Submit for approval"}
          </button>
        </>
      )}>
      <form id="budget-change-form" onSubmit={(event: FormEvent) => { event.preventDefault(); save.mutate(); }}>
        <fieldset className="stack" disabled={save.isPending}>
          <Field label="Title" value={title} maxLength={200} onChange={(e) => setTitle(e.target.value)} required />
          <Field label="Reason" value={reason} maxLength={2000} onChange={(e) => setReason(e.target.value)} required />
          <SelectField label="Source of change" value={source} onChange={(e) => setSource(e.target.value)}>
            <option value="site_change">Site change</option>
            <option value="client_instruction">Client instruction</option>
            <option value="variation">Variation</option>
          </SelectField>
          <SelectField label="Add money to" value={to} onChange={(e) => setTo(e.target.value)} required>
            <option value="">Choose a line</option>
            {lines.map((l) => <option key={l.id} value={l.id}>{lineLabel(l)}</option>)}
          </SelectField>
          <Field label="Amount" type="number" inputMode="decimal" min={0.01} step={0.01} value={amount}
            onChange={(e) => setAmount(e.target.value)} required />
          <SelectField label="Where the money comes from" value={funding}
            onChange={(e) => { setFunding(e.target.value); setFrom(""); }}>
            <option value="line">Another budget line</option>
            <option value="contingency" disabled={contingency.length === 0}>Contingency</option>
            <option value="additional">Additional funding</option>
          </SelectField>
          {needsSource && (
            <SelectField label={funding === "contingency" ? "Contingency line" : "Take money from"} value={from}
              onChange={(e) => setFrom(e.target.value)} required>
              <option value="">Choose a line</option>
              {sources.filter((l) => l.id !== to).map((l) => (
                <option key={l.id} value={l.id}>{lineLabel(l)} ({money(l.revised_amount)})</option>
              ))}
            </SelectField>
          )}
          <p className="field-hint">
            {funding === "additional" ? "This raises the project total." : "The project total stays the same."}
            {contingency.length === 0 && " To use contingency, open a line and mark it as contingency first."}
          </p>
          <Field label="Schedule impact in days (optional)" type="number" inputMode="numeric" min={0} step={1} value={days}
            onChange={(e) => setDays(e.target.value)} />
          {save.isError && <Notice>{getApiError(save.error)}</Notice>}
        </fieldset>
      </form>
    </SidePanel>
  );
}
