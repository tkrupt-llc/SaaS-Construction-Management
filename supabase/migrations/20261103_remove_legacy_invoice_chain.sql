BEGIN;

-- Invoices are approved through the approval engine (process 'invoice'), so the
-- fixed pm -> cost_control -> finance chain from the base schema goes:
--   * invoice_approvals, fn_decide_invoice and their triggers
--   * the stage statuses pm_approved and cost_approved: an invoice stays
--     'submitted' while its approval request runs; the request holds the step
--   * memberships.invoice_approval_stages and fn_member_invoice_stages: who
--     approves is set per step on the Approval rules screen
--   * organization_settings.invoice_distinct_approvers: replaced by the
--     approvals.separation_of_duties setting
-- organization_settings.approval_tiers and fn_tier_required_role stay: budgets,
-- transfers and change orders still use them until those modules are rebuilt.
-- The invoice module (Phase 9) sets the invoice's status from the request's
-- outcome through the process's on_finish hook.

-- Nothing is lost: no invoice has been through the old chain.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.invoice_approvals) THEN
    RAISE EXCEPTION 'invoice_approvals has rows; move them to the approval engine before removing the old chain';
  END IF;
END $$;

-- ----------------------------------------------------------------------------
-- 1. The old decision path
-- ----------------------------------------------------------------------------
DROP VIEW public.v_cycle_time_benchmarks;
DROP FUNCTION public.fn_decide_invoice(UUID, UUID, TEXT, TEXT, NUMERIC, TEXT, UUID);
DROP TABLE public.invoice_approvals;
DROP FUNCTION public.fn_invoice_approval_rules();
DROP FUNCTION public.fn_invoice_approval_apply();
DROP FUNCTION public.fn_invoice_approvals_append_only();

-- Approval time now comes from the invoice's approval request.
CREATE VIEW public.v_cycle_time_benchmarks
WITH (security_invoker = true) AS
SELECT
    i.organization_id,
    COUNT(*)                                                                    AS invoices,
    ROUND(AVG(EXTRACT(EPOCH FROM (fa.approved_at - i.submitted_at)) / 86400)::numeric, 1) AS avg_invoice_cycle_days,
    ROUND(AVG(EXTRACT(EPOCH FROM (i.paid_at - fa.approved_at)) / 86400)
          FILTER (WHERE i.paid_at IS NOT NULL)::numeric, 1)                     AS avg_payment_cycle_days
FROM public.invoices i
JOIN LATERAL (
    SELECT MAX(r.finished_at) AS approved_at
      FROM public.approval_runs r
     WHERE r.process_key = 'invoice' AND r.subject_id = i.id AND r.status = 'approved'
) fa ON fa.approved_at IS NOT NULL
WHERE i.deleted_at IS NULL AND i.status IN ('approved_for_payment', 'partially_paid', 'paid')
GROUP BY i.organization_id;
COMMENT ON VIEW public.v_cycle_time_benchmarks IS 'Average days from invoice submission to approval, and from approval to payment, per organization. Reads approval requests, so only those who manage approvals see figures.';
REVOKE ALL ON public.v_cycle_time_benchmarks FROM anon;
GRANT SELECT ON public.v_cycle_time_benchmarks TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Invoice statuses without the stages
-- ----------------------------------------------------------------------------
SELECT set_config('app.invoice_transition', 'on', true);
UPDATE public.invoices SET status = 'submitted' WHERE status IN ('pm_approved', 'cost_approved');
SELECT set_config('app.invoice_transition', 'off', true);

DO $$
DECLARE c TEXT;
BEGIN
  SELECT conname INTO c
    FROM pg_constraint
   WHERE conrelid = 'public.invoices'::regclass AND contype = 'c'
     AND pg_get_constraintdef(oid) LIKE '%pm_approved%';
  EXECUTE format('ALTER TABLE public.invoices DROP CONSTRAINT %I', c);
END $$;
ALTER TABLE public.invoices
  ADD CONSTRAINT chk_invoices_status
    CHECK (status IN ('submitted', 'approved_for_payment', 'partially_paid', 'paid',
                      'rejected', 'revision_requested', 'on_hold', 'cancelled'));
COMMENT ON COLUMN public.invoices.status IS 'submitted = under review: its approval request (approval_runs, process invoice) holds the current step. The outcome sets approved_for_payment, rejected, revision_requested or on_hold.';

