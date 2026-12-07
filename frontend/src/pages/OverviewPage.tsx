import { useQuery } from "@tanstack/react-query";
import { api, authHeaders, type Organization } from "../lib/api";
import { MONTHS, formatDate, formatMoney } from "../lib/format";
import { useApprovalRequests, useBudgetHealth, useMembers, usePendingInvitations } from "../lib/queries";
import { Card, Detail, EmptyState, Icon, PageHeader, StatusChip, type IconName } from "../components/ui";
import type { Section } from "./Workspace";

/** Approved budgets on the projects this person can see (Task 7.5). */
function BudgetHealthCard({ organization, token }: { organization: Organization; token: string }) {
  const health = useBudgetHealth(token, organization.id);
  if (!health.data?.length) return null;
  return (
    <Card title="Budget health" flush description="Approved budgets on your projects.">
      <ul className="team-list">
        {health.data.map((p) => (
          <li key={p.project_id} className="team-row">
            <div className="person-text">
              <span className="cell-title">{p.project_name}{p.over_budget && <StatusChip tone="red">Over budget</StatusChip>}</span>
              <span className="cell-sub">{p.percent_committed}% committed</span>
            </div>
            <span className="team-roles">{formatMoney(p.budget, organization.currency)}</span>
          </li>
        ))}
      </ul>
    </Card>
  );
}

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

type Work = { key: string; verb: string; title: string; sub: string; amount: string | null; late: string | null; open: () => void };

/** Everything waiting on this person in one list, late items first: requests to decide,
 *  their own requests with a question to answer, and invoices due to be paid. */
function MyWorkCard({ organization, token, canPay, onOpenRequest, onOpenPayments }: {
  organization: Organization; token: string; canPay: boolean;
  onOpenRequest: (id: string) => void; onOpenPayments: () => void;
}) {
  const inbox = useApprovalRequests(token, organization.id, "inbox");
  const submitted = useApprovalRequests(token, organization.id, "submitted");
  const due = usePaymentsDue(organization, token, canPay);
  const money = (n: number | null) => (n == null ? null : formatMoney(n, organization.currency));
  const items: Work[] = [
    ...(inbox.data ?? []).map((r) => ({
      key: `a${r.id}`, verb: "Decide", title: r.title,
      sub: `${r.process_label} · from ${r.submitted_by_name} · sent ${day(r.submitted_at)}`,
      amount: money(r.current_amount ?? r.requested_amount),
      late: r.overdue_days > 0 ? `${r.overdue_days} day${r.overdue_days === 1 ? "" : "s"} late` : null,
      open: () => onOpenRequest(r.id),
    })),
    ...(submitted.data ?? []).filter((r) => r.awaiting_clarification).map((r) => ({
      key: `c${r.id}`, verb: "Answer", title: r.title,
      sub: `${r.process_label} · an approver asked a question about your request`,
      amount: null, late: null, open: () => onOpenRequest(r.id),
    })),
    ...due.map((x) => ({
      key: `p${x.invoice_id}`, verb: "Pay", title: x.vendor_name,
      sub: `${x.invoice_number} (${x.code}) · ${x.project_name} · due ${day(x.due_date)}`,
      amount: formatMoney(x.remaining, x.currency), late: x.overdue ? "Overdue" : null, open: onOpenPayments,
    })),
  ].sort((a, b) => Number(Boolean(b.late)) - Number(Boolean(a.late)));
  const loading = inbox.isLoading || submitted.isLoading;
  return (
    <Card title="Pending tasks" flush
      description={loading ? "Loading…" : items.length ? `${items.length} waiting on you.` : undefined}>
      {!loading && items.length === 0
        ? <EmptyState title="Nothing is waiting on you" description="Requests to approve, questions to answer and payments due show up here." />
        : (
          <ul className="team-list">
            {items.map((w) => (
              <li key={w.key} className="team-row">
                <div className="person-text">
                  <span className="cell-title">
                    <StatusChip tone={w.verb === "Pay" ? "green" : w.verb === "Answer" ? "amber" : "blue"}>{w.verb}</StatusChip>{" "}
                    <button type="button" className="row-link" onClick={w.open}>{w.title}</button>
                    {w.late && <> <StatusChip tone="red">{w.late}</StatusChip></>}
                  </span>
                  <span className="cell-sub">{w.sub}</span>
                </div>
                {w.amount && <span className="team-roles">{w.amount}</span>}
              </li>
            ))}
          </ul>
        )}
    </Card>
  );
}

