import { useEffect, useRef, useState, type FormEvent } from "react";
import { supabase } from "../lib/supabase";
import { CenteredScreen, Field, Icon, Notice, Spinner } from "../components/ui";

type Step =
  | { kind: "loading" }
  | { kind: "verify"; factorId: string }
  | { kind: "enroll"; factorId: string; qrCode: string; secret: string }
  | { kind: "failed"; message: string };

async function prepare(): Promise<Step> {
  const { data, error } = await supabase!.auth.mfa.listFactors();
  if (error) throw error;
  if (data.totp.length > 0) return { kind: "verify", factorId: data.totp[0].id };
  // A setup that was started but never finished is replaced by a new one.
  for (const factor of data.all) {
    if (factor.factor_type === "totp" && factor.status === "unverified") {
      await supabase!.auth.mfa.unenroll({ factorId: factor.id });
    }
  }
  const { data: enrolled, error: enrollError } = await supabase!.auth.mfa.enroll({
    factorType: "totp", friendlyName: "Authenticator app",
  });
  if (enrollError) throw enrollError;
  return { kind: "enroll", factorId: enrolled.id, qrCode: enrolled.totp.qr_code, secret: enrolled.totp.secret };
}

/** Sets up an authenticator app, or asks for a code from the one already set up.
 *  Either way, a correct code moves the session to AAL2. */
export function MfaForm({ onVerified, onCancel }: { onVerified: () => void; onCancel?: () => void }) {
  const [step, setStep] = useState<Step>({ kind: "loading" });
  const [code, setCode] = useState("");
  const [error, setError] = useState("");
  const [busy, setBusy] = useState(false);
  const started = useRef(false);

  useEffect(() => {
    // Enrolling creates a factor, so run once even under StrictMode's double effects.
    if (started.current) return;
    started.current = true;
    prepare().then(setStep, (e: unknown) =>
      setStep({ kind: "failed", message: e instanceof Error ? e.message : "Could not start two-factor setup." }));
  }, []);

  async function submit(event: FormEvent) {
    event.preventDefault();
    if (step.kind !== "verify" && step.kind !== "enroll") return;
    setBusy(true);
    setError("");
    const { error: verifyError } = await supabase!.auth.mfa.challengeAndVerify({ factorId: step.factorId, code });
    setBusy(false);
    if (verifyError) {
      setError("That code didn’t work. Enter the current code from your authenticator app.");
      setCode("");
      return;
    }
    onVerified();
  }

  if (step.kind === "loading") return <div className="inline-loading"><Spinner />Preparing…</div>;
  if (step.kind === "failed") return <Notice>{step.message}</Notice>;

  return (
    <form className="stack" onSubmit={submit}>
      {step.kind === "enroll" ? (
        <div className="mfa-enroll">
          <img className="mfa-qr" src={step.qrCode} alt="QR code to add this account to your authenticator app" width={168} height={168} />
          <div className="mfa-enroll-text">
            <p>Scan this code with an authenticator app, such as Google Authenticator, Microsoft Authenticator or 1Password, then enter the 6-digit code it shows.</p>
            <details className="mfa-secret">
              <summary>Can’t scan the code?</summary>
              <p>Enter this key in the app instead:</p>
              <code>{step.secret}</code>
            </details>
          </div>
        </div>
      ) : (
        <p className="form-note">Enter the 6-digit code from your authenticator app.</p>
      )}
      <Field label="Authentication code" inputMode="numeric" autoComplete="one-time-code" pattern="[0-9]{6}"
        maxLength={6} placeholder="123456" value={code} autoFocus required
        onChange={(e) => setCode(e.target.value.replace(/\D/g, ""))} />
      {error && <Notice>{error}</Notice>}
      <div className="form-actions">
        {onCancel && <button type="button" className="btn btn-ghost" onClick={onCancel} disabled={busy}>Cancel</button>}
        <button type="submit" className="btn btn-primary" disabled={busy || code.length !== 6}>
          {busy ? <><Spinner />Verifying…</> : step.kind === "enroll" ? "Turn on" : "Verify"}
        </button>
      </div>
    </form>
  );
}

/** Shown instead of the workspace when the organization requires MFA and this sign-in has not passed it. */
export function MfaRequiredScreen({ message, onVerified, onLogout }: {
  message: string; onVerified: () => void; onLogout: () => void;
}) {
  return (
    <CenteredScreen>
      <span className="screen-icon"><Icon name="lock" size={20} /></span>
      <h1 className="screen-title">Two-factor authentication</h1>
      <p className="screen-subtitle">{message} Use an authenticator app on your phone to finish signing in.</p>
      <div className="mfa-screen-body"><MfaForm onVerified={onVerified} /></div>
      <div className="screen-links">
        <button className="link-btn" type="button" onClick={onLogout}>Sign out</button>
      </div>
    </CenteredScreen>
  );
}
