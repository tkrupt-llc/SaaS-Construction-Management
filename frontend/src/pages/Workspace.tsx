import { useEffect, useRef, useState } from "react";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import type { Session } from "@supabase/supabase-js";
import { isAxiosError } from "axios";
import {
  api, authHeaders, getApiError, getApiErrorCode, SESSION_EXPIRED_EVENT, type Organization,
} from "../lib/api";
import { useMyOrganizations, useSecurityPolicy } from "../lib/queries";
import { Avatar, Icon, type IconName } from "../components/ui";
import { ErrorScreen, LoadingScreen, OrganizationPicker } from "./StatusScreens";
import { MfaRequiredScreen } from "./MfaSetup";
import { OverviewPage } from "./OverviewPage";
import { OrganizationPage } from "./OrganizationPage";
import { RolesPage } from "./RolesPage";
import { AccountPage } from "./AccountPage";
import { SecurityPage } from "./SecurityPage";
import { TeamPage } from "./TeamPage";

export type Section = "overview" | "organization" | "team" | "roles" | "security" | "account";

const PAGES: Record<Section, { label: string; icon: IconName; title: string; description: string }> = {
  overview: { label: "Overview", icon: "home", title: "Overview", description: "A summary of your organization workspace." },
  organization: { label: "Organization", icon: "building", title: "Organization settings", description: "Company details and regional defaults." },
  team: { label: "Team", icon: "users", title: "Team", description: "Manage members and invitations." },
  roles: { label: "Roles", icon: "shield", title: "Roles & permissions", description: "Who can do what in your organization." },
  security: { label: "Security", icon: "lock", title: "Security", description: "Sign-in policy for everyone in your organization." },
  account: { label: "My account", icon: "users", title: "My account", description: "Your profile and two-factor authentication." },
};

// Sections in the sidebar navigation, and the permission each needs to appear.
// "account" is not listed: it opens from your name at the bottom of the sidebar.
const NAV: { id: Section; permission?: string }[] = [
  { id: "overview" }, { id: "organization" }, { id: "team" },
  { id: "roles", permission: "roles.manage" }, { id: "security", permission: "security.manage" },
];

export function Workspace({ session, onLogout }: { session: Session; onLogout: () => void }) {
  const token = session.access_token;
  const queryClient = useQueryClient();
  const [section, setSection] = useState<Section>("overview");
  const organizationQuery = useQuery({
    queryKey: ["organization", session.user.id],
    queryFn: async () => (await api.get<Organization>("/organizations/me", { headers: authHeaders(token) })).data,
  });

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
  const visible = NAV.filter((item) => !item.permission || can(item.permission)).map((item) => item.id);
  // If access changes (e.g. your role was edited), fall back to the overview.
  const current: Section = section === "account" || visible.includes(section) ? section : "overview";
  const page = PAGES[current];

  return (
    <div className="app">
      <SessionTimer organizationId={organization.id} token={token} />
      <aside className="sidebar">
        <OrganizationSwitcher organization={organization} token={token} />
        <nav className="nav" aria-label="Main">
          {visible.map((id) => (
            <button key={id} type="button" className={`nav-item${current === id ? " active" : ""}`}
              aria-current={current === id ? "page" : undefined} onClick={() => setSection(id)}>
              <Icon name={PAGES[id].icon} />
              {PAGES[id].label}
            </button>
          ))}
        </nav>
        <div className="sidebar-footer">
          <button type="button" className={`sidebar-account${current === "account" ? " active" : ""}`}
            aria-current={current === "account" ? "page" : undefined} onClick={() => setSection("account")}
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

      <main className="main">
        <div className="page" key={organization.id}>
          <header className="page-header">
            <h1>{page.title}</h1>
            <p>{page.description}</p>
          </header>
          {current === "overview" && <OverviewPage organization={organization} token={token} canInvite={can("members.invite")} canManage={can("organization.manage")} onNavigate={setSection} />}
          {current === "organization" && <OrganizationPage organization={organization} token={token} canEdit={can("organization.manage")} />}
          {current === "team" && <TeamPage organization={organization} token={token} canInvite={can("members.invite")} canManageMembers={can("members.manage")} />}
          {current === "roles" && <RolesPage organization={organization} token={token} canManage={can("roles.manage")} />}
          {current === "security" && <SecurityPage organization={organization} token={token} userId={session.user.id} onOpenAccount={() => setSection("account")} />}
          {current === "account" && <AccountPage organization={organization} token={token} userId={session.user.id} email={session.user.email ?? ""} />}
        </div>
      </main>
    </div>
  );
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
