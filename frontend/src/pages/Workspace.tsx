import { useEffect, useMemo, useRef, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import type { Session } from "@supabase/supabase-js";
import { isAxiosError } from "axios";
import {
  api, authHeaders, getApiError, getApiErrorCode, SESSION_EXPIRED_EVENT, type Organization,
} from "../lib/api";
import { useMembers, useMyOrganizations, useProjects, useRoles, useSecurityPolicy } from "../lib/queries";
import { Avatar, Icon, type IconName } from "../components/ui";
import { CommandBar, type CommandItem } from "../components/CommandBar";
import { NotificationsBell } from "../components/NotificationsBell";
import { ErrorScreen, LoadingScreen, OrganizationPicker } from "./StatusScreens";
import { MfaRequiredScreen } from "./MfaSetup";
import { OverviewPage, SetupSeen } from "./OverviewPage";
import { OrganizationPage } from "./OrganizationPage";
import { RolesPage } from "./RolesPage";
import { AccountPage } from "./AccountPage";
import { ApprovalRulesPage } from "./ApprovalRulesPage";
import { ApprovalsPage } from "./ApprovalsPage";
import { PROJECT_STATUS, ProjectsPage } from "./ProjectsPage";
import { ProjectSetupPage } from "./ProjectSetupPage";
import { CostCodesPage } from "./CostCodesPage";
import { TradesPage } from "./TradesPage";
import { VendorsPage } from "./VendorsPage";
import { BidsPage } from "./BidsPage";
import { TemplatesPage } from "./TemplatesPage";
import { PaymentsPage } from "./PaymentsPage";
import { OpportunitiesPage } from "./OpportunitiesPage";
import { SecurityPage } from "./SecurityPage";
import { TeamPage } from "./TeamPage";
import { SetupWizard } from "./SetupWizard";
import { navigate, useSegment } from "../lib/route";

export type Section = "overview" | "approvals" | "opportunities" | "projects" | "bids" | "vendors" | "payments" | "templates" | "organization" | "team" | "roles" | "project_setup" | "cost_codes" | "trades" | "approval_rules" | "security" | "account";

/** A request to open a record on arrival, e.g. a member picked in the command bar. */
export type Intent = { kind: "invite" } | { kind: "member"; id: string } | { kind: "role"; id: string }
  | { kind: "request"; id: string } | { kind: "project"; id: string } | { kind: "new_project" }
  | { kind: "bid_package"; projectId: string; packageId: string };

const PAGES: Record<Section, { label: string; icon: IconName }> = {
  overview: { label: "Home", icon: "home" },
  approvals: { label: "Approvals", icon: "inbox" },
  opportunities: { label: "Opportunities", icon: "search" },
  projects: { label: "Projects", icon: "folder" },
  bids: { label: "Bids", icon: "file" },
  vendors: { label: "Vendors", icon: "users" },
  payments: { label: "Payments", icon: "card" },
  templates: { label: "Templates", icon: "layers" },
  organization: { label: "Organization", icon: "building" },
  team: { label: "Team", icon: "users" },
  roles: { label: "Roles", icon: "shield" },
  project_setup: { label: "Project setup", icon: "folder" },
  cost_codes: { label: "Cost codes", icon: "file" },
  trades: { label: "Trades", icon: "layers" },
  approval_rules: { label: "Approval rules", icon: "layers" },
  security: { label: "Security", icon: "lock" },
  account: { label: "My account", icon: "users" },
};

// Sidebar groups, and the permission each section needs to appear. Settings
// holds all configuration; each entry shows only to roles that can change it
// (Team: to those who can see the members), and the group disappears when none does. "account" is not listed: it opens
// from your name at the bottom of the sidebar.
type NavGroup = "Workspace" | "Settings";
const NAV: { id: Section; group: NavGroup; permission?: string | string[] }[] = [
  { id: "overview", group: "Workspace" },
  { id: "approvals", group: "Workspace" },
  { id: "opportunities", group: "Workspace", permission: ["opportunities.manage", "opportunities.view_all"] },
  { id: "projects", group: "Workspace" },
  { id: "bids", group: "Workspace" },
  { id: "vendors", group: "Workspace" },
  { id: "payments", group: "Workspace", permission: "payments.manage" },
  { id: "templates", group: "Workspace", permission: "templates.manage" },
  { id: "organization", group: "Settings", permission: "organization.manage" },
  { id: "team", group: "Settings", permission: "members.view" },
  { id: "roles", group: "Settings", permission: "roles.manage" },
  { id: "project_setup", group: "Settings", permission: "projects.setup" },
  { id: "cost_codes", group: "Settings", permission: "cost_codes.manage" },
  { id: "trades", group: "Settings", permission: "vendors.manage" },
  { id: "approval_rules", group: "Settings", permission: "approvals.manage" },
  { id: "security", group: "Settings", permission: "security.manage" },
];
const GROUP_OF = Object.fromEntries(NAV.map((item) => [item.id, item.group])) as Record<Section, NavGroup>;

export function Workspace({ session, onLogout }: { session: Session; onLogout: () => void }) {
  const token = session.access_token;
  const queryClient = useQueryClient();
  const [sectionPart] = useSegment(0);
  const section = (sectionPart && sectionPart in PAGES ? sectionPart : "overview") as Section;
  const [intent, setIntent] = useState<Intent | null>(null);
  const [searching, setSearching] = useState(false);
  const organizationQuery = useQuery({
    queryKey: ["organization", session.user.id],
    queryFn: async () => (await api.get<Organization>("/organizations/me", { headers: authHeaders(token) })).data,
  });

  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === "k") {
        event.preventDefault();
        setSearching((open) => !open);
      }
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);

  if (organizationQuery.isLoading) return <LoadingScreen label="Opening your workspace…" />;
  if (organizationQuery.isError) {
    const error = organizationQuery.error;
    if (isAxiosError(error) && error.response?.status === 409) {
      return <OrganizationPicker token={token} onLogout={onLogout} onPicked={() => queryClient.invalidateQueries()} />;
    }
    if (getApiErrorCode(error) === "mfa_required") {
      return <MfaRequiredScreen message={getApiError(error)} onLogout={onLogout}
        onVerified={() => queryClient.invalidateQueries()} />;
    }
    // The app signs out on this code (SESSION_EXPIRED_EVENT); nothing to show meanwhile.
    if (getApiErrorCode(error) === "session_expired") return <LoadingScreen label="Signing out…" />;
    return <ErrorScreen message={getApiError(error)} onRetry={() => organizationQuery.refetch()} onLogout={onLogout} />;
  }
  const organization = organizationQuery.data;
  if (!organization) return null;

  const can = (permission: string) => organization.membership.permissions.includes(permission);
  if (!organization.setup_done_at && can("organization.manage")) {
    return <SetupWizard key={organization.id} organization={organization} token={token} can={can} />;
  }
  const visible = NAV.filter((item) => !item.permission || [item.permission].flat().some(can)).map((item) => item.id)
    // Contractors don't look for land and deals.
    .filter((id) => id !== "opportunities" || organization.company_type !== "contractor");
  // If access changes (e.g. your role was edited), fall back to the overview.
  const current: Section = section === "account" || visible.includes(section) ? section : "overview";
  // Records with an address open by it; other intents (invite, new project) are passed on.
  const go = (next: Section, nextIntent: Intent | null = null) => {
    if (nextIntent?.kind === "request") return navigate(`/approvals/${nextIntent.id}`);
    if (nextIntent?.kind === "project") return navigate(`/projects/${nextIntent.id}`);
    if (nextIntent?.kind === "bid_package") return navigate(`/projects/${nextIntent.projectId}/bids/${nextIntent.packageId}`);
    navigate(next === "overview" ? "/" : `/${next}`);
    setIntent(nextIntent);
  };

  return (
    <div className="app">
      <SessionTimer organizationId={organization.id} token={token} />
      <aside className="sidebar">
        <OrganizationSwitcher organization={organization} token={token} />
        <nav className="nav" aria-label="Main">
          <NavSection label="Workspace" ids={visible.filter((id) => GROUP_OF[id] === "Workspace")} current={current} go={go} />
          <NavSection label="Settings" ids={visible.filter((id) => GROUP_OF[id] === "Settings")} current={current} go={go} />
        </nav>
        <div className="sidebar-footer">
          <button type="button" className={`sidebar-account${current === "account" ? " active" : ""}`}
            aria-current={current === "account" ? "page" : undefined} onClick={() => go("account")}
            title="My account">
            <Avatar name={session.user.email ?? "?"} size="sm" />
            <span className="sidebar-user">
              <span className="sidebar-user-email">{session.user.email}</span>
              <span className="sidebar-user-role">{organization.membership.role_name}</span>
            </span>
          </button>
          <button type="button" className="icon-btn" onClick={onLogout} aria-label="Sign out" title="Sign out">
            <Icon name="logout" />
          </button>
        </div>
      </aside>

      <div className="main">
        <header className="topbar">
          <nav className="breadcrumb" aria-label="Breadcrumb">
            <button type="button" className="breadcrumb-link" onClick={() => go("overview")}>{organization.name}</button>
            <span aria-hidden="true">/</span>
            <span>{current === "account" ? "Account" : GROUP_OF[current]}</span>
            <span aria-hidden="true">/</span>
            <span className="breadcrumb-current" aria-current="page">{PAGES[current].label}</span>
          </nav>
          <button type="button" className="search-trigger" onClick={() => setSearching(true)}>
            <Icon name="search" size={15} />
            <span className="search-trigger-text">Search or jump to…</span>
            <kbd className="kbd">Ctrl K</kbd>
          </button>
          <NotificationsBell organization={organization} token={token}
            onOpenRequest={(id) => go("approvals", { kind: "request", id })} />
        </header>
        <main className="page" key={organization.id}>
          {can("organization.manage") && (current === "cost_codes" || current === "approval_rules") && (
            <SetupSeen step={current === "cost_codes" ? "cost_codes" : "approvals"} organizationId={organization.id} token={token} />
          )}
          {current === "overview" && <OverviewPage organization={organization} token={token} canSetUp={can("organization.manage")}
            canPay={can("payments.manage")} available={visible} onNavigate={go}
            onOpenRequest={(id) => go("approvals", { kind: "request", id })} />}
          {current === "organization" && <OrganizationPage organization={organization} token={token} canEdit={can("organization.manage")} />}
          {current === "team" && <TeamPage organization={organization} token={token} canInvite={can("members.invite")} canManageMembers={can("members.manage")}
            canManageApprovals={can("approvals.manage")}
            intent={intent} onIntentHandled={() => setIntent(null)} />}
          {current === "roles" && <RolesPage organization={organization} token={token} canManage={can("roles.manage")}
            intent={intent} onIntentHandled={() => setIntent(null)} />}
          {current === "approvals" && <ApprovalsPage organization={organization} token={token} canManage={can("approvals.manage")}
            intent={intent} onIntentHandled={() => setIntent(null)} />}
          {current === "projects" && <ProjectsPage organization={organization} token={token} can={can}
            intent={intent} onIntentHandled={() => setIntent(null)} />}
          {current === "opportunities" && <OpportunitiesPage organization={organization} token={token} canManage={can("opportunities.manage")} />}
          {current === "project_setup" && <ProjectSetupPage organization={organization} token={token} />}
          {current === "bids" && <BidsPage organization={organization} token={token}
            onOpen={(projectId, packageId) => go("projects", { kind: "bid_package", projectId, packageId })} />}
          {current === "vendors" && <VendorsPage organization={organization} token={token} canManage={can("vendors.manage")}
            onOpenPackage={(projectId, packageId) => go("projects", { kind: "bid_package", projectId, packageId })} />}
          {current === "payments" && <PaymentsPage organization={organization} token={token} />}
          {current === "templates" && <TemplatesPage organization={organization} token={token} />}
          {current === "trades" && <TradesPage organization={organization} token={token} />}
          {current === "cost_codes" && <CostCodesPage organization={organization} token={token} />}
          {current === "approval_rules" && <ApprovalRulesPage organization={organization} token={token} canViewMembers={can("members.view")} />}
          {current === "security" && <SecurityPage organization={organization} token={token} userId={session.user.id} onOpenAccount={() => go("account")} />}
          {current === "account" && <AccountPage organization={organization} token={token} userId={session.user.id} email={session.user.email ?? ""}
            canViewMembers={can("members.view")} />}
        </main>
      </div>

      <WorkspaceSearch open={searching} onOpenChange={setSearching} organization={organization} token={token}
        pages={[...visible, "account"]} can={can} go={go} />
    </div>
  );
}

