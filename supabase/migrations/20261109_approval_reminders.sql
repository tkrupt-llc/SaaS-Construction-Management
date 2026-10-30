BEGIN;

-- Approval reminders (Phase 4): the day before a step is due (the business day
-- before, for business-day steps), then every day while it is overdue, to
-- everyone who may decide it today (role holders or the named approver, plus
-- delegates), never the submitter. Each is queued in reminders (channel both,
-- for the email service to come) and shown in-app at once through
-- notifications. Not gated by reminders_enabled or a plan feature: the step's
-- time limit is the opt-in. Pending reminders are cancelled when the request
-- finishes or is reassigned.

DO $$
DECLARE
  v_name TEXT;
BEGIN
  SELECT conname INTO v_name FROM pg_constraint
   WHERE conrelid = 'public.reminders'::regclass AND contype = 'c'
     AND pg_get_constraintdef(oid) LIKE '%trial_ending%' AND pg_get_constraintdef(oid) LIKE '%kind%';
  EXECUTE format('ALTER TABLE public.reminders DROP CONSTRAINT %I', v_name);
END $$;
ALTER TABLE public.reminders ADD CONSTRAINT chk_reminders_kind
  CHECK (kind IN ('bid_deadline', 'payment_due', 'payment_overdue', 'defect_liability_ending', 'trial_ending',
                  'approval_due', 'approval_overdue'));

CREATE OR REPLACE FUNCTION public.fn_enqueue_approval_reminders()
RETURNS INTEGER AS $$
  WITH due AS (
    SELECT r.id AS run_id, r.organization_id, r.title, r.submitted_by, s.position, s.approver_role,
           s.approver_user_id, s.due_on, s.due_day_type, public.fn_org_today(r.organization_id) AS today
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
    SELECT k.*, m.user_id
      FROM kinds k
      JOIN public.memberships m ON m.organization_id = k.organization_id AND m.is_active
     WHERE k.kind IS NOT NULL AND m.user_id <> k.submitted_by
       AND public.fn_is_step_approver(k.organization_id, k.approver_role, k.approver_user_id, m.user_id)
  ), queued AS (
    INSERT INTO public.reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                                  due_at, channel, dedupe_key, payload)
    SELECT organization_id, kind, 'user', user_id, 'approval_run', run_id, NOW(), 'both',
           CASE kind WHEN 'approval_due' THEN 'approval_due:' || run_id || ':' || position || ':' || due_on || ':' || user_id
                     ELSE 'approval_overdue:' || run_id || ':' || position || ':' || today || ':' || user_id END,
           jsonb_build_object('position', position, 'title', title, 'due_on', due_on,
                              'overdue_days', GREATEST(today - due_on, 0))
      FROM recipients
    ON CONFLICT (organization_id, dedupe_key) DO NOTHING
    RETURNING organization_id, kind, recipient_user_id, entity_id, payload
  ), shown AS (
    INSERT INTO public.notifications (organization_id, user_id, title, notification_type, reference_type, reference_id)
    SELECT organization_id, recipient_user_id,
           left(CASE kind WHEN 'approval_due' THEN 'Approval due tomorrow: '
                          ELSE 'Approval overdue ' || (payload ->> 'overdue_days')
                               || CASE WHEN payload ->> 'overdue_days' = '1' THEN ' day: ' ELSE ' days: ' END END
                || (payload ->> 'title'), 255),
           'approval_reminder', 'approval_run', entity_id
      FROM queued
    RETURNING 1
  )
  SELECT count(*)::integer FROM shown;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- Pending approval reminders that no longer apply (the request finished, or its
-- step moved to someone else).
CREATE OR REPLACE FUNCTION public.fn_cancel_approval_reminders(p_run_id UUID)
RETURNS VOID AS $$
  UPDATE public.reminders SET status = 'cancelled'
   WHERE entity_type = 'approval_run' AND entity_id = p_run_id AND status = 'pending';
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_enqueue_reminders()
RETURNS INTEGER AS $$
DECLARE
  v_total INTEGER := 0;
  v_n     INTEGER;
