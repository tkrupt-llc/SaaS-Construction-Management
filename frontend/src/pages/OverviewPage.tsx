import { useEffect, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { api, authHeaders, type MyOpenItems, type Organization, type SetupProgress } from "../lib/api";
import { formatDate, formatMoney } from "../lib/format";
import { useApprovalRequests } from "../lib/queries";
import { PortfolioCard, PortfolioTotals, usePortfolio } from "../components/Dashboard";
import { navigate } from "../lib/route";
import { Card, EmptyState, Icon, PageHeader, StatusChip, type ChipTone } from "../components/ui";
import type { Intent, Section } from "./Workspace";

const day = (iso: string | null) => (iso ? formatDate(`${iso.slice(0, 10)}T12:00:00`) : "—");

type Due = { invoice_id: string; code: string; invoice_number: string; vendor_name: string; project_name: string;
  due_date: string | null; remaining: number; currency: string; overdue: boolean };

/** Approved invoices due within a week, and overdue ones, for those who pay. */
function usePaymentsDue(organization: Organization, token: string, enabled: boolean) {
  const query = useQuery({
    queryKey: ["payments", organization.id],
    enabled,
    queryFn: async () => (await api.get<{ to_pay: Due[] }>("/payments", { headers: authHeaders(token) })).data,
  });
  const week = new Date(Date.now() + 7 * 86400000).toISOString().slice(0, 10);
  return (query.data?.to_pay ?? []).filter((x) => x.overdue || (x.due_date && x.due_date.slice(0, 10) <= week));
}

type Kind = "Decide" | "Answer" | "Pay" | "Check" | "Bids close" | "Renew" | "Late task" | "Sign off" | "Follow up";
type Work = { key: string; kind: Kind; title: string; project: string | null; sub: string; due: string | null;
  amount: string | null; late: string | null; open: () => void };

const TONE: Record<Kind, ChipTone> = {
  Decide: "blue", Answer: "amber", Pay: "green", Check: "red", "Bids close": "blue", Renew: "amber", "Late task": "red", "Sign off": "blue", "Follow up": "amber",
};

function daysLate(due: string, today: string) {
  return Math.round((Date.parse(today) - Date.parse(due.slice(0, 10))) / 86400000);
}

/** Everything waiting on this person in one list, across projects, late first and then by due date
 *  (Procore's My Open Items): requests to decide, questions to answer, invoices to pay, budgets over the
 *  alert level, bids closing, vendor documents to renew and their late tasks. */
function MyOpenItemsCard({ organization, token, canPay, onOpenRequest, onOpenPayments, onOpenVendors }: {
  organization: Organization; token: string; canPay: boolean;
  onOpenRequest: (id: string) => void; onOpenPayments: () => void; onOpenVendors: () => void;
}) {
  const inbox = useApprovalRequests(token, organization.id, "inbox");
  const submitted = useApprovalRequests(token, organization.id, "submitted");
  const due = usePaymentsDue(organization, token, canPay);
  const portfolio = usePortfolio(organization, token);
  const open = useQuery({
    queryKey: ["my-open-items", organization.id],
    queryFn: async () => (await api.get<MyOpenItems>("/my-open-items", { headers: authHeaders(token) })).data,
  });
  const [filter, setFilter] = useState<Kind | "All">("All");
  const today = open.data?.today ?? new Date().toISOString().slice(0, 10);
  const projectName = (id: string | null) => (id ? open.data?.projects[id] ?? null : null);
  const money = (n: number | null) => (n == null ? null : formatMoney(n, organization.currency));
  const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;

  const items: Work[] = [
    ...(inbox.data ?? []).map((r): Work => ({
      key: `a${r.id}`, kind: "Decide", title: r.title, project: projectName(r.project_id),
      sub: `${r.process_label} · from ${r.submitted_by_name}`, due: r.due_on,
      amount: money(r.current_amount ?? r.requested_amount),
      late: r.overdue_days > 0 ? `${plural(r.overdue_days, "day")} late` : null,
      open: () => onOpenRequest(r.id),
    })),
    ...(submitted.data ?? []).filter((r) => r.awaiting_clarification).map((r): Work => ({
      key: `c${r.id}`, kind: "Answer", title: r.title, project: projectName(r.project_id),
      sub: `${r.process_label} · an approver asked a question about your request`, due: null,
      amount: null, late: null, open: () => onOpenRequest(r.id),
    })),
    ...due.map((x): Work => ({
      key: `p${x.invoice_id}`, kind: "Pay", title: x.vendor_name, project: x.project_name,
      sub: `${x.invoice_number} (${x.code})`, due: x.due_date,
      amount: formatMoney(x.remaining, x.currency), late: x.overdue ? "Overdue" : null, open: onOpenPayments,
    })),
    ...(portfolio.data?.projects ?? []).filter((p) => p.over_alert).map((p): Work => ({
      key: `b${p.project_id}`, kind: "Check", title: "Forecast over budget", project: p.project_name,
      sub: `${p.variance_percent}% over; your alert level is ${portfolio.data?.alert_percent}%`, due: null,
      amount: money(p.forecast - p.budget), late: null, open: () => navigate(`/projects/${p.project_id}/budget`),
    })),
    ...(open.data?.items ?? []).map((i): Work => {
      const late = daysLate(i.due, today);
      if (i.kind === "bid") return {
        key: `k${i.id}`, kind: "Bids close", title: i.title, project: i.project_name, sub: i.sub, due: i.due, amount: null,
        late: late > 0 ? "Deadline passed" : null, open: () => navigate(`/projects/${i.project_id}/bids/${i.id}`),
      };
      if (i.kind === "document") return {
        key: `d${i.id}`, kind: "Renew", title: i.title, project: null, sub: i.sub, due: i.due, amount: null,
        late: late > 0 ? "Expired" : null, open: onOpenVendors,
      };
      if (i.kind === "follow_up") return {
        key: `f${i.id}`, kind: "Follow up", title: i.title, project: i.sub, sub: "Opportunity", due: i.due, amount: null,
        late: late > 0 ? `${plural(late, "day")} late` : null, open: () => navigate(`/opportunities/${i.id}`),
      };
      if (i.kind === "milestone") return {
        key: `m${i.id}`, kind: "Sign off", title: i.title, project: i.project_name, sub: `${i.sub} · asked ${day(i.due)}`, due: null,
        amount: i.amount == null ? null : formatMoney(i.amount, i.currency ?? organization.currency),
        late: null, open: () => navigate(`/projects/${i.project_id}/contracts/${i.contract_id}/milestones`),
      };
      return {
        key: `t${i.id}`, kind: "Late task", title: i.title, project: i.project_name, sub: i.sub, due: i.due, amount: null,
        late: `${plural(late, "day")} late`, open: () => navigate(`/projects/${i.project_id}/schedule`),
      };
    }),
  ].sort((a, b) => Number(Boolean(b.late)) - Number(Boolean(a.late))
    || (a.due ?? "9999").localeCompare(b.due ?? "9999"));

  const counts = new Map<Kind, number>();
  items.forEach((w) => counts.set(w.kind, (counts.get(w.kind) ?? 0) + 1));
  const shown = filter === "All" ? items : items.filter((w) => w.kind === filter);
  const loading = inbox.isLoading || submitted.isLoading || open.isLoading;

  return (
    <Card title="My open items" flush
      description={loading ? "Loading…" : items.length ? `${items.length} waiting on you, late first, then by due date.` : undefined}>
      {!loading && items.length === 0
        ? <EmptyState title="Nothing is waiting on you" description="Requests to approve, questions to answer, payments due, bids closing, vendor documents to renew and late tasks show up here." />
        : (
          <>
            {counts.size > 1 && (
              <div className="filter-chips" role="group" aria-label="Show">
                {(["All", ...counts.keys()] as (Kind | "All")[]).map((k) => (
                  <button key={k} type="button" className={`filter-chip${filter === k ? " active" : ""}`}
                    aria-pressed={filter === k} onClick={() => setFilter(k)}>
                    {k} <span>{k === "All" ? items.length : counts.get(k)}</span>
                  </button>
                ))}
              </div>
            )}
            <ul className="team-list">
              {shown.map((w) => (
                <li key={w.key} className="team-row">
                  <div className="person-text">
                    <span className="cell-title">
                      <StatusChip tone={TONE[w.kind]}>{w.kind}</StatusChip>{" "}
                      <button type="button" className="row-link" onClick={w.open}>{w.title}</button>
                      {w.late && <> <StatusChip tone="red">{w.late}</StatusChip></>}
                    </span>
                    <span className="cell-sub">
                      {[w.project, w.sub, w.due && !w.late ? `due ${day(w.due)}` : null].filter(Boolean).join(" · ")}
                    </span>
                  </div>
                  {w.amount && <span className="team-roles">{w.amount}</span>}
                </li>
              ))}
            </ul>
          </>
        )}
    </Card>
  );
}

const SETUP_STEPS: { key: Exclude<keyof SetupProgress, "hidden">; title: string; description: string; action: string; section: Section; newProject?: boolean }[] = [
  { key: "profile", title: "Complete your company profile", description: "Add your legal name, so contracts carry it.", action: "Edit profile", section: "organization" },
  { key: "cost_codes", title: "Check your cost codes", description: "Edit the starter list, or import your own.", action: "Open cost codes", section: "cost_codes" },
  { key: "approvals", title: "Set who approves what", description: "Budgets, contracts, change orders and invoices each have approvers.", action: "Open approval rules", section: "approval_rules" },
  { key: "vendors", title: "Add your vendors", description: "Import a spreadsheet, or add them one by one.", action: "Open vendors", section: "vendors" },
  { key: "team", title: "Invite your team", description: "Bring project managers and admins into the workspace.", action: "Invite", section: "team" },
  { key: "project", title: "Create your first project", description: "Budgets, bids, contracts and payments live inside it.", action: "New project", section: "projects", newProject: true },
];

function useSetupProgress(organizationId: string, token: string) {
  return useQuery({
    queryKey: ["setup", organizationId], staleTime: 0,
    queryFn: async () => (await api.get<SetupProgress>("/organizations/me/setup", { headers: authHeaders(token) })).data,
  }).data;
}

/** On a page that counts as done once looked at: ticks it on the Get started list. */
export function SetupSeen({ step, organizationId, token }: { step: "cost_codes" | "approvals"; organizationId: string; token: string }) {
  const queryClient = useQueryClient();
  const progress = useSetupProgress(organizationId, token);
  const todo = progress !== undefined && !progress.hidden && !progress[step];
  useEffect(() => {
    if (!todo) return;
    api.put(`/organizations/me/setup/${step}`, {}, { headers: authHeaders(token) })
      .then(() => queryClient.invalidateQueries({ queryKey: ["setup", organizationId] }))
      .catch(() => {});   // it stays unticked; nothing the user needs to act on
  }, [todo, step, organizationId, token, queryClient]);
  return null;
}

/** The setup steps still to do; goes once all are done or someone hides it. */
function GetStartedCard({ organization, token, available, onNavigate }: {
  organization: Organization; token: string; available: Section[]; onNavigate: (section: Section, intent?: Intent) => void;
}) {
  const queryClient = useQueryClient();
  const key = ["setup", organization.id];
  const progress = useSetupProgress(organization.id, token);
  const hide = useMutation({
    mutationFn: async () => { await api.patch("/organizations/me", { setup_hidden: true }, { headers: authHeaders(token) }); },
    onSuccess: () => queryClient.invalidateQueries({ queryKey: key }),
  });
  const steps = SETUP_STEPS.filter((step) => available.includes(step.section));
  const done = progress ? steps.filter((step) => progress[step.key]).length : 0;
  if (!progress || progress.hidden || done === steps.length) return null;
  return (
    <Card title="Get started" description={`${done} of ${steps.length} complete`}
      actions={<button type="button" className="btn btn-ghost btn-sm" onClick={() => hide.mutate()} disabled={hide.isPending}>Hide</button>}>
      <ul className="checklist">
        {steps.map((step) => (
          <li key={step.key} className={progress[step.key] ? "done" : ""}>
            <span className="check-circle">{progress[step.key] && <Icon name="check" size={12} />}</span>
            <div className="checklist-text">
              <span className="checklist-title">{step.title}</span>
              <span className="checklist-description">{step.description}</span>
            </div>
            {!progress[step.key] && (
              <button type="button" className="btn btn-secondary btn-sm"
                onClick={() => onNavigate(step.section, step.newProject ? { kind: "new_project" } : undefined)}>{step.action}</button>
            )}
          </li>
        ))}
      </ul>
    </Card>
  );
}

export function OverviewPage({ organization, token, canSetUp, canPay, available, onNavigate, onOpenRequest }: {
  organization: Organization; token: string; canSetUp: boolean; canPay: boolean; onOpenRequest: (id: string) => void;
  /** Sections this user can open; links to others are hidden. */
  available: Section[]; onNavigate: (section: Section, intent?: Intent) => void;
}) {
  return (
    <>
    <PageHeader title="Home" description="What is waiting on you, and how your projects are doing." />
    <div className="stack-lg">
      {canSetUp && <GetStartedCard organization={organization} token={token} available={available} onNavigate={onNavigate} />}
      <PortfolioTotals organization={organization} token={token} />
      <MyOpenItemsCard organization={organization} token={token} canPay={canPay}
        onOpenRequest={onOpenRequest} onOpenPayments={() => onNavigate("payments")} onOpenVendors={() => onNavigate("vendors")} />
      <PortfolioCard organization={organization} token={token} />
    </div>
    </>
  );
}