function NavSection({ label, ids, current, go }: {
  label: string; ids: Section[]; current: Section; go: (section: Section) => void;
}) {
  if (!ids.length) return null;
  return (
    <div className="nav-group">
      <span className="nav-group-label">{label}</span>
      {ids.map((id) => (
        <button key={id} type="button" className={`nav-item${current === id ? " active" : ""}`}
          aria-current={current === id ? "page" : undefined} onClick={() => go(id)}>
          <Icon name={PAGES[id].icon} />
          <span className="nav-item-label">{PAGES[id].label}</span>
        </button>
      ))}
    </div>
  );
}

/** The command bar's contents: pages, then the records the user may see. */
function WorkspaceSearch({ open, onOpenChange, organization, token, pages, can, go }: {
  open: boolean; onOpenChange: (open: boolean) => void; organization: Organization; token: string;
  pages: Section[]; can: (permission: string) => boolean; go: (section: Section, intent?: Intent | null) => void;
}) {
  // Loaded only while the command bar is open, and only what the user may see.
  const members = useMembers(token, organization.id, open && can("members.view")).data;
  const roles = useRoles(token, organization.id, open && can("roles.manage")).data;
  const projects = useProjects(token, organization.id, {}, open).data;

  const items = useMemo<CommandItem[]>(() => [
    ...pages.map((id) => ({
      id: `page-${id}`, group: id === "account" ? "Pages" : GROUP_OF[id] === "Settings" ? "Settings" : "Pages", label: PAGES[id].label,
      keywords: GROUP_OF[id] === "Settings" ? ["settings", "configuration"] : undefined, icon: <Icon name={PAGES[id].icon} size={14} />,
      run: () => go(id),
    })),
    ...(can("members.invite") && pages.includes("team") ? [{
      id: "action-invite", group: "Actions", label: "Invite a member", icon: <Icon name="plus" size={14} />,
      run: () => go("team", { kind: "invite" }),
    }] : []),
    ...(can("projects.create") ? [{
      id: "action-new-project", group: "Actions", label: "New project", icon: <Icon name="plus" size={14} />,
      run: () => go("projects", { kind: "new_project" }),
    }] : []),
    ...(projects ?? []).map((project) => ({
      id: `project-${project.id}`, group: "Projects", label: project.name,
      meta: [project.type_name, PROJECT_STATUS[project.status].label].filter(Boolean).join(" · "),
      icon: <Icon name="folder" size={14} />, run: () => go("projects", { kind: "project", id: project.id }),
    })),
    ...(members ?? []).map((member) => ({
      id: `member-${member.user_id}`, group: "Members", label: member.full_name || member.email, meta: member.role_name,
      keywords: [member.email], icon: <Avatar name={member.full_name || member.email} size="sm" />,
      run: () => go("team", { kind: "member", id: member.user_id }),
    })),
    ...(roles ?? []).map((role) => ({
      id: `role-${role.id}`, group: "Roles", label: role.name, meta: `${role.member_count} members`,
      icon: <Icon name="shield" size={14} />, run: () => go("roles", { kind: "role", id: role.id }),
    })),
  ], [pages, members, roles, projects, can, go]);

  return <CommandBar open={open} onOpenChange={onOpenChange} items={items} />;
}

