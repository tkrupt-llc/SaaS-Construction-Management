import type { Organization } from "../lib/api";
import { MONTHS } from "../lib/format";
import { useMembers, usePendingInvitations } from "../lib/queries";
import { Card, Icon, OrbitArt, type IconName } from "../components/ui";
import type { Section } from "./Workspace";

export function OverviewPage({ organization, token, canInvite, canManage, onNavigate }: {
  organization: Organization; token: string; canInvite: boolean; canManage: boolean; onNavigate: (section: Section) => void;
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
  const next = steps.find((step) => !step.done);

  return (
    <div className="stack-lg">
      <section className="hero">
        <div className="hero-text">
          <h2>Welcome to {organization.name}</h2>
          <p>
            {next
              ? "Finish setting up so your team can start issuing bid packages and tracking vendor contracts together."
              : "Your workspace is set up. Invite more of your team whenever you’re ready."}
          </p>
          <button type="button" className="btn btn-inverse" onClick={() => onNavigate(next?.section ?? "team")}>
            {next ? next.action : "Go to team"}<Icon name="arrowRight" />
          </button>
        </div>
        <OrbitArt chips={[
          { label: "Bid packages", icon: "layers" },
          { label: "Vendors", icon: "users" },
          { label: "Contracts", icon: "file" },
        ]} />
      </section>

      <div className="stats">
        <Stat icon="users" label="Members" value={memberCount ?? "—"} />
        {canInvite && <Stat icon="mail" label="Pending invitations" value={pendingCount ?? "—"} />}
        <Stat icon="shield" label="Your role" value={organization.membership.role_name} />
      </div>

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
                <button type="button" className="btn btn-secondary btn-sm" onClick={() => onNavigate(step.section)}>{step.action}</button>
              </li>
            ))}
          </ul>
        </Card>

        <Card title="Organization details"
          actions={<button type="button" className="btn btn-ghost btn-sm" onClick={() => onNavigate("organization")}>{canManage ? "Edit" : "View"}</button>}>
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

function Detail({ label, value, mono }: { label: string; value: string | null | undefined; mono?: boolean }) {
  return (
    <div className="details-row">
      <dt>{label}</dt>
      <dd className={mono ? "mono" : ""}>{value || <span className="muted">Not set</span>}</dd>
    </div>
  );
}
