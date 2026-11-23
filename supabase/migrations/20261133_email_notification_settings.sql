-- Block B (Tasks 4.5b, 4.6): a company's sender name and reply-to address, its
-- wording for the built-in emails, and a catalog of notification kinds with each
-- member's email and in-app choices. Every email comes from the platform address.
BEGIN;

CREATE TABLE public.organization_email_settings (
  organization_id UUID PRIMARY KEY REFERENCES public.organizations(id) ON DELETE CASCADE,
  sender_name     VARCHAR(120) NOT NULL CHECK (sender_name = btrim(sender_name) AND sender_name <> ''
                                              AND sender_name !~ '[\r\n]'),
  reply_to_email  VARCHAR(255) CHECK (reply_to_email = lower(btrim(reply_to_email))),
  updated_by      UUID REFERENCES public.users(id) ON DELETE SET NULL,
  updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE public.organization_email_settings IS 'The display name and reply-to address on a company''s emails. The From address is always the platform''s.';
CREATE TRIGGER trg_00_org_freeze_email_settings BEFORE UPDATE OF organization_id ON public.organization_email_settings
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_email_settings_actor BEFORE INSERT OR UPDATE OF updated_by ON public.organization_email_settings
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('updated_by');
CREATE TRIGGER trg_email_settings_updated_at BEFORE UPDATE ON public.organization_email_settings
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();
ALTER TABLE public.organization_email_settings ENABLE ROW LEVEL SECURITY;
CREATE POLICY email_settings_read ON public.organization_email_settings FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
REVOKE ALL ON public.organization_email_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.organization_email_settings TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.organization_email_settings TO service_role;

CREATE TABLE public.email_template_overrides (
  organization_id  UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  template_key     VARCHAR(40) NOT NULL CHECK (template_key ~ '^[a-z][a-z0-9_]*$'),
  subject_template VARCHAR(500) NOT NULL CHECK (subject_template = btrim(subject_template) AND subject_template <> ''
                                               AND subject_template !~ '[\r\n]'),
  text_template    TEXT NOT NULL CHECK (length(text_template) <= 10000),
  updated_by       UUID REFERENCES public.users(id) ON DELETE SET NULL,
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, template_key)
);
COMMENT ON TABLE public.email_template_overrides IS 'A company''s subject and text for a built-in email. The HTML version is built from the text with values escaped.';
CREATE TRIGGER trg_00_org_freeze_email_templates BEFORE UPDATE OF organization_id ON public.email_template_overrides
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_email_template_actor BEFORE INSERT OR UPDATE OF updated_by ON public.email_template_overrides
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('updated_by');
CREATE TRIGGER trg_email_templates_updated_at BEFORE UPDATE ON public.email_template_overrides
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();
ALTER TABLE public.email_template_overrides ENABLE ROW LEVEL SECURITY;
CREATE POLICY email_templates_read ON public.email_template_overrides FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
REVOKE ALL ON public.email_template_overrides FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.email_template_overrides TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.email_template_overrides TO service_role;

CREATE TABLE public.notification_catalog (
  key              VARCHAR(40) PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  label            VARCHAR(100) NOT NULL,
  description      VARCHAR(300) NOT NULL,
  email_available  BOOLEAN NOT NULL DEFAULT TRUE,
  in_app_available BOOLEAN NOT NULL DEFAULT TRUE,
  email_default    BOOLEAN NOT NULL DEFAULT TRUE,
  in_app_default   BOOLEAN NOT NULL DEFAULT TRUE,
  sort_order       SMALLINT NOT NULL DEFAULT 0
);
COMMENT ON TABLE public.notification_catalog IS 'Kinds of notification a member can turn on or off by channel. Modules add their kinds as they are built.';
ALTER TABLE public.notification_catalog ENABLE ROW LEVEL SECURITY;
CREATE POLICY notification_catalog_read ON public.notification_catalog FOR SELECT TO authenticated USING (TRUE);
REVOKE ALL ON public.notification_catalog FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.notification_catalog TO authenticated, service_role;
GRANT INSERT, UPDATE, DELETE ON public.notification_catalog TO service_role;

INSERT INTO public.notification_catalog
  (key, label, description, email_available, in_app_available, email_default, in_app_default, sort_order)
