-- Task 8.9 with the small 8.10 (option B, agreed 2026-11-27): someone who runs bidding asks
-- to award an opened bid; it goes through the approval engine (process 'award'). Once
-- approved the package is awarded, the vendor is told, and (if chosen) the other bidders
-- are told they were not selected, without names or prices. A reason is needed when the
-- bid is not the lowest. The unused awards table, tied to tasks, now points at the package.
BEGIN;

-- ---------------------------------------------------------------------------
-- Awards
-- ---------------------------------------------------------------------------
DROP INDEX public.idx_awards_one_active_per_task;
DROP POLICY org_read ON public.awards;                -- read through the API, like the bids
DROP TRIGGER trg_00_org_inherit ON public.awards;
DROP TRIGGER trg_awards_enforce_consistency ON public.awards;

ALTER TABLE public.awards
  ALTER COLUMN task_id DROP NOT NULL,
  ALTER COLUMN awarded_at DROP NOT NULL,
  ALTER COLUMN awarded_at DROP DEFAULT,
  ADD COLUMN bid_package_id UUID NOT NULL REFERENCES public.bid_packages(id) ON DELETE RESTRICT,
  ADD COLUMN reason         TEXT CHECK (length(reason) <= 5000),
  ADD COLUMN notify_others  BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN run_id         UUID REFERENCES public.approval_runs(id) ON DELETE RESTRICT,
  DROP CONSTRAINT awards_status_check,
  ADD CONSTRAINT awards_status_check CHECK (status IN ('in_review', 'awarded', 'rejected', 'withdrawn', 'cancelled'));
ALTER TABLE public.awards ALTER COLUMN status SET DEFAULT 'in_review';
COMMENT ON TABLE public.awards IS 'A request to award a bid package to one bid, and its outcome. At most one in review or awarded per package.';
COMMENT ON COLUMN public.awards.awarded_by IS 'Who asked for the award.';
COMMENT ON COLUMN public.awards.awarded_at IS 'When the award was approved.';
COMMENT ON COLUMN public.awards.notify_others IS 'Tell the other bidders they were not selected once the award is approved.';

CREATE UNIQUE INDEX idx_awards_one_per_package ON public.awards (bid_package_id) WHERE status IN ('in_review', 'awarded');
CREATE INDEX idx_awards_bid_package ON public.awards (bid_package_id);

CREATE TRIGGER trg_00_org_inherit BEFORE INSERT OR UPDATE OF organization_id, bid_package_id ON public.awards
  FOR EACH ROW EXECUTE FUNCTION public.fn_inherit_organization('bid_packages', 'bid_package_id');

CREATE OR REPLACE FUNCTION public.fn_enforce_award_consistency()
RETURNS TRIGGER AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                  WHERE s.id = NEW.bid_submission_id AND s.vendor_id = NEW.vendor_id AND i.bid_package_id = NEW.bid_package_id) THEN
    RAISE EXCEPTION 'The award does not match its bid';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
CREATE TRIGGER trg_awards_enforce_consistency BEFORE INSERT OR UPDATE OF vendor_id, bid_submission_id, bid_package_id ON public.awards
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_award_consistency();

ALTER TABLE public.bid_packages
  DROP CONSTRAINT bid_packages_status_check,
  ADD CONSTRAINT bid_packages_status_check CHECK (status IN ('draft', 'open', 'closed', 'evaluating', 'awarded', 'cancelled'));

