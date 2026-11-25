import { useEffect, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Session } from "@supabase/supabase-js";
import { api, authHeaders, getApiError, SESSION_EXPIRED_EVENT } from "./lib/api";
import { supabase, supabaseConfigured } from "./lib/supabase";
import { AuthScreen } from "./pages/AuthScreen";
import { AcceptInvitationScreen, LoadingScreen, SetupRequiredScreen } from "./pages/StatusScreens";
import { VendorBidPage } from "./pages/VendorBidPage";
import { Workspace } from "./pages/Workspace";

// A vendor's bid link, /?bid#token. Read once: the page needs no account.
const isBidLink = new URLSearchParams(location.search).has("bid");
const bidToken = isBidLink ? location.hash.slice(1) : "";
// Pasting another link into the same tab changes only the part after #, which does not reload by itself.
if (isBidLink) window.addEventListener("hashchange", () => location.reload());

function App() {
  return bidToken ? <VendorBidPage token={bidToken} /> : <SignedInApp />;
}

function SignedInApp() {
  const queryClient = useQueryClient();
  const [session, setSession] = useState<Session | null>(null);
  const [authReady, setAuthReady] = useState(false);
  const [inviteToken, setInviteToken] = useState(new URLSearchParams(location.search).get("invite") ?? "");
  // Why the user was signed out, shown on the sign-in screen.
  const [signedOutNotice, setSignedOutNotice] = useState("");

  useEffect(() => {
    if (!supabase) { setAuthReady(true); return; }
    let alive = true;
    supabase.auth.getSession().then(({ data }) => {
      if (alive) { setSession(data.session); setAuthReady(true); }
    });
    const { data: { subscription } } = supabase.auth.onAuthStateChange((_event, nextSession) => {
      setSession(nextSession);
      setAuthReady(true);
    });
    return () => { alive = false; subscription.unsubscribe(); };
  }, []);

  useEffect(() => {
    const onExpired = () => {
      setSignedOutNotice("Your session has ended under your organization’s sign-in policy. Sign in again to continue.");
      void logout();
    };
    window.addEventListener(SESSION_EXPIRED_EVENT, onExpired);
    return () => window.removeEventListener(SESSION_EXPIRED_EVENT, onExpired);
  });

  function clearInvite() {
    setInviteToken("");
    history.replaceState({}, "", location.pathname);
  }

  const acceptMutation = useMutation({
    mutationFn: async () => (await api.post<{ organization_id: string; role: string }>(
      "/invitations/accept", { token: inviteToken }, { headers: authHeaders(session!.access_token) },
    )).data,
    onSuccess: () => {
      clearInvite();
      queryClient.invalidateQueries();
    },
  });

  async function logout() {
    await supabase?.auth.signOut();
    queryClient.clear();
    acceptMutation.reset();
  }

  if (!supabaseConfigured) return <SetupRequiredScreen />;
  if (!authReady) return <LoadingScreen label="Loading…" />;
  if (!session) {
    return <AuthScreen invitationToken={inviteToken} notice={signedOutNotice} onAuthenticated={(nextSession, joined) => {
      setSignedOutNotice("");
      setSession(nextSession);
      if (joined) clearInvite();
    }} />;
  }
  if (inviteToken) {
    return <AcceptInvitationScreen email={session.user.email ?? ""}
      error={acceptMutation.isError ? getApiError(acceptMutation.error) : ""}
      pending={acceptMutation.isPending} onAccept={() => acceptMutation.mutate()}
      onSkip={clearInvite} onSwitchAccount={logout} />;
  }
  return <Workspace session={session} onLogout={logout} />;
}

export default App;