VALUES
  ('approval_waiting', 'Approval needed', 'A request is waiting for your decision.', TRUE, TRUE, TRUE, TRUE, 10),
  ('approval_finished', 'Approval outcome', 'A request you submitted was approved or rejected.', TRUE, TRUE, TRUE, TRUE, 20),
  ('approval_clarification', 'Clarification requested', 'An approver asked a question about your request.', TRUE, TRUE, TRUE, TRUE, 30),
  ('approval_reminder', 'Approval deadline reminders', 'An approval is due soon or overdue.', TRUE, TRUE, TRUE, TRUE, 40);

CREATE TABLE public.notification_preferences (
  organization_id  UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  user_id          UUID NOT NULL REFERENCES public.users(id) ON DELETE CASCADE,
  notification_key VARCHAR(40) NOT NULL REFERENCES public.notification_catalog(key) ON DELETE CASCADE,
  email_enabled    BOOLEAN,
  in_app_enabled   BOOLEAN,
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (organization_id, user_id, notification_key),
  CONSTRAINT fk_notification_preferences_member FOREIGN KEY (organization_id, user_id)
    REFERENCES public.memberships(organization_id, user_id) ON DELETE CASCADE
);
COMMENT ON TABLE public.notification_preferences IS 'A member''s choice per notification kind and channel. NULL = the catalog default.';
CREATE TRIGGER trg_notification_preferences_updated_at BEFORE UPDATE ON public.notification_preferences
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();
ALTER TABLE public.notification_preferences ENABLE ROW LEVEL SECURITY;
CREATE POLICY notification_preferences_read_own ON public.notification_preferences FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()) AND user_id = auth.uid());
REVOKE ALL ON public.notification_preferences FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.notification_preferences TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.notification_preferences TO service_role;

-- Whether a member gets a notification kind on a channel. NULL when the kind is not
-- in the catalog or the channel is not offered for it.
CREATE OR REPLACE FUNCTION public.fn_notification_enabled(
  p_organization_id UUID, p_user_id UUID, p_key TEXT, p_channel TEXT
) RETURNS BOOLEAN AS $$
  SELECT CASE p_channel
           WHEN 'email' THEN COALESCE(pref.email_enabled, c.email_default)
           WHEN 'in_app' THEN COALESCE(pref.in_app_enabled, c.in_app_default)
         END
    FROM public.notification_catalog c
    LEFT JOIN public.notification_preferences pref
      ON pref.organization_id = p_organization_id AND pref.user_id = p_user_id AND pref.notification_key = c.key
   WHERE c.key = p_key
     AND CASE p_channel WHEN 'email' THEN c.email_available WHEN 'in_app' THEN c.in_app_available ELSE FALSE END;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- A reminder can be turned off on both channels; the worker then retires it.
DO $$
DECLARE v_name TEXT;
BEGIN
  SELECT conname INTO v_name FROM pg_constraint
   WHERE conrelid = 'public.reminders'::regclass AND contype = 'c'
     AND pg_get_constraintdef(oid) LIKE '%channel%' AND pg_get_constraintdef(oid) LIKE '%in_app%';
  IF v_name IS NOT NULL THEN EXECUTE format('ALTER TABLE public.reminders DROP CONSTRAINT %I', v_name); END IF;
END $$;
ALTER TABLE public.reminders ADD CONSTRAINT chk_reminders_channel CHECK (channel IN ('email', 'in_app', 'both', 'none'));

-- The channel a member gets a notification kind on: both, email, in_app or none.
CREATE OR REPLACE FUNCTION public.fn_notification_channel(p_organization_id UUID, p_user_id UUID, p_key TEXT)
RETURNS TEXT AS $$
  SELECT CASE
           WHEN COALESCE(public.fn_notification_enabled(p_organization_id, p_user_id, p_key, 'email'), FALSE)
                AND COALESCE(public.fn_notification_enabled(p_organization_id, p_user_id, p_key, 'in_app'), FALSE) THEN 'both'
           WHEN COALESCE(public.fn_notification_enabled(p_organization_id, p_user_id, p_key, 'email'), FALSE) THEN 'email'
           WHEN COALESCE(public.fn_notification_enabled(p_organization_id, p_user_id, p_key, 'in_app'), FALSE) THEN 'in_app'
           ELSE 'none' END;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Emails to a member follow their choices for the template's notification kind, and
