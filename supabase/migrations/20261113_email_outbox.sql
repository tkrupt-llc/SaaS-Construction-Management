BEGIN;

-- Email service (Phase 4, Task 4.5a). email_log becomes an outbox: the action
-- that causes an email queues a row (template + its values), and the backend
-- worker claims due rows, renders and sends them, and records the outcome,
-- retrying a failed send with a growing delay up to 5 attempts.
-- Approval emails come from a trigger on the approval history, so requests
-- started by future modules send them too, without changing the engine.

DO $$
DECLARE
  v_name TEXT;
BEGIN
  SELECT conname INTO v_name FROM pg_constraint
   WHERE conrelid = 'public.email_log'::regclass AND contype = 'c'
     AND pg_get_constraintdef(oid) LIKE '%bid_invitation%' AND pg_get_constraintdef(oid) LIKE '%general%';
  EXECUTE format('ALTER TABLE public.email_log DROP CONSTRAINT %I', v_name);
  SELECT conname INTO v_name FROM pg_constraint
   WHERE conrelid = 'public.email_log'::regclass AND contype = 'c'
     AND pg_get_constraintdef(oid) LIKE '%vendor_contact%';
  EXECUTE format('ALTER TABLE public.email_log DROP CONSTRAINT %I', v_name);
END $$;

ALTER TABLE public.email_log
  ADD CONSTRAINT chk_email_log_type
    CHECK (email_type IN ('bid_invitation', 'bid_reminder', 'award_notification', 'decline_notification',
                          'milestone_alert', 'general', 'invitation', 'approval_waiting', 'approval_finished',
                          'approval_clarification')),
  ADD CONSTRAINT chk_email_log_recipient_type CHECK (recipient_type IN ('vendor_contact', 'user', 'invitee')),
  ADD COLUMN template        VARCHAR(40),
  ADD COLUMN payload         JSONB        NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(payload) = 'object'),
  ADD COLUMN next_attempt_at TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  ADD COLUMN locked_at       TIMESTAMPTZ;
CREATE INDEX idx_email_log_due ON public.email_log (next_attempt_at) WHERE status = 'queued';
COMMENT ON COLUMN public.email_log.template IS 'Which email the worker renders (app/email/templates.py).';
COMMENT ON COLUMN public.email_log.payload IS 'The values the template fills in. An invitation''s accept_url holds the raw invite token, so it is removed once the email is sent or given up.';

CREATE OR REPLACE FUNCTION public.fn_queue_email(
  p_organization_id UUID, p_recipient_email TEXT, p_recipient_type TEXT, p_email_type TEXT, p_template TEXT,
  p_payload JSONB, p_reference_type TEXT, p_reference_id UUID
)
RETURNS UUID AS $$
  INSERT INTO public.email_log (organization_id, recipient_email, recipient_type, email_type, template, payload,
                                reference_type, reference_id)
  VALUES (p_organization_id, p_recipient_email, p_recipient_type, p_email_type, p_template,
          COALESCE(p_payload, '{}'::jsonb), p_reference_type, p_reference_id)
  RETURNING id;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- Due emails for the worker, locked so two workers never send the same one; a