-- Status can move only through the approval outcome, payments, or a short list of
-- vendor/back-office actions. A direct UPDATE cannot skip the approval chain.
CREATE OR REPLACE FUNCTION public.fn_invoice_status_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;
  IF COALESCE(current_setting('app.invoice_transition', true), '') = 'on'
     OR COALESCE(current_setting('app.invoice_import', true), '') = 'on' THEN
    RETURN NEW;
  END IF;
  IF (OLD.status = 'revision_requested' AND NEW.status = 'submitted')
     OR (NEW.status = 'cancelled' AND OLD.status IN ('submitted', 'revision_requested', 'on_hold')) THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'Invoice status cannot change from % to % directly: decide its approval request or record a payment',
    OLD.status, NEW.status USING ERRCODE = 'PT409';
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION fn_contract_closeout_checks(p_contract_id UUID)
RETURNS TABLE (check_name TEXT, passed BOOLEAN, detail TEXT) AS $$
  WITH c AS (SELECT * FROM public.contracts WHERE id = p_contract_id),
  co AS (SELECT * FROM public.contract_closeout WHERE contract_id = p_contract_id),
  ms AS (
    SELECT COUNT(*) FILTER (WHERE status NOT IN ('completed', 'cancelled'))                    AS open_ms,
           COUNT(*) FILTER (WHERE status = 'completed' AND certified_amount IS NULL)           AS uncertified
      FROM public.milestones WHERE contract_id = p_contract_id
  ), iv AS (
    SELECT COUNT(*) FILTER (WHERE status IN ('submitted', 'revision_requested', 'on_hold')) AS in_review,
           COALESCE(SUM(approved_payable_amount) FILTER (WHERE status IN ('approved_for_payment', 'partially_paid', 'paid')), 0) AS approved_payable,
           COALESCE(SUM(approved_retention_amount) FILTER (WHERE invoice_type IN ('progress', 'final')
                      AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0)    AS withheld,
           COALESCE(SUM(approved_gross_amount) FILTER (WHERE invoice_type = 'retention_release'
                      AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0)    AS released
      FROM public.invoices WHERE contract_id = p_contract_id AND deleted_at IS NULL
  ), pd AS (
    SELECT COALESCE(SUM(py.amount_paid), 0) AS paid
      FROM public.payments py JOIN public.invoices i ON i.id = py.invoice_id
     WHERE i.contract_id = p_contract_id AND py.status = 'confirmed'
  ), cho AS (
    SELECT COUNT(*) AS pending FROM public.change_orders WHERE contract_id = p_contract_id AND status = 'submitted'
  ), pn AS (
    SELECT COUNT(*) AS open_items FROM public.punch_list_items WHERE contract_id = p_contract_id AND status <> 'verified'
  )
  SELECT 'contract_completed', (SELECT status = 'completed' FROM c),
         'Contract status: ' || COALESCE((SELECT status FROM c), 'not found')
  UNION ALL SELECT 'milestones_done', (SELECT open_ms = 0 FROM ms), (SELECT open_ms FROM ms) || ' milestone(s) still open'
  UNION ALL SELECT 'milestones_certified', (SELECT uncertified = 0 FROM ms), (SELECT uncertified FROM ms) || ' completed milestone(s) not certified'
  UNION ALL SELECT 'invoices_processed', (SELECT in_review = 0 FROM iv), (SELECT in_review FROM iv) || ' invoice(s) still in review'
  UNION ALL SELECT 'approved_invoices_paid', ((SELECT approved_payable FROM iv) - (SELECT paid FROM pd) <= 0),
         'Outstanding payable: ' || ((SELECT approved_payable FROM iv) - (SELECT paid FROM pd))
  UNION ALL SELECT 'retention_released', ((SELECT withheld FROM iv) - (SELECT released FROM iv) <= 0),
         'Retention still held: ' || ((SELECT withheld FROM iv) - (SELECT released FROM iv))
  UNION ALL SELECT 'change_orders_resolved', (SELECT pending = 0 FROM cho), (SELECT pending FROM cho) || ' change order(s) pending'
  UNION ALL SELECT 'punch_list_verified', (SELECT open_items = 0 FROM pn), (SELECT open_items FROM pn) || ' punch item(s) not verified'
  UNION ALL SELECT 'final_amount_confirmed', COALESCE((SELECT final_amount_confirmed FROM co), FALSE), 'Final contract amount confirmation'
  UNION ALL SELECT 'claims_resolved',        COALESCE((SELECT claims_resolved FROM co), FALSE),        'All claims resolved'
  UNION ALL SELECT 'documents_complete',     COALESCE((SELECT documents_complete FROM co), FALSE),     'Required documents submitted'
  UNION ALL SELECT 'warranty_received',      COALESCE((SELECT warranty_received FROM co), FALSE),      'Warranty documents received';
$$ LANGUAGE sql STABLE;

-- ----------------------------------------------------------------------------
-- 3. Per-member invoice stages
-- ----------------------------------------------------------------------------
DROP VIEW public.v_my_organizations;
DROP FUNCTION public.fn_my_organizations(UUID);
DROP FUNCTION public.fn_resolve_organization_context(UUID, UUID);
DROP FUNCTION public.fn_member_invoice_stages(UUID, UUID);
ALTER TABLE public.memberships DROP COLUMN invoice_approval_stages;

-- Organizations the signed-in user can work in (clients read this view).
CREATE OR REPLACE VIEW v_my_organizations
WITH (security_invoker = true) AS
SELECT o.id AS organization_id, o.name, o.slug, o.timezone, m.role,
       COALESCE(c.active_organization_id = o.id, FALSE) AS is_active_context
  FROM memberships m
  JOIN organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
  LEFT JOIN user_organization_context c ON c.user_id = m.user_id
 WHERE m.user_id = auth.uid() AND m.is_active;
COMMENT ON VIEW v_my_organizations IS 'The signed-in user''s organizations with role, and which one is the active context.';

-- Same for any user (backend, right after sign-in).
CREATE OR REPLACE FUNCTION fn_my_organizations(p_user_id UUID)
RETURNS TABLE (organization_id UUID, name TEXT, slug TEXT, timezone TEXT, role TEXT,
               is_active_context BOOLEAN) AS $$
  SELECT o.id, o.name::text, o.slug::text, o.timezone::text, m.role::text,
         COALESCE(c.active_organization_id = o.id, FALSE)
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
    LEFT JOIN public.user_organization_context c ON c.user_id = m.user_id
   WHERE m.user_id = p_user_id AND m.is_active
   ORDER BY o.name;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Every request starts here: who is this user acting for, in which role, on which plan.
-- p_requested_org = the organization the client asked for (header / path); NULL = use
-- the stored active organization, or the only membership. More than one -> PT422.
CREATE OR REPLACE FUNCTION fn_resolve_organization_context(p_user_id UUID, p_requested_org UUID DEFAULT NULL)
RETURNS TABLE (organization_id UUID, organization_name TEXT, timezone TEXT, role TEXT,
               plan_code TEXT, subscription_status TEXT, is_entitled BOOLEAN) AS $$
#variable_conflict use_column
DECLARE
  v_org   UUID := p_requested_org;
  v_n     INTEGER;
  v_ids   UUID[];
  v_org_status TEXT;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'A user is required' USING ERRCODE = 'PT403';
  END IF;

  IF v_org IS NULL THEN
    SELECT c.active_organization_id INTO v_org FROM public.user_organization_context c WHERE c.user_id = p_user_id;
    IF v_org IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.memberships m JOIN public.organizations o ON o.id = m.organization_id
          WHERE m.user_id = p_user_id AND m.organization_id = v_org AND m.is_active
            AND o.status = 'active' AND o.deleted_at IS NULL) THEN
      v_org := NULL;
    END IF;
  END IF;

  IF v_org IS NULL THEN
    SELECT COUNT(*), array_agg(m.organization_id)
      INTO v_n, v_ids
      FROM public.memberships m JOIN public.organizations o ON o.id = m.organization_id
     WHERE m.user_id = p_user_id AND m.is_active AND o.status = 'active' AND o.deleted_at IS NULL;
    IF v_n = 0 THEN
      RAISE EXCEPTION 'The user has no active organization' USING ERRCODE = 'PT403';
    ELSIF v_n > 1 THEN
      RAISE EXCEPTION 'Select an organization to continue' USING ERRCODE = 'PT422';
    END IF;
    v_org := v_ids[1];
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.memberships m
                  WHERE m.user_id = p_user_id AND m.organization_id = v_org AND m.is_active) THEN
    RAISE EXCEPTION 'The user is not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  SELECT o.status INTO v_org_status FROM public.organizations o WHERE o.id = v_org AND o.deleted_at IS NULL;
  IF v_org_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'The organization is suspended' USING ERRCODE = 'PT403';
  END IF;

  RETURN QUERY
  SELECT o.id, o.name::text, o.timezone::text, m.role::text,
         e.plan_code::text, e.subscription_status::text, COALESCE(e.is_entitled, FALSE)
    FROM public.organizations o
    JOIN public.memberships m ON m.organization_id = o.id AND m.user_id = p_user_id
    LEFT JOIN public.v_organization_entitlements e ON e.organization_id = o.id
   WHERE o.id = v_org;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON public.v_my_organizations FROM anon;
GRANT SELECT ON public.v_my_organizations TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.fn_my_organizations(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_resolve_organization_context(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_my_organizations(UUID), public.fn_resolve_organization_context(UUID, UUID)
  TO service_role;

-- Payment reminders went to admins and finance-stage holders; now to admins
-- (the payments module adds a permission for them).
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

  RETURN v_total;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ----------------------------------------------------------------------------
-- 4. The old "one person, one stage" switch
-- ----------------------------------------------------------------------------
ALTER TABLE public.organization_settings DROP COLUMN invoice_distinct_approvers;

COMMIT;
