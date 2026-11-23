import { useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import { getApiError, type Organization, type SecurityPolicy } from "../lib/api";
import { useMyAuthenticator, useSecurityPolicy } from "../lib/queries";
import { supabase } from "../lib/supabase";
import { Badge, Card, Notice, PageHeader, Spinner } from "../components/ui";
import { MfaForm } from "./MfaSetup";
import { AwaySection } from "../components/AwaySection";
import { NotificationPreferencesCard } from "./EmailSettings";

/** The signed-in user's own settings. Every member can open it. */
export function AccountPage({ organization, token, userId, email, canViewMembers }: {
  organization: Organization; token: string; userId: string; email: string; canViewMembers: boolean;
}) {
  const policyQuery = useSecurityPolicy(token, organization.id);
  return (
    <>
    <PageHeader title="My account" description="Your profile, two-factor authentication and time away." />
    <div className="stack-lg">
      <Card title="Profile">
        <dl className="details">
          <div className="details-row"><dt>Email</dt><dd>{email}</dd></div>
          <div className="details-row"><dt>Role</dt><dd>{organization.membership.role_name}</dd></div>
        </dl>
      </Card>
      {policyQuery.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {policyQuery.isError && <Notice>{getApiError(policyQuery.error)}</Notice>}
      {policyQuery.data && <TwoFactorCard organizationId={organization.id} userId={userId} policy={policyQuery.data} />}
      <NotificationPreferencesCard organizationId={organization.id} token={token} />
      <Card title="Time away" description="While you are away, the colleague you choose approves requests waiting on you. You keep your own access.">
        <AwaySection organization={organization} token={token} userId={userId} self canViewMembers={canViewMembers} />
      </Card>
    </div>
    </>
  );
}

function TwoFactorCard({ organizationId, userId, policy }: { organizationId: string; userId: string; policy: SecurityPolicy }) {
  const queryClient = useQueryClient();
  const factorQuery = useMyAuthenticator(userId);
  // "setup" adds an authenticator; "verify" confirms this sign-in with it; "remove"
  // confirms first, because removing a verified authenticator needs an AAL2 session.
  const [mode, setMode] = useState<"idle" | "setup" | "verify" | "remove">("idle");
  const factor = factorQuery.data;

  function refresh() {
    queryClient.invalidateQueries({ queryKey: ["mfa-factor", userId] });
    queryClient.invalidateQueries({ queryKey: ["security", organizationId] });
    queryClient.invalidateQueries({ queryKey: ["member-mfa", organizationId] });
  }

  const remove = useMutation({
    mutationFn: async () => {
      const { error } = await supabase!.auth.mfa.unenroll({ factorId: factor!.id });
      if (error) throw error;
      // Drop the session to AAL1 now that no authenticator backs it.
      await supabase!.auth.refreshSession();
    },
    onSuccess: () => { setMode("idle"); refresh(); },
  });

  function startRemove() {
    if (policy.mfa_verified) remove.mutate();
    else setMode("remove");
  }

  const status = factorQuery.isLoading ? null
    : factor ? <Badge tone="success">On</Badge> : <Badge>Off</Badge>;

  return (
    <Card title={<>Two-factor authentication {status}</>}
      description="A code from an authenticator app on your phone, in addition to your password.">
      {factorQuery.isLoading && <div className="inline-loading"><Spinner />Loading…</div>}
      {factorQuery.isError && <Notice>{getApiError(factorQuery.error)}</Notice>}
      {factorQuery.isSuccess && mode === "idle" && (
        <div className="setting-row">
          <p className="setting-text">
            {!factor && "Not set up. You’ll be asked for a code each time you sign in once it’s on."}
            {factor && policy.mfa_verified && "On, and used for this sign-in."}
            {factor && !policy.mfa_verified && "On, but this sign-in hasn’t used it yet."}
          </p>
          <div className="setting-actions">
            {!factor && <button type="button" className="btn btn-primary" onClick={() => setMode("setup")}>Set up</button>}
            {factor && !policy.mfa_verified && <button type="button" className="btn btn-secondary" onClick={() => setMode("verify")}>Verify now</button>}
            {factor && !policy.require_mfa && (
              <button type="button" className="btn btn-danger-ghost" onClick={startRemove} disabled={remove.isPending}>
                {remove.isPending ? <><Spinner />Removing…</> : "Remove"}
              </button>
            )}
          </div>
        </div>
      )}
      {factor && policy.require_mfa && mode === "idle" && (
        <p className="field-hint">Your organization requires two-factor authentication, so it can’t be removed.</p>
      )}
      {mode === "setup" && <MfaForm onVerified={() => { setMode("idle"); refresh(); }} onCancel={() => { setMode("idle"); refresh(); }} />}
      {mode === "verify" && <MfaForm onVerified={() => { setMode("idle"); refresh(); }} onCancel={() => setMode("idle")} />}
      {mode === "remove" && (
        <>
          <p className="form-note">Confirm with a code before removing your authenticator.</p>
          <MfaForm onVerified={() => remove.mutate()} onCancel={() => setMode("idle")} />
        </>
      )}
      {remove.isError && <Notice>{getApiError(remove.error)}</Notice>}
    </Card>
  );
}
