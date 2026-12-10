import { useMemo, useState, type FormEvent } from "react";
import type { Session } from "@supabase/supabase-js";
import { api, authHeaders, getApiError } from "../lib/api";
import { supabase } from "../lib/supabase";
import { browserTimezone, normalizeSlugInput, slugify, timezoneOptions } from "../lib/format";
import { COMPANY_TYPES } from "./SetupWizard";
import { BrandMark, Field, Icon, Notice, SelectField, Spinner, type IconName } from "../components/ui";

const SHOWCASE_POINTS: { icon: IconName; text: string }[] = [
  { icon: "layers", text: "Issue bid packages and addenda to every trade" },
  { icon: "users", text: "Keep vendor contacts and documents in one place" },
  { icon: "file", text: "Track contracts and change orders against budget" },
];

function Showcase() {
  return (
    <aside className="showcase">
      <BrandMark inverse />
      <div className="showcase-body">
        <h2>Run every bid, vendor and contract from one workspace.</h2>
        <p>Built for developers and general contractors who manage competitive bids across many trades and projects.</p>
        <ul className="showcase-points">
          {SHOWCASE_POINTS.map((point) => (
            <li key={point.text}><span className="showcase-point-icon"><Icon name={point.icon} size={14} /></span>{point.text}</li>
          ))}
        </ul>
      </div>
      <p className="showcase-foot">Each organization’s data is isolated and visible only to its own team.</p>
    </aside>
  );
}

type Mode = "signin" | "signup";