BEGIN
  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_vendor_contact_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT bi.organization_id, 'bid_deadline', 'vendor_contact', bi.vendor_contact_id, 'bid_invitation', bi.id,
         bp.deadline - make_interval(days => d.n), 'bid_deadline:' || bi.id || ':' || d.n,
         jsonb_build_object('days_before', d.n, 'deadline', bp.deadline, 'bid_package_id', bp.id)
    FROM bid_invitations bi
    JOIN bid_packages bp ON bp.id = bi.bid_package_id AND bp.status = 'open'
    JOIN organization_settings s ON s.organization_id = bi.organization_id AND s.reminders_enabled
    CROSS JOIN LATERAL unnest(s.reminder_days_before) AS d(n)
   WHERE bi.status IN ('sent', 'opened') AND bi.vendor_contact_id IS NOT NULL
     AND bp.deadline > NOW()
     AND bp.deadline - make_interval(days => d.n) <= NOW()
     AND bp.deadline - make_interval(days => d.n) >  NOW() - INTERVAL '1 day'
     AND fn_org_has_feature(bi.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT i.organization_id, 'payment_due', 'user', m.user_id, 'invoice', i.id, NOW(),
         'payment_due:' || i.id || ':' || m.user_id,
         jsonb_build_object('invoice_number', i.invoice_number, 'due_date', i.due_date,
                            'amount', i.approved_payable_amount, 'currency', i.currency)
    FROM invoices i
    JOIN organization_settings s ON s.organization_id = i.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = i.organization_id AND m.is_active
                      AND m.role = 'admin'
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL AND i.due_date IS NOT NULL
     AND i.due_date BETWEEN fn_org_today(i.organization_id) AND fn_org_today(i.organization_id) + s.payment_due_warning_days
     AND fn_org_has_feature(i.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT i.organization_id, 'payment_overdue', 'user', m.user_id, 'invoice', i.id, NOW(),
         'payment_overdue:' || i.id || ':' || m.user_id || ':' || to_char(fn_org_today(i.organization_id), 'IYYY-IW'),
         jsonb_build_object('invoice_number', i.invoice_number, 'due_date', i.due_date,
                            'days_overdue', fn_org_today(i.organization_id) - i.due_date,
                            'amount', i.approved_payable_amount, 'currency', i.currency)
    FROM invoices i
    JOIN organization_settings s ON s.organization_id = i.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = i.organization_id AND m.is_active
                      AND m.role = 'admin'
   WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL AND i.due_date IS NOT NULL
     AND i.due_date < fn_org_today(i.organization_id)
     AND fn_org_has_feature(i.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, dedupe_key, payload)
  SELECT k.organization_id, 'defect_liability_ending', 'user', m.user_id, 'contract_closeout', k.id, NOW(),
         'defect_liability_ending:' || k.id || ':' || m.user_id,
         jsonb_build_object('contract_id', k.contract_id, 'ends_on', k.defect_liability_end_date)
    FROM contract_closeout k
    JOIN organization_settings s ON s.organization_id = k.organization_id AND s.reminders_enabled
    JOIN memberships m ON m.organization_id = k.organization_id AND m.is_active AND m.role = 'admin'
   WHERE k.status = 'open' AND k.defect_liability_end_date IS NOT NULL
     AND k.defect_liability_end_date BETWEEN fn_org_today(k.organization_id)
                                         AND fn_org_today(k.organization_id) + s.defect_liability_warning_days
     AND fn_org_has_feature(k.organization_id, 'automated_reminders')
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  INSERT INTO reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                         due_at, channel, dedupe_key, payload)
  SELECT sub.organization_id, 'trial_ending', 'user', m.user_id, 'subscription', sub.id, NOW(), 'both',
         'trial_ending:' || sub.id || ':' || m.user_id,
         jsonb_build_object('trial_ends_at', sub.trial_ends_at)
    FROM subscriptions sub
    JOIN memberships m ON m.organization_id = sub.organization_id AND m.is_active AND m.role = 'admin'
   WHERE sub.status = 'trialing' AND sub.trial_ends_at > NOW() AND sub.trial_ends_at <= NOW() + INTERVAL '3 days'
  ON CONFLICT (organization_id, dedupe_key) DO NOTHING;
  GET DIAGNOSTICS v_n = ROW_COUNT; v_total := v_total + v_n;

  v_total := v_total + public.fn_enqueue_approval_reminders();

  RETURN v_total;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION fn_reminder_is_relevant(r reminders)
RETURNS BOOLEAN AS $$
DECLARE
  v_ok BOOLEAN := FALSE;
BEGIN
  IF r.kind = 'bid_deadline' THEN
    SELECT (bi.status IN ('sent', 'opened') AND bp.status = 'open' AND bp.deadline > NOW()) INTO v_ok
      FROM public.bid_invitations bi JOIN public.bid_packages bp ON bp.id = bi.bid_package_id
     WHERE bi.id = r.entity_id;
  ELSIF r.kind IN ('payment_due', 'payment_overdue') THEN
    SELECT (i.status IN ('approved_for_payment', 'partially_paid') AND i.deleted_at IS NULL) INTO v_ok
      FROM public.invoices i WHERE i.id = r.entity_id;
  ELSIF r.kind = 'defect_liability_ending' THEN
    SELECT (k.status = 'open') INTO v_ok FROM public.contract_closeout k WHERE k.id = r.entity_id;
  ELSIF r.kind IN ('approval_due', 'approval_overdue') THEN
    -- Still at that step, clock running, and fresh: a reminder more than a day
    -- old is not sent late (so turning email on does not send a backlog).
    SELECT (ar.status = 'pending' AND NOT ar.awaiting_clarification
            AND ar.current_position = (r.payload ->> 'position')::smallint AND s.paused_on IS NULL
            AND r.created_at > NOW() - INTERVAL '1 day') INTO v_ok
      FROM public.approval_runs ar
      JOIN public.approval_run_steps s ON s.run_id = ar.id AND s.position = ar.current_position
     WHERE ar.id = r.entity_id;
  ELSIF r.kind = 'trial_ending' THEN
    SELECT (s.status = 'trialing' AND s.trial_ends_at > NOW()) INTO v_ok FROM public.subscriptions s WHERE s.id = r.entity_id;
  END IF;
  RETURN COALESCE(v_ok, FALSE);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_approval_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  v_hook REGPROCEDURE;
BEGIN
  PERFORM public.fn_cancel_approval_reminders(p_run_id);
  SELECT p.on_finish INTO v_hook
    FROM public.approval_runs r JOIN public.approval_processes p ON p.key = r.process_key
   WHERE r.id = p_run_id;
  IF v_hook IS NOT NULL THEN
    EXECUTE format('SELECT %s($1)', v_hook::oid::regproc) USING p_run_id;
  END IF;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_reassign_approval(
  p_organization_id UUID, p_run_id UUID, p_to_user UUID, p_reason TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run   public.approval_runs;
  v_sod   BOOLEAN;
  v_today DATE;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;
  IF p_to_user IS NULL OR NOT EXISTS (SELECT 1 FROM public.memberships
                                       WHERE organization_id = p_organization_id AND user_id = p_to_user AND is_active) THEN
    RAISE EXCEPTION 'Choose an active member to approve this step' USING ERRCODE = 'PT422';
  END IF;
  IF btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason for moving the request' USING ERRCODE = 'PT422';
  END IF;
  v_sod := COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  IF v_sod AND p_to_user = v_run.submitted_by THEN
    RAISE EXCEPTION 'The submitter cannot approve their own request' USING ERRCODE = 'PT403';
  END IF;

  -- A fresh clock for the new approver; it stays stopped while the request is
  -- on hold or waiting for a clarification answer.
  v_today := public.fn_org_today(p_organization_id);
  UPDATE public.approval_run_steps
     SET approver_role = NULL, approver_user_id = p_to_user,
         due_on = public.fn_approval_due_on(p_organization_id, v_today, due_days, due_day_type),
         paused_on = CASE WHEN v_run.status = 'on_hold' OR v_run.awaiting_clarification THEN v_today END
   WHERE run_id = p_run_id AND position = v_run.current_position;
  PERFORM public.fn_cancel_approval_reminders(p_run_id);
  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, notes, actor, assigned_to)
  VALUES (p_organization_id, p_run_id, v_run.current_position, 'reassigned', btrim(p_reason), p_actor, p_to_user);
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_enqueue_approval_reminders() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_cancel_approval_reminders(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_enqueue_approval_reminders() TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_cancel_approval_reminders(UUID) TO service_role;

COMMIT;