-- The package's latest award request, or NULL.
CREATE OR REPLACE FUNCTION public.fn_bid_award(p_package_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object('id', a.id, 'status', a.status, 'bid_id', a.bid_submission_id, 'vendor_id', a.vendor_id,
                            'vendor_name', d.company_name, 'amount', a.award_amount, 'reason', a.reason, 'run_id', a.run_id,
                            'notify_others', a.notify_others, 'requested_at', a.created_at, 'awarded_at', a.awarded_at)
    FROM public.awards a JOIN public.vendors d ON d.id = a.vendor_id
   WHERE a.bid_package_id = p_package_id
   ORDER BY a.created_at DESC, a.id
   LIMIT 1;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_request_award(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_submission_id UUID, p_reason TEXT,
  p_notify_others BOOLEAN, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v      public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
  s      public.bid_submissions;
  v_low  NUMERIC;
  v_id   UUID := gen_random_uuid();
  v_run  UUID;
  v_name TEXT;
BEGIN
  IF v.status <> 'evaluating' THEN
    RAISE EXCEPTION 'Open the bids before choosing one' USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.awards WHERE bid_package_id = v.id AND status IN ('in_review', 'awarded')) THEN
    RAISE EXCEPTION 'This package already has an award waiting for approval' USING ERRCODE = 'PT409';
  END IF;
  SELECT s2.* INTO s FROM public.bid_submissions s2 JOIN public.bid_invitations i ON i.id = s2.bid_invitation_id
   WHERE s2.id = p_submission_id AND i.bid_package_id = v.id AND NOT s2.is_superseded AND NOT s2.is_draft;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Bid not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT min(s2.total_amount) INTO v_low FROM public.bid_submissions s2 JOIN public.bid_invitations i ON i.id = s2.bid_invitation_id
   WHERE i.bid_package_id = v.id AND NOT s2.is_superseded AND NOT s2.is_draft;
  IF s.total_amount > v_low AND btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'This is not the lowest bid. Say why you chose it.' USING ERRCODE = 'PT422';
  END IF;
  SELECT company_name INTO v_name FROM public.vendors WHERE id = s.vendor_id;

  INSERT INTO public.awards (id, organization_id, bid_package_id, bid_submission_id, vendor_id, awarded_by, award_amount,
                             reason, notify_others, status)
  VALUES (v_id, p_organization_id, v.id, s.id, s.vendor_id, p_actor, s.total_amount,
          NULLIF(btrim(COALESCE(p_reason, '')), ''), COALESCE(p_notify_others, TRUE), 'in_review');
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'bid.award_requested', 'bid_package', v.id,
          jsonb_build_object('award_id', v_id, 'vendor_id', s.vendor_id, 'amount', s.total_amount));
  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'award', v_id, p_project_id, left('Award ' || v.name || ' to ' || v_name, 200), s.total_amount, p_actor);
  UPDATE public.awards SET run_id = v_run WHERE id = v_id;
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of the award process.
CREATE OR REPLACE FUNCTION public.fn_award_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  r public.approval_runs;
  a public.awards;
BEGIN
  SELECT * INTO r FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO a FROM public.awards WHERE id = r.subject_id FOR UPDATE;
  IF NOT FOUND OR a.status <> 'in_review' THEN
    RETURN;
  END IF;
  IF r.status <> 'approved' THEN
    UPDATE public.awards SET status = CASE WHEN r.status = 'rejected' THEN 'rejected' ELSE 'withdrawn' END WHERE id = a.id;
    RETURN;
  END IF;

  UPDATE public.awards SET status = 'awarded', awarded_at = NOW() WHERE id = a.id;
  UPDATE public.bid_packages SET status = 'awarded' WHERE id = a.bid_package_id;
  INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
  VALUES (a.organization_id, 'bid.awarded', 'bid_package', a.bid_package_id,
          jsonb_build_object('award_id', a.id, 'vendor_id', a.vendor_id, 'amount', a.award_amount));

  -- The winner hears the amount; the others hear only that they were not selected.
  PERFORM public.fn_queue_email(a.organization_id, c.email, 'vendor_contact', 'award_notification', 'bid_awarded',
            jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', p.name,
                               'project_name', pr.name, 'amount', a.award_amount,
                               'currency', (SELECT b.currency FROM public.budgets b WHERE b.project_id = p.project_id AND b.status = 'approved')),
            'bid_invitations', i.id)
     FROM public.bid_submissions s
     JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
     JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id
     JOIN public.bid_packages p ON p.id = i.bid_package_id
     JOIN public.projects pr ON pr.id = p.project_id
     JOIN public.organizations o ON o.id = a.organization_id
    WHERE s.id = a.bid_submission_id;
  IF a.notify_others THEN
    PERFORM public.fn_queue_email(a.organization_id, c.email, 'vendor_contact', 'decline_notification', 'bid_not_selected',
              jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', p.name, 'project_name', pr.name),
              'bid_invitations', i.id)
       FROM public.bid_invitations i
       JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id
       JOIN public.bid_packages p ON p.id = i.bid_package_id
       JOIN public.projects pr ON pr.id = p.project_id
       JOIN public.organizations o ON o.id = a.organization_id
      WHERE i.bid_package_id = a.bid_package_id AND i.vendor_id <> a.vendor_id
        AND EXISTS (SELECT 1 FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id AND NOT s.is_draft);
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