export function AuthScreen({ invitationToken, notice = "", onAuthenticated }: {
  invitationToken: string;
  /** Why the user was signed out, e.g. the session length ran out. */
  notice?: string;
  onAuthenticated: (session: Session, joined?: boolean) => void;
}) {
  const [mode, setMode] = useState<Mode>(invitationToken || notice ? "signin" : "signup");
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [fullName, setFullName] = useState("");
  const [organizationName, setOrganizationName] = useState("");
  const [companyType, setCompanyType] = useState("");
  const [slug, setSlug] = useState("");
  const [slugEdited, setSlugEdited] = useState(false);
  const [timezone, setTimezone] = useState(browserTimezone);
  const [error, setError] = useState("");
  const [message, setMessage] = useState("");
  const [busy, setBusy] = useState(false);
  // Set when the account exists but its email is not confirmed yet.
  const [unconfirmed, setUnconfirmed] = useState(false);
  const [resending, setResending] = useState(false);
  const zones = useMemo(() => timezoneOptions(timezone), [timezone]);

  const isSignup = mode === "signup";
  const creatingWorkspace = isSignup && !invitationToken;

  function switchMode(next: Mode) {
    setMode(next);
    setError("");
    setMessage("");
    setUnconfirmed(false);
  }

  async function resendConfirmation() {
    if (!supabase || !email) return;
    setResending(true);
    setError("");
    const { error: resendError } = await supabase.auth.resend({
      type: "signup", email, options: { emailRedirectTo: location.origin },
    });
    setResending(false);
    if (resendError) setError(resendError.message);
    else setMessage(`A new confirmation link is on its way to ${email}.`);
  }

  async function submit(event: FormEvent) {
    event.preventDefault();
    setError("");
    setMessage("");
    setUnconfirmed(false);
    setBusy(true);
    try {
      if (!supabase) throw new Error("Supabase Auth is not configured.");
      if (isSignup) {
        if (invitationToken) {
          const { data, error: signupError } = await supabase.auth.signUp({
            email,
            password,
            options: {
              data: { full_name: fullName },
              emailRedirectTo: `${location.origin}/?invite=${encodeURIComponent(invitationToken)}`,
            },
          });
          if (signupError) throw signupError;
          if (!data.session) {
            setMessage("Check your email to confirm your account, then return through the invitation link and sign in.");
            return;
          }
          await api.post("/invitations/accept", { token: invitationToken }, {
            headers: authHeaders(data.session.access_token),
          });
          onAuthenticated(data.session, true);
          return;
        }
        const { data: created } = await api.post<{ email_confirmation_required: boolean }>("/signup", {
          email, password, full_name: fullName,
          organization_name: organizationName, slug: slug.replace(/^-+|-+$/g, ""), timezone, company_type: companyType,
        });
        if (created.email_confirmation_required) {
          setMode("signin");
          setPassword("");
          setUnconfirmed(true);
          setMessage(`Your workspace is ready. We sent a confirmation link to ${email}: click it to activate your account, then sign in.`);
          return;
        }
      }
      const { data, error: authError } = await supabase.auth.signInWithPassword({ email, password });
      if (authError?.code === "email_not_confirmed") {
        setUnconfirmed(true);
        setError("Please confirm your email address first. Use the link we sent to your inbox.");
        return;
      }
      if (authError) throw authError;
      if (!data.session) throw new Error("Sign-in completed without a session. Please try again.");
      onAuthenticated(data.session);
    } catch (cause) {
      setError(getApiError(cause));
    } finally {
      setBusy(false);
    }
  }

  const title = invitationToken
    ? isSignup ? "Create an account to join" : "Sign in to accept your invitation"
    : isSignup ? "Create your workspace" : "Sign in to your workspace";
  const subtitle = invitationToken
    ? "Use the email address the invitation was sent to."
    : isSignup ? "Set up your account and organization in a minute." : "Welcome back. Enter your details to continue.";
  const submitLabel = !isSignup ? "Sign in" : invitationToken ? "Create account and join" : "Create workspace";

  return (
    <div className="auth-split">
      <Showcase />
      <main className="auth-main">
        <div className="auth-form-wrap">
          <div className="auth-mobile-brand"><BrandMark /></div>
          <h1 className="screen-title">{title}</h1>
          <p className="screen-subtitle">{subtitle}</p>

          <div className="segmented" role="tablist" aria-label="Authentication mode">
            <button type="button" role="tab" aria-selected={!isSignup} className={!isSignup ? "active" : ""} onClick={() => switchMode("signin")}>Sign in</button>
            <button type="button" role="tab" aria-selected={isSignup} className={isSignup ? "active" : ""} onClick={() => switchMode("signup")}>Create account</button>
          </div>

          <form className="stack" onSubmit={submit}>
            {notice && !isSignup && <Notice tone="info">{notice}</Notice>}
            {isSignup && (
              <Field label="Full name" autoComplete="name" placeholder="Jordan Lee" value={fullName}
                onChange={(e) => setFullName(e.target.value)} required />
            )}
            <Field label="Work email" type="email" autoComplete="email" placeholder="you@company.com" value={email}
              onChange={(e) => setEmail(e.target.value)} required />
            <Field label="Password" type="password" autoComplete={isSignup ? "new-password" : "current-password"}
              hint={isSignup ? "At least 10 characters." : undefined} value={password}
              minLength={isSignup ? 10 : undefined} onChange={(e) => setPassword(e.target.value)} required />

            {creatingWorkspace && (
              <>
                <div className="form-divider"><span>Organization</span></div>
                <Field label="Organization name" autoComplete="organization" placeholder="Northgate Builders"
                  value={organizationName} required
                  onChange={(e) => {
                    setOrganizationName(e.target.value);
                    if (!slugEdited) setSlug(slugify(e.target.value));
                  }} />
                <SelectField label="What does your company do?" value={companyType} required onChange={(e) => setCompanyType(e.target.value)}>
                  <option value="" disabled>Choose one</option>
                  {COMPANY_TYPES.map((t) => <option key={t.value} value={t.value}>{t.label}</option>)}
                </SelectField>
                <div className="form-grid">
                  <Field label="Workspace URL" placeholder="northgate-builders" value={slug} required
                    hint="Lowercase letters, numbers and hyphens."
                    onChange={(e) => { setSlug(normalizeSlugInput(e.target.value)); setSlugEdited(e.target.value !== ""); }} />
                  <SelectField label="Timezone" value={timezone} onChange={(e) => setTimezone(e.target.value)}>
                    {zones.map((zone) => <option key={zone} value={zone}>{zone}</option>)}
                  </SelectField>
                </div>
              </>
            )}

            {error && <Notice>{error}</Notice>}
            {message && <Notice tone="info">{message}</Notice>}
            {unconfirmed && email && (
              <p className="form-note">
                Didn’t get the email?{" "}
                <button type="button" className="link-btn" onClick={resendConfirmation} disabled={resending}>
                  {resending ? "Sending…" : "Resend confirmation link"}
                </button>
              </p>
            )}

            <button className="btn btn-primary btn-lg btn-block" disabled={busy} type="submit">
              {busy ? <><Spinner />Please wait…</> : submitLabel}
            </button>
          </form>
        </div>
      </main>
    </div>
  );
}