/** Signs out when this sign-in reaches the organization's session length. The
 *  backend and RLS refuse the session at that point anyway; this ends it on time. */
function SessionTimer({ organizationId, token }: { organizationId: string; token: string }) {
  const expiresAt = useSecurityPolicy(token, organizationId).data?.session_expires_at;
  useEffect(() => {
    if (!expiresAt) return;
    const delay = new Date(expiresAt).getTime() - Date.now();
    // setTimeout cannot wait longer than about 24.8 days; a reload re-arms it.
    if (delay > 2_147_000_000) return;
    const timer = setTimeout(() => window.dispatchEvent(new Event(SESSION_EXPIRED_EVENT)), Math.max(delay, 0));
    return () => clearTimeout(timer);
  }, [expiresAt]);
  return null;
}

function OrganizationSwitcher({ organization, token }: { organization: Organization; token: string }) {
  const queryClient = useQueryClient();
  const [open, setOpen] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  const organizationsQuery = useMyOrganizations(token);
  const switchMutation = useMutation({
    mutationFn: async (organizationId: string) =>
      (await api.put("/organizations/active", { organization_id: organizationId }, { headers: authHeaders(token) })).data,
    onSuccess: () => {
      setOpen(false);
      queryClient.invalidateQueries();
    },
  });

  useEffect(() => {
    if (!open) return;
    const onPointer = (event: MouseEvent) => {
      if (!ref.current?.contains(event.target as Node)) setOpen(false);
    };
    const onKey = (event: KeyboardEvent) => {
      if (event.key === "Escape") setOpen(false);
    };
    document.addEventListener("mousedown", onPointer);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("mousedown", onPointer);
      document.removeEventListener("keydown", onKey);
    };
  }, [open]);

  const others = (organizationsQuery.data ?? []).filter((org) => org.organization_id !== organization.id);
  const canSwitch = others.length > 0;

  return (
    <div className="org-switcher" ref={ref}>
      <button type="button" className={`org-switcher-trigger${canSwitch ? " interactive" : ""}`}
        onClick={() => canSwitch && setOpen(!open)}
        aria-haspopup={canSwitch ? "menu" : undefined} aria-expanded={canSwitch ? open : undefined}>
        <Avatar name={organization.name} square />
        <span className="org-switcher-text">
          <span className="org-switcher-name">{organization.name}</span>
          <span className="org-switcher-meta">{organization.slug}</span>
        </span>
        {canSwitch && <Icon name="chevrons" size={14} />}
      </button>
      {open && (
        <div className="menu" role="menu">
          <div className="menu-label">Switch organization</div>
          {others.map((org) => (
            <button key={org.organization_id} type="button" role="menuitem" className="menu-item"
              disabled={switchMutation.isPending} onClick={() => switchMutation.mutate(org.organization_id)}>
              <Avatar name={org.name} square size="sm" />
              <span className="menu-item-text">
                <span>{org.name}</span>
                <small>{org.role_name}</small>
              </span>
            </button>
          ))}
          {switchMutation.isError && <div className="menu-error">{getApiError(switchMutation.error)}</div>}
        </div>
      )}
    </div>
  );
}