-- lock older than 10 minutes (a worker that died) is taken over.
CREATE OR REPLACE FUNCTION public.fn_claim_emails(p_limit INTEGER, p_organization_id UUID DEFAULT NULL)
RETURNS SETOF public.email_log AS $$
  UPDATE public.email_log e SET locked_at = NOW()
   WHERE e.id IN (SELECT id FROM public.email_log
                   WHERE status = 'queued' AND next_attempt_at <= NOW()
                     AND (locked_at IS NULL OR locked_at < NOW() - INTERVAL '10 minutes')
                     AND (p_organization_id IS NULL OR organization_id = p_organization_id)
                   ORDER BY created_at LIMIT p_limit FOR UPDATE SKIP LOCKED)
  RETURNING e.*;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_complete_email(
  p_id UUID, p_ok BOOLEAN, p_subject TEXT, p_provider_message_id TEXT, p_error TEXT
)
RETURNS VOID AS $$
  UPDATE public.email_log SET
    status = CASE WHEN p_ok THEN 'sent' WHEN retry_count + 1 >= 5 THEN 'failed' ELSE 'queued' END,
    subject = COALESCE(left(p_subject, 500), subject),
    sent_at = CASE WHEN p_ok THEN NOW() ELSE sent_at END,
    provider_message_id = CASE WHEN p_ok THEN p_provider_message_id ELSE provider_message_id END,
    retry_count = CASE WHEN p_ok THEN retry_count ELSE retry_count + 1 END,
    error_message = CASE WHEN p_ok THEN NULL ELSE left(p_error, 2000) END,
    next_attempt_at = CASE WHEN p_ok THEN next_attempt_at
                           ELSE NOW() + make_interval(mins => power(2, retry_count)::INTEGER) END,
    locked_at = NULL,
    payload = CASE WHEN p_ok OR retry_count + 1 >= 5 THEN payload - 'accept_url' ELSE payload END
   WHERE id = p_id;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- Approval emails: a request waiting on a step emails everyone who can decide
-- it (never the submitter); a finished request and a clarification request
-- email the submitter.
CREATE OR REPLACE FUNCTION public.fn_approval_decision_emails()
RETURNS TRIGGER AS $$
DECLARE
  v_run     public.approval_runs;
  v_step    public.approval_run_steps;
  v_payload JSONB;
  v_to      TEXT;
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = NEW.run_id;
  SELECT jsonb_build_object(
           'organization_name', o.name, 'currency', o.currency, 'title', v_run.title, 'process_label', p.label,
           'amount', v_run.current_amount, 'run_id', v_run.id,
           'submitter_name', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = v_run.submitted_by))
    INTO v_payload
    FROM public.organizations o, public.approval_processes p
   WHERE o.id = NEW.organization_id AND p.key = v_run.process_key;

  IF NEW.action IN ('submitted', 'approved', 'partial_approved', 'amount_adjusted', 'reassigned')
     AND v_run.status = 'pending' AND v_run.current_position IS NOT NULL THEN
    SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = v_run.id AND position = v_run.current_position;
    IF FOUND THEN
      PERFORM public.fn_queue_email(NEW.organization_id, u.email, 'user', 'approval_waiting', 'approval_waiting',
                                    v_payload || jsonb_build_object('step_name', v_step.name), 'approval_runs', v_run.id)
         FROM public.memberships m JOIN public.users u ON u.id = m.user_id
        WHERE m.organization_id = NEW.organization_id AND m.is_active AND m.user_id <> v_run.submitted_by
          AND public.fn_is_step_approver(NEW.organization_id, v_step.approver_role, v_step.approver_user_id, m.user_id);
    END IF;
  ELSIF NEW.action IN ('approved', 'partial_approved', 'amount_adjusted', 'auto_approved', 'rejected')
        AND v_run.status IN ('approved', 'rejected') THEN
    SELECT email INTO v_to FROM public.users WHERE id = v_run.submitted_by;
    PERFORM public.fn_queue_email(NEW.organization_id, v_to, 'user', 'approval_finished', 'approval_finished',
                                  v_payload || jsonb_build_object('outcome', v_run.status, 'notes', NEW.notes),
                                  'approval_runs', v_run.id);
  ELSIF NEW.action = 'clarification_requested' THEN
    SELECT email INTO v_to FROM public.users WHERE id = v_run.submitted_by;
    PERFORM public.fn_queue_email(NEW.organization_id, v_to, 'user', 'approval_clarification', 'approval_clarification',
                                  v_payload || jsonb_build_object('notes', NEW.notes), 'approval_runs', v_run.id);
  END IF;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_approval_decisions_emails
  AFTER INSERT ON public.approval_decisions
  FOR EACH ROW EXECUTE FUNCTION public.fn_approval_decision_emails();

REVOKE ALL ON FUNCTION public.fn_queue_email(UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_claim_emails(INTEGER, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_complete_email(UUID, BOOLEAN, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_approval_decision_emails() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_queue_email(UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_claim_emails(INTEGER, UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_complete_email(UUID, BOOLEAN, TEXT, TEXT, TEXT) TO service_role;

COMMIT;
