import type { Organization } from "../lib/api";
import { MONTHS, formatMoney } from "../lib/format";
import { useBudgetHealth, useMembers, usePendingInvitations } from "../lib/queries";
import { Card, Detail, Icon, PageHeader, StatusChip, type IconName } from "../components/ui";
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

export function OverviewPage({ organization, token, canInvite, available, onNavigate }: {
  organization: Organization; token: string; canInvite: boolean;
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
    <PageHeader title="Overview" description="A summary of your organization workspace." />
    <div className="stack-lg">
      <div className="stats">
        <Stat icon="users" label="Members" value={memberCount ?? "—"} />
        {canInvite && <Stat icon="mail" label="Pending invitations" value={pendingCount ?? "—"} />}
        <Stat icon="shield" label="Your role" value={organization.membership.role_name} />
      </div>

      <BudgetHealthCard organization={organization} token={token} />

      <div className="grid-2">
        <Card title="Get started" description={`${completed} of ${steps.length} complete`}>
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
        </Card>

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