export function OverviewPage({ organization, token, canInvite, canPay, available, onNavigate, onOpenRequest }: {
  organization: Organization; token: string; canInvite: boolean; canPay: boolean; onOpenRequest: (id: string) => void;
  /** Sections this user can open; links to others are hidden. */
  available: Section[]; onNavigate: (section: Section) => void;
}) {
  const members = useMembers(token, organization.id);
  const invitations = usePendingInvitations(token, organization.id, canInvite);
  const memberCount = members.data?.length;
  const pendingCount = invitations.data?.length;

  const steps = [
    {
      done: Boolean(organization.legal_name),
      title: "Complete your organization profile",
      description: "Add your legal entity name, timezone and fiscal calendar.",
      action: "Edit profile",
      section: "organization" as const,
    },
    {
      done: (memberCount ?? 0) > 1 || (pendingCount ?? 0) > 0,
      title: "Invite your team",
      description: "Bring project managers and admins into the workspace.",
      action: canInvite ? "Invite members" : "View team",
      section: "team" as const,
    },
  ];
  const completed = steps.filter((step) => step.done).length;

  return (
    <>
    <PageHeader title="Home" description="What is waiting on you, and how your projects are doing." />
    <div className="stack-lg">
      <MyWorkCard organization={organization} token={token} canPay={canPay}
        onOpenRequest={onOpenRequest} onOpenPayments={() => onNavigate("payments")} />
      <BudgetHealthCard organization={organization} token={token} />

      <div className="stats">
        <Stat icon="users" label="Members" value={memberCount ?? "—"} />
        {canInvite && <Stat icon="mail" label="Pending invitations" value={pendingCount ?? "—"} />}
        <Stat icon="shield" label="Your role" value={organization.membership.role_name} />
      </div>

      <div className="grid-2">
        {completed < steps.length && <Card title="Get started" description={`${completed} of ${steps.length} complete`}>
          <ul className="checklist">
            {steps.map((step) => (
              <li key={step.title} className={step.done ? "done" : ""}>
                <span className="check-circle">{step.done && <Icon name="check" size={12} />}</span>
                <div className="checklist-text">
                  <span className="checklist-title">{step.title}</span>
                  <span className="checklist-description">{step.description}</span>
                </div>
                {available.includes(step.section) && (
                  <button type="button" className="btn btn-secondary btn-sm" onClick={() => onNavigate(step.section)}>{step.action}</button>
                )}
              </li>
            ))}
          </ul>
        </Card>}

        <Card title="Organization details"
          actions={available.includes("organization") && (
            <button type="button" className="btn btn-ghost btn-sm" onClick={() => onNavigate("organization")}>Edit</button>
          )}>
          <dl className="details">
            <Detail label="Display name" value={organization.name} />
            <Detail label="Legal name" value={organization.legal_name} />
            <Detail label="Workspace URL" value={organization.slug} mono />
            <Detail label="Timezone" value={organization.timezone} />
            <Detail label="Currency" value={organization.currency} />
            <Detail label="Fiscal year starts" value={MONTHS[organization.fiscal_year_start_month - 1]} />
            <Detail label="Locale" value={organization.locale} />
          </dl>
        </Card>
      </div>
    </div>
    </>
  );
}

function Stat({ icon, label, value }: { icon: IconName; label: string; value: string | number }) {
  return (
    <div className="stat">
      <span className="stat-icon"><Icon name={icon} /></span>
      <div className="stat-text">
        <span className="stat-label">{label}</span>
        <span className="stat-value">{value}</span>
      </div>
    </div>
  );
}

