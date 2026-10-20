import { useEffect, useState } from "react";
import { useMutation, useQueryClient } from "@tanstack/react-query";
import type { Session } from "@supabase/supabase-js";
import { api, authHeaders, getApiError } from "./lib/api";
import { supabase, supabaseConfigured } from "./lib/supabase";
import { AuthScreen } from "./pages/AuthScreen";
import { AcceptInvitationScreen, LoadingScreen, SetupRequiredScreen } from "./pages/StatusScreens";
import { Workspace } from "./pages/Workspace";

function App() {
  const queryClient = useQueryClient();
  const [session, setSession] = useState<Session | null>(null);
  const [authReady, setAuthReady] = useState(false);
  const [inviteToken, setInviteToken] = useState(new URLSearchParams(location.search).get("invite") ?? "");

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
    return <AuthScreen invitationToken={inviteToken} onAuthenticated={(nextSession, joined) => {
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