-- may also show in the bell. Other recipients (invitees, vendors) always get the email.
CREATE OR REPLACE FUNCTION public.fn_queue_email(
  p_organization_id UUID, p_recipient_email TEXT, p_recipient_type TEXT, p_email_type TEXT, p_template TEXT,
  p_payload JSONB, p_reference_type TEXT, p_reference_id UUID
) RETURNS UUID AS $$
DECLARE
  v_user  UUID;
  v_title TEXT;
  v_id    UUID;
BEGIN
  IF p_recipient_type = 'user' AND EXISTS (SELECT 1 FROM public.notification_catalog WHERE key = p_template) THEN
    SELECT u.id INTO v_user FROM public.users u
     WHERE lower(u.email) = lower(p_recipient_email)
       AND EXISTS (SELECT 1 FROM public.memberships m
                    WHERE m.organization_id = p_organization_id AND m.user_id = u.id AND m.is_active);
    IF v_user IS NOT NULL THEN
      IF COALESCE(public.fn_notification_enabled(p_organization_id, v_user, p_template, 'in_app'), FALSE) THEN
        v_title := CASE p_template
          WHEN 'approval_waiting' THEN 'Waiting for your approval: '
          WHEN 'approval_finished' THEN initcap(COALESCE(p_payload ->> 'outcome', 'finished')) || ': '
          WHEN 'approval_clarification' THEN 'Clarification requested: '
          ELSE '' END || COALESCE(p_payload ->> 'title', '');
        INSERT INTO public.notifications (organization_id, user_id, title, message, notification_type,
                                          reference_type, reference_id)
        VALUES (p_organization_id, v_user, left(v_title, 255), left(p_payload ->> 'notes', 2000), p_template,
                p_reference_type, p_reference_id);
      END IF;
      IF NOT COALESCE(public.fn_notification_enabled(p_organization_id, v_user, p_template, 'email'), TRUE) THEN
        RETURN NULL;
      END IF;
    END IF;
  END IF;
  INSERT INTO public.email_log (organization_id, recipient_email, recipient_type, email_type, template, payload,
                                reference_type, reference_id)
  VALUES (p_organization_id, p_recipient_email, p_recipient_type, p_email_type, p_template,
          COALESCE(p_payload, '{}'::jsonb), p_reference_type, p_reference_id)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261120's version, with each recipient's channel for approval reminders: the bell
-- entry follows their in-app choice, and the worker sends the email when chosen.
CREATE OR REPLACE FUNCTION public.fn_enqueue_approval_reminders()
RETURNS INTEGER AS $$
  WITH due AS (
    SELECT r.id AS run_id, r.organization_id, r.title, r.submitted_by, s.position, s.approver_role,
           s.approver_user_id, s.approver_project_role_id, r.project_id, s.due_on, s.due_day_type,
           public.fn_org_today(r.organization_id) AS today
      FROM public.approval_runs r
      JOIN public.approval_run_steps s ON s.run_id = r.id AND s.position = r.current_position
     WHERE r.status = 'pending' AND NOT r.awaiting_clarification
       AND s.due_on IS NOT NULL AND s.paused_on IS NULL
  ), kinds AS (
    SELECT d.*,
           CASE WHEN d.today > d.due_on THEN 'approval_overdue'
                WHEN d.due_day_type = 'calendar' AND d.today = d.due_on - 1 THEN 'approval_due'
                WHEN d.due_day_type = 'business' AND d.today < d.due_on
                     AND public.fn_add_business_days(d.organization_id, d.today, 1) = d.due_on THEN 'approval_due'
           END AS kind
      FROM due d
  ), recipients AS (
    SELECT k.*, m.user_id, public.fn_notification_channel(k.organization_id, m.user_id, 'approval_reminder') AS channel
      FROM kinds k
      JOIN public.memberships m ON m.organization_id = k.organization_id AND m.is_active
     WHERE k.kind IS NOT NULL AND m.user_id <> k.submitted_by
       AND public.fn_is_step_approver(k.organization_id, k.approver_role, k.approver_user_id, k.approver_project_role_id,
                                      k.project_id, m.user_id)
  ), queued AS (
    INSERT INTO public.reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                                  due_at, channel, dedupe_key, payload)
    SELECT organization_id, kind, 'user', user_id, 'approval_run', run_id, NOW(), channel,
           CASE kind WHEN 'approval_due' THEN 'approval_due:' || run_id || ':' || position || ':' || due_on || ':' || user_id
                     ELSE 'approval_overdue:' || run_id || ':' || position || ':' || today || ':' || user_id END,
           jsonb_build_object('position', position, 'title', title, 'due_on', due_on,
                              'overdue_days', GREATEST(today - due_on, 0))
      FROM recipients
    ON CONFLICT (organization_id, dedupe_key) DO NOTHING
    RETURNING organization_id, kind, recipient_user_id, entity_id, payload, channel
  ), shown AS (
    INSERT INTO public.notifications (organization_id, user_id, title, notification_type, reference_type, reference_id)
    SELECT organization_id, recipient_user_id,
           left(CASE kind WHEN 'approval_due' THEN 'Approval due tomorrow: '
                          ELSE 'Approval overdue ' || (payload ->> 'overdue_days')
                               || CASE WHEN payload ->> 'overdue_days' = '1' THEN ' day: ' ELSE ' days: ' END END
                || (payload ->> 'title'), 255),
           'approval_reminder', 'approval_run', entity_id
      FROM queued
     WHERE channel IN ('in_app', 'both')
    RETURNING 1
  )
  SELECT count(*)::integer FROM queued;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- Claims due reminders, as before, and gives a member's reminder their current channel.
