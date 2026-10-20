import { useMutation } from "@tanstack/react-query";
import { api, authHeaders, getApiError } from "../lib/api";
import { formatRole } from "../lib/format";
import { useMyOrganizations } from "../lib/queries";
import { Avatar, CenteredScreen, Icon, Notice, Spinner } from "../components/ui";

export function LoadingScreen({ label }: { label: string }) {
  return <div className="loading-screen"><Spinner />{label}</div>;
}

export function SetupRequiredScreen() {
  return (
    <CenteredScreen>
      <h1 className="screen-title">Connect your Supabase project</h1>
      <p className="screen-subtitle">
        Create <code>frontend/.env.local</code> from the example file and add your project URL and anon key.
        The service-role key must never be used in the browser.
      </p>
    </CenteredScreen>
  );
}

export function ErrorScreen({ message, onRetry, onLogout }: { message: string; onRetry: () => void; onLogout: () => void }) {
  return (
    <CenteredScreen>
      <h1 className="screen-title">We couldn’t open your workspace</h1>
      <Notice>{message}</Notice>
      <div className="screen-actions">
        <button className="btn btn-primary" type="button" onClick={onRetry}>Try again</button>
        <button className="btn btn-ghost" type="button" onClick={onLogout}>Sign out</button>
      </div>
    </CenteredScreen>
  );
}

export function AcceptInvitationScreen({ email, error, pending, onAccept, onSkip, onSwitchAccount }: {
  email: string; error: string; pending: boolean;
  onAccept: () => void; onSkip: () => void; onSwitchAccount: () => void;
}) {
  return (
    <CenteredScreen>
      <span className="screen-icon"><Icon name="mail" size={20} /></span>
      <h1 className="screen-title">You’ve been invited to a workspace</h1>
      <p className="screen-subtitle">
        You’re signed in as <strong>{email}</strong>. The invitation must have been sent to this address.
      </p>
      {error && <Notice>{error}</Notice>}
      <button className="btn btn-primary btn-lg btn-block" type="button" onClick={onAccept} disabled={pending}>
        {pending ? <><Spinner />Accepting…</> : "Accept invitation"}
      </button>
      <div className="screen-links">
        <button className="link-btn" type="button" onClick={onSwitchAccount}>Use a different account</button>
        <span aria-hidden="true">·</span>
        <button className="link-btn" type="button" onClick={onSkip}>Not now</button>
      </div>
    </CenteredScreen>
  );
}

export function OrganizationPicker({ token, onPicked, onLogout }: { token: string; onPicked: () => void; onLogout: () => void }) {
  const organizationsQuery = useMyOrganizations(token);
  const pickMutation = useMutation({
    mutationFn: async (organizationId: string) =>
      (await api.put("/organizations/active", { organization_id: organizationId }, { headers: authHeaders(token) })).data,
    onSuccess: onPicked,
  });

  return (
    <CenteredScreen>
      <h1 className="screen-title">Choose a workspace</h1>
      <p className="screen-subtitle">You belong to more than one organization. Select the one you want to open.</p>
      {organizationsQuery.isLoading && <div className="inline-loading"><Spinner />Loading organizations…</div>}
      {organizationsQuery.isError && <Notice>{getApiError(organizationsQuery.error)}</Notice>}
      {pickMutation.isError && <Notice>{getApiError(pickMutation.error)}</Notice>}
      {organizationsQuery.data && (
        <ul className="choice-list">
          {organizationsQuery.data.map((org) => (
            <li key={org.organization_id}>
              <button type="button" className="choice" disabled={pickMutation.isPending}
                onClick={() => pickMutation.mutate(org.organization_id)}>
                <Avatar name={org.name} square />
                <span className="choice-text">
                  <span className="choice-title">{org.name}</span>
                  <span className="choice-meta">{formatRole(org.role)}</span>
                </span>
                {pickMutation.isPending && pickMutation.variables === org.organization_id ? <Spinner /> : <Icon name="arrowRight" />}
              </button>
            </li>
          ))}
        </ul>
      )}
      <div className="screen-links">
        <button className="link-btn" type="button" onClick={onLogout}>Sign out</button>
      </div>
    </CenteredScreen>
  );
}