UPDATE public.approval_processes SET on_finish = 'public.fn_award_finished(uuid)'::regprocedure WHERE key = 'award';

-- ---------------------------------------------------------------------------
-- Redefined to show the award, block cancelling during review, and explain awards to approvers
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_bid_packages(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'can_edit', public.fn_user_can_bid(p_organization_id, p_project_id, p_actor),
    'packages', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
        'id', p.id, 'name', p.name, 'scope', p.scope, 'trade_id', p.trade_id, 'trade_name', t.name,
        'deadline', p.deadline, 'opened_at', p.opened_at, 'pricing', p.pricing, 'award', public.fn_bid_award(p.id),
        'bids_received', (SELECT count(*) FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
                            WHERE i.bid_package_id = p.id AND NOT s.is_superseded), 'created_at', p.created_at,
        'status', CASE WHEN p.status = 'open' AND p.deadline <= NOW() THEN 'closed' ELSE p.status END,
        'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id)
                                            || jsonb_build_object('budget', s.revised_amount) ORDER BY s.cost_code), '[]'::jsonb)
                    FROM public.bid_package_lines l JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id
                   WHERE l.bid_package_id = p.id),
        'budget', (SELECT COALESCE(sum(s.revised_amount), 0) FROM public.bid_package_lines l
                     JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id WHERE l.bid_package_id = p.id),
        'files', (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', f.id, 'file_name', f.file_name, 'file_size', f.file_size)
                                            ORDER BY f.created_at), '[]'::jsonb)
                    FROM public.bid_package_files f WHERE f.bid_package_id = p.id),
        'invitations', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                            'id', i.id, 'vendor_id', i.vendor_id, 'vendor_name', v.company_name, 'contact_name', c.full_name,
                            'email', c.email, 'status', i.status, 'sent_at', i.sent_at, 'opened_at', i.opened_at,
                            'submitted_at', (SELECT s.submitted_at FROM public.bid_submissions s
                                              WHERE s.bid_invitation_id = i.id AND NOT s.is_superseded),
                            'versions', (SELECT count(*) FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id))
                            ORDER BY lower(v.company_name)), '[]'::jsonb)
                          FROM public.bid_invitations i JOIN public.vendors v ON v.id = i.vendor_id
                          JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id WHERE i.bid_package_id = p.id))
        ORDER BY p.created_at DESC), '[]'::jsonb)
      FROM public.bid_packages p LEFT JOIN public.trades t ON t.id = p.trade_id
     WHERE p.organization_id = p_organization_id AND p.project_id = p_project_id));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_bid_comparison(p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.opened_at IS NULL THEN
    RAISE EXCEPTION 'These bids are sealed' USING ERRCODE = 'PT409';
  END IF;
  RETURN jsonb_build_object(
    'opened_at', v.opened_at, 'pricing', v.pricing, 'award', public.fn_bid_award(v.id),
    'opened_by', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = v.opened_by),
    'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id)
                                        || jsonb_build_object('budget', s.revised_amount) ORDER BY s.cost_code), '[]'::jsonb)
                FROM public.bid_package_lines l JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id
               WHERE l.bid_package_id = v.id),
    'bids', (SELECT COALESCE(jsonb_agg(public.fn_vendor_bid(i.id)
                                       || jsonb_build_object('id', s.id, 'vendor_id', i.vendor_id, 'vendor_name', d.company_name)
                                       ORDER BY s.total_amount, lower(d.company_name)), '[]'::jsonb)
               FROM public.bid_submissions s JOIN public.bid_invitations i ON i.id = s.bid_invitation_id
               JOIN public.vendors d ON d.id = i.vendor_id
              WHERE i.bid_package_id = v.id AND NOT s.is_superseded AND NOT s.is_draft),
    'no_bid', (SELECT COALESCE(jsonb_agg(d.company_name ORDER BY lower(d.company_name)), '[]'::jsonb)
                 FROM public.bid_invitations i JOIN public.vendors d ON d.id = i.vendor_id
                WHERE i.bid_package_id = v.id AND NOT EXISTS (SELECT 1 FROM public.bid_submissions s WHERE s.bid_invitation_id = i.id)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_cancel_bid_package(
  p_organization_id UUID, p_project_id UUID, p_package_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v public.bid_packages := public.fn_bid_package_for_edit(p_organization_id, p_project_id, p_package_id, p_actor);
BEGIN
  IF v.status NOT IN ('open', 'evaluating') THEN
    RAISE EXCEPTION 'Only a package sent to vendors can be cancelled' USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.awards WHERE bid_package_id = v.id AND status = 'in_review') THEN
    RAISE EXCEPTION 'An award is waiting for approval. Withdraw it first.' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.bid_packages SET status = 'cancelled', cancelled_by = p_actor, cancelled_at = NOW() WHERE id = v.id;
  PERFORM public.fn_queue_email(i.organization_id, c.email, 'vendor_contact', 'bid_cancelled', 'bid_cancelled',
            jsonb_build_object('organization_name', o.name, 'contact_name', c.full_name, 'package_name', v.name, 'project_name', p.name),
            'bid_invitations', i.id)
     FROM public.bid_invitations i
     JOIN public.vendor_contacts c ON c.id = i.vendor_contact_id
     JOIN public.organizations o ON o.id = i.organization_id
     JOIN public.projects p ON p.id = v.project_id
    WHERE i.bid_package_id = v.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_approval_subject(p_organization_id UUID, p_run_id UUID)
RETURNS JSONB AS $$
DECLARE
  r      public.approval_runs;
  v_open BOOLEAN;
  v      JSONB := '{}';
  c      public.budget_changes;
  b      public.budgets;
  a      public.awards;
BEGIN
  SELECT * INTO r FROM public.approval_runs WHERE id = p_run_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN v;
  END IF;
  v_open := r.status IN ('pending', 'on_hold');
  SELECT jsonb_build_object('project_name', p.name) INTO v FROM public.projects p WHERE p.id = r.project_id;
  v := COALESCE(v, '{}');

  IF r.process_key = 'budget_change' THEN
    SELECT * INTO c FROM public.budget_changes WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND THEN
      RETURN v || jsonb_build_object('budget_change', jsonb_build_object(
        'reason', c.reason, 'source', c.source, 'funding', c.funding, 'amount', c.amount, 'schedule_days', c.schedule_days,
        'to', public.fn_budget_line_label(c.to_line_id)
              || CASE WHEN v_open THEN (SELECT jsonb_build_object('before', s.revised_amount, 'after', s.revised_amount + c.amount)
                                          FROM public.v_budget_line_status s WHERE s.budget_line_id = c.to_line_id)
                      ELSE '{}'::jsonb END,
        'from', CASE WHEN c.from_line_id IS NULL THEN NULL ELSE
                  public.fn_budget_line_label(c.from_line_id)
                  || CASE WHEN v_open THEN (SELECT jsonb_build_object('before', s.revised_amount, 'after', s.revised_amount - c.amount)
                                              FROM public.v_budget_line_status s WHERE s.budget_line_id = c.from_line_id)
                          ELSE '{}'::jsonb END END,
        'total', CASE WHEN v_open THEN
                   (SELECT jsonb_build_object('before', sum(s.revised_amount),
                             'after', sum(s.revised_amount) + CASE WHEN c.funding = 'additional' THEN c.amount ELSE 0 END)
                      FROM public.v_budget_line_status s WHERE s.budget_id = c.budget_id) END));
    END IF;

  ELSIF r.process_key = 'budget' THEN
    SELECT * INTO b FROM public.budgets WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND AND (v_open OR (r.status = 'approved' AND b.status = 'approved')) THEN
      RETURN v || jsonb_build_object('budget', (
        SELECT jsonb_build_object(
                 'total', COALESCE(sum(l.original_amount), 0),
                 'lines', COALESCE(jsonb_agg(public.fn_budget_line_label(l.id)
                                             || jsonb_build_object('amount', l.original_amount, 'is_contingency', l.is_contingency)
                                             ORDER BY k.code, l.created_at, l.id), '[]'::jsonb))
          FROM public.budget_lines l JOIN public.cost_codes k ON k.id = l.cost_code_id
         WHERE l.budget_id = b.id AND (b.approved_at IS NULL OR l.created_at <= b.approved_at)));
    END IF;

  ELSIF r.process_key = 'schedule_baseline' AND v_open THEN
    RETURN v || jsonb_build_object('schedule', (
      SELECT jsonb_build_object(
               'start', min(t.start_date), 'end', max(t.end_date),
               'tasks', COALESCE(jsonb_agg(jsonb_build_object(
                          'id', t.id, 'name', t.name, 'phase_name', ph.name, 'start_date', t.start_date, 'end_date', t.end_date,
                          'baseline_end', t.baseline_end)
                          ORDER BY ph.position NULLS LAST, t.start_date, t.name), '[]'::jsonb))
        FROM public.tasks t LEFT JOIN public.project_phases ph ON ph.id = t.project_phase_id
       WHERE t.project_id = r.project_id AND t.organization_id = p_organization_id AND t.deleted_at IS NULL));
  ELSIF r.process_key = 'award' THEN
    SELECT * INTO a FROM public.awards WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND THEN
      RETURN v || jsonb_build_object('award', (
        SELECT jsonb_build_object(
                 'package_name', p.name, 'vendor_name', d.company_name, 'amount', a.award_amount, 'reason', a.reason,
                 'notify_others', a.notify_others, 'pricing', p.pricing, 'includes_tax', s.prices_include_tax,
                 'exclusions', s.exclusions, 'start_date', s.proposed_start_date, 'notes', s.vendor_notes,
                 'budget', (SELECT COALESCE(sum(st.revised_amount), 0) FROM public.bid_package_lines l
                              JOIN public.v_budget_line_status st ON st.budget_line_id = l.budget_line_id WHERE l.bid_package_id = p.id),
                 'lines', (SELECT COALESCE(jsonb_agg(public.fn_budget_line_label(l.budget_line_id)
                                                     || jsonb_build_object('budget', st.revised_amount, 'price', x.line_total)
                                                     ORDER BY st.cost_code), '[]'::jsonb)
                             FROM public.bid_package_lines l
                             JOIN public.v_budget_line_status st ON st.budget_line_id = l.budget_line_id
                             LEFT JOIN public.bid_line_items x ON x.bid_submission_id = s.id AND x.budget_line_id = l.budget_line_id
                            WHERE l.bid_package_id = p.id),
                 'others', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                     'vendor_name', d2.company_name, 'total', s2.total_amount, 'includes_tax', s2.prices_include_tax,
                                     'complete', p.pricing = 'total'
                                                 OR (SELECT count(*) FROM public.bid_line_items x2 WHERE x2.bid_submission_id = s2.id)
                                                    = (SELECT count(*) FROM public.bid_package_lines l2 WHERE l2.bid_package_id = p.id))
                                     ORDER BY s2.total_amount, lower(d2.company_name)), '[]'::jsonb)
                              FROM public.bid_submissions s2 JOIN public.bid_invitations i2 ON i2.id = s2.bid_invitation_id
                              JOIN public.vendors d2 ON d2.id = s2.vendor_id
                             WHERE i2.bid_package_id = p.id AND s2.id <> s.id AND NOT s2.is_superseded AND NOT s2.is_draft))
          FROM public.bid_packages p
          JOIN public.bid_submissions s ON s.id = a.bid_submission_id
          JOIN public.vendors d ON d.id = a.vendor_id
         WHERE p.id = a.bid_package_id));
    END IF;
  END IF;
  RETURN v;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_bid_award(UUID),
  public.fn_request_award(UUID, UUID, UUID, UUID, TEXT, BOOLEAN, UUID),
  public.fn_award_finished(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_request_award(UUID, UUID, UUID, UUID, TEXT, BOOLEAN, UUID),
  public.fn_award_finished(UUID)
  TO service_role;

COMMIT;