CREATE OR REPLACE FUNCTION public.fn_claim_due_reminders(p_limit INTEGER DEFAULT 50)
RETURNS TABLE (reminder_id UUID, organization_id UUID, organization_name TEXT, organization_timezone TEXT,
               kind TEXT, channel TEXT, recipient_type TEXT, recipient_email TEXT, recipient_name TEXT,
               entity_type TEXT, entity_id UUID, payload JSONB, attempts INTEGER) AS $$
#variable_conflict use_column
DECLARE
  r       public.reminders;
  v_email TEXT;
  v_name  TEXT;
BEGIN
  UPDATE public.reminders SET status = 'failed', last_error = COALESCE(last_error, 'worker did not report back')
   WHERE status = 'processing' AND locked_at < NOW() - INTERVAL '10 minutes' AND attempts >= max_attempts;

  FOR r IN
    WITH c AS (
      SELECT x.id FROM public.reminders x
       WHERE (x.status = 'pending' AND x.due_at <= NOW())
          OR (x.status = 'processing' AND x.locked_at < NOW() - INTERVAL '10 minutes')
       ORDER BY x.due_at LIMIT GREATEST(p_limit, 1) FOR UPDATE SKIP LOCKED)
    UPDATE public.reminders u SET status = 'processing', locked_at = NOW(), attempts = u.attempts + 1
      FROM c WHERE u.id = c.id RETURNING u.*
  LOOP
    IF NOT public.fn_reminder_is_relevant(r) THEN
      UPDATE public.reminders SET status = 'cancelled', last_error = 'no longer relevant', locked_at = NULL WHERE id = r.id;
      CONTINUE;
    END IF;
    IF r.recipient_type = 'user' THEN
      SELECT u.email, u.full_name INTO v_email, v_name FROM public.users u WHERE u.id = r.recipient_user_id AND u.is_active;
      IF r.kind IN ('approval_due', 'approval_overdue') THEN
        UPDATE public.reminders SET channel = public.fn_notification_channel(r.organization_id, r.recipient_user_id, 'approval_reminder')
         WHERE id = r.id RETURNING * INTO r;
      END IF;
    ELSE
      SELECT vc.email, vc.full_name INTO v_email, v_name FROM public.vendor_contacts vc WHERE vc.id = r.recipient_vendor_contact_id;
    END IF;
    IF v_email IS NULL THEN
      UPDATE public.reminders SET status = 'cancelled', last_error = 'recipient has no email address', locked_at = NULL WHERE id = r.id;
      CONTINUE;
    END IF;
    RETURN QUERY
      SELECT r.id, r.organization_id, o.name::text, o.timezone::text, r.kind::text, r.channel::text,
             r.recipient_type::text, v_email, v_name, r.entity_type::text, r.entity_id, r.payload, r.attempts
        FROM public.organizations o WHERE o.id = r.organization_id;
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- As before, except approval reminders: their bell entry was added when they were
-- queued, so finishing them does not add a second one.
CREATE OR REPLACE FUNCTION public.fn_complete_reminder(
  p_reminder_id UUID, p_success BOOLEAN, p_error TEXT DEFAULT NULL, p_email_log_id UUID DEFAULT NULL
) RETURNS SETOF public.reminders AS $$
DECLARE
  r public.reminders;
BEGIN
  SELECT * INTO r FROM public.reminders WHERE id = p_reminder_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Reminder not found' USING ERRCODE = 'PT404';
  END IF;
  IF r.status <> 'processing' THEN
    RAISE EXCEPTION 'The reminder is not being processed (status: %)', r.status USING ERRCODE = 'PT409';
  END IF;

  IF p_success THEN
    UPDATE public.reminders SET status = 'sent', sent_at = NOW(), locked_at = NULL, last_error = NULL,
           email_log_id = COALESCE(p_email_log_id, email_log_id)
     WHERE id = r.id RETURNING * INTO r;
    IF r.recipient_type = 'user' AND r.channel IN ('in_app', 'both')
       AND r.kind NOT IN ('approval_due', 'approval_overdue') THEN
      INSERT INTO public.notifications (organization_id, user_id, title, message, notification_type, reference_type, reference_id)
      VALUES (r.organization_id, r.recipient_user_id,
              CASE r.kind WHEN 'payment_due' THEN 'Payment due soon' WHEN 'payment_overdue' THEN 'Payment overdue'
                          WHEN 'defect_liability_ending' THEN 'Defect liability period ending'
                          WHEN 'trial_ending' THEN 'Your trial is ending' ELSE 'Reminder' END,
              CASE r.kind
                WHEN 'payment_due'     THEN 'Invoice ' || COALESCE(r.payload ->> 'invoice_number', '') || ' is due on ' || COALESCE(r.payload ->> 'due_date', '')
                WHEN 'payment_overdue' THEN 'Invoice ' || COALESCE(r.payload ->> 'invoice_number', '') || ' is ' || COALESCE(r.payload ->> 'days_overdue', '') || ' day(s) overdue'
                WHEN 'defect_liability_ending' THEN 'A defect liability period ends on ' || COALESCE(r.payload ->> 'ends_on', '')
                WHEN 'trial_ending'    THEN 'Your trial ends on ' || COALESCE(left(r.payload ->> 'trial_ends_at', 10), '')
                ELSE r.kind END,
              'reminder', r.entity_type, r.entity_id);
    END IF;
  ELSIF r.attempts >= r.max_attempts THEN
    UPDATE public.reminders SET status = 'failed', locked_at = NULL, last_error = left(COALESCE(p_error, 'send failed'), 1000)
     WHERE id = r.id RETURNING * INTO r;
  ELSE
    UPDATE public.reminders SET status = 'pending', locked_at = NULL, last_error = left(COALESCE(p_error, 'send failed'), 1000),
           due_at = NOW() + make_interval(mins => r.attempts * r.attempts)
     WHERE id = r.id RETURNING * INTO r;
  END IF;
  RETURN NEXT r;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_notification_enabled(UUID, UUID, TEXT, TEXT),
  public.fn_notification_channel(UUID, UUID, TEXT),
  public.fn_queue_email(UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, UUID),
  public.fn_enqueue_approval_reminders(),
  public.fn_claim_due_reminders(INTEGER),
  public.fn_complete_reminder(UUID, BOOLEAN, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_notification_enabled(UUID, UUID, TEXT, TEXT),
  public.fn_notification_channel(UUID, UUID, TEXT),
  public.fn_queue_email(UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TEXT, UUID),
  public.fn_enqueue_approval_reminders(),
  public.fn_claim_due_reminders(INTEGER),
  public.fn_complete_reminder(UUID, BOOLEAN, TEXT, UUID)
  TO service_role;

COMMIT;
