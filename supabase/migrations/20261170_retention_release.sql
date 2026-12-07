-- Phase 9, task 6: retention release.
-- When the work is finished, the team asks to release all the retention held on a contract. The request
-- is an invoice of type retention_release (no lines, no retention of its own), decided through the new
-- Retention release approval, then paid from the Payments list like any approved invoice.
BEGIN;

-- The Retention release approval exists from the original schema with no outcome; it now sets the
-- release invoice like the invoice approval does. No lower amounts: it releases all the retention.
UPDATE public.approval_processes
   SET actions = ARRAY['clarification_requested', 'on_hold'],
       on_finish = 'public.fn_invoice_review_finished(uuid)'::regprocedure,
       description = 'Releasing the retention held on a contract once the work is finished.'
 WHERE key = 'retention_release';
UPDATE public.approval_steps s
   SET allowed_actions = ARRAY(SELECT a FROM unnest(s.allowed_actions) a WHERE a NOT IN ('partial_approved', 'amount_adjusted'))
  FROM public.approval_chains ch
 WHERE ch.id = s.chain_id AND ch.process_key = 'retention_release';

-- Retention that can be released: what approved invoices held back, less releases not rejected or cancelled.
CREATE OR REPLACE FUNCTION public.fn_contract_retention_releasable(p_contract_id UUID)
RETURNS NUMERIC AS $$
  SELECT COALESCE(sum(COALESCE(approved_retention_amount, retention_amount))
                    FILTER (WHERE invoice_type <> 'retention_release'
                              AND status IN ('approved_for_payment', 'partially_paid', 'paid')), 0)
       - COALESCE(sum(gross_amount) FILTER (WHERE invoice_type = 'retention_release'
                                              AND status NOT IN ('rejected', 'cancelled')), 0)
    FROM public.invoices
   WHERE contract_id = p_contract_id AND deleted_at IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The review uses the approval that matches the invoice's type.
CREATE OR REPLACE FUNCTION public.fn_start_invoice_review(p_invoice_id UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  i     public.invoices;
  c     public.contracts;
  v_by  UUID := p_actor;
  v_run UUID;
BEGIN
  SELECT * INTO i FROM public.invoices WHERE id = p_invoice_id;
  SELECT * INTO c FROM public.contracts WHERE id = i.contract_id;
  IF v_by IS NULL THEN
    SELECT m.user_id INTO v_by FROM public.memberships m
     WHERE m.organization_id = c.organization_id AND m.is_active
     ORDER BY (m.user_id = c.created_by) DESC, (m.role IN ('owner', 'admin')) DESC, m.created_at
     LIMIT 1;
  END IF;
  SELECT id INTO v_run FROM public.fn_start_approval(
    c.organization_id, CASE WHEN i.invoice_type = 'retention_release' THEN 'retention_release' ELSE 'invoice' END,
    i.id, c.project_id,
    left(CASE WHEN i.invoice_type = 'retention_release'
              THEN 'Retention release ' || i.invoice_code || ' on ' || c.contract_number
              ELSE i.invoice_code || ' (' || i.invoice_number || ') on ' || c.contract_number END, 200),
    i.gross_amount, v_by);
  UPDATE public.invoices SET run_id = v_run WHERE id = i.id;
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Contract totals gain what can be released now.
CREATE OR REPLACE FUNCTION public.fn_contract_invoice_totals(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'billed', COALESCE(sum(gross_amount) FILTER (WHERE invoice_type <> 'retention_release'), 0),
           'retention_held', COALESCE(sum(retention_amount), 0)
                             - COALESCE(sum(gross_amount) FILTER (WHERE invoice_type = 'retention_release'), 0),
           'releasable', public.fn_contract_retention_releasable(p_contract_id),
           'paid', COALESCE((SELECT sum(p.amount_paid) FROM public.payments p JOIN public.invoices x ON x.id = p.invoice_id
                              WHERE x.contract_id = p_contract_id AND p.status = 'confirmed'), 0))
    FROM public.invoices
   WHERE contract_id = p_contract_id AND status NOT IN ('rejected', 'cancelled') AND deleted_at IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Ask to release all the retention held. Those who may bill the contract may ask.
CREATE OR REPLACE FUNCTION public.fn_request_retention_release(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_notes TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c        public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_amount NUMERIC;
  v_count  INTEGER;
  v_id     UUID := gen_random_uuid();
BEGIN
  IF EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                AND status IN ('submitted', 'on_hold')) THEN
    RAISE EXCEPTION 'An invoice on this contract is still in review. Release retention once it is decided.'
      USING ERRCODE = 'PT409';
  END IF;
  v_amount := public.fn_contract_retention_releasable(c.id);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'There is no retention held on approved invoices to release' USING ERRCODE = 'PT409';
  END IF;
  SELECT count(*) INTO v_count FROM public.invoices
   WHERE contract_id = c.id AND invoice_type = 'retention_release' AND deleted_at IS NULL;

  INSERT INTO public.invoices (id, organization_id, contract_id, vendor_id, entered_by, invoice_type, invoice_number,
                               invoice_date, gross_amount, retention_amount, tax_amount, payable_amount, status, notes,
                               currency, invoice_code)
  VALUES (v_id, c.organization_id, c.id, c.vendor_id, p_actor, 'retention_release',
          'Retention ' || c.contract_number || CASE WHEN v_count > 0 THEN '-' || (v_count + 1) ELSE '' END,
          CURRENT_DATE, v_amount, 0, 0, v_amount, 'submitted', NULLIF(btrim(COALESCE(p_notes, '')), ''), c.currency,
          public.fn_format_document_number(c.organization_id, 'invoice',
            public.fn_next_document_number(c.organization_id, 'invoice', c.organization_id)));
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (c.organization_id, p_actor, 'contract.retention_release_requested', 'contract', c.id,
          jsonb_build_object('invoice_id', v_id, 'amount', v_amount));
  PERFORM public.fn_start_invoice_review(v_id, p_actor);
  RETURN v_id;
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
  co     public.change_orders;
  inv    public.invoices;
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
  ELSIF r.process_key = 'change_order' THEN
    SELECT * INTO co FROM public.change_orders WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND THEN
      RETURN v || jsonb_build_object('change_order', (
        SELECT jsonb_build_object(
                 'code', co.change_order_code, 'title', co.title, 'description', co.description,
                 'amount', co.amount_change, 'schedule_days', co.schedule_change_days,
                 'contract_number', k.contract_number, 'contract_title', k.title, 'vendor_name', vd.company_name,
                 'original_amount', k.original_contract_amount, 'contract_amount', k.contract_amount,
                 'after', CASE WHEN v_open THEN k.contract_amount + co.amount_change END,
                 'end_date', k.end_date,
                 'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                    'label', public.fn_budget_line_label(l.budget_line_id) ->> 'label',
                                    'change', l.amount, 'budget', s.revised_amount,
                                    'on_contract', COALESCE(al.amount, 0),
                                    'after', CASE WHEN v_open THEN COALESCE(al.amount, 0) + l.amount END)
                                  ORDER BY public.fn_budget_line_label(l.budget_line_id) ->> 'label'), '[]'::jsonb)
                             FROM public.change_order_lines l
                             LEFT JOIN public.contract_budget_allocations al
                                    ON al.contract_id = k.id AND al.budget_line_id = l.budget_line_id
                             LEFT JOIN public.v_budget_line_status s ON s.budget_line_id = l.budget_line_id
                            WHERE l.change_order_id = co.id))
          FROM public.contracts k JOIN public.vendors vd ON vd.id = k.vendor_id
         WHERE k.id = co.contract_id));
    END IF;
  ELSIF r.process_key IN ('invoice', 'retention_release') THEN
    SELECT * INTO inv FROM public.invoices WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND THEN
      RETURN v || jsonb_build_object('invoice', (
        SELECT jsonb_build_object(
                 'invoice_id', inv.id, 'project_id', k.project_id, 'contract_id', k.id,
                 'invoice_type', inv.invoice_type,
                 'code', inv.invoice_code, 'invoice_number', inv.invoice_number, 'invoice_date', inv.invoice_date,
                 'due_date', inv.due_date, 'vendor_name', vd.company_name,
                 'contract_number', k.contract_number, 'contract_title', k.title, 'contract_amount', k.contract_amount,
                 'retention_rate', k.retention_rate,
                 'gross', inv.gross_amount, 'retention', inv.retention_amount, 'tax', inv.tax_amount,
                 'payable', inv.payable_amount, 'file_name', inv.invoice_file_name, 'notes', inv.notes,
                 'from', CASE WHEN inv.invoice_type = 'retention_release' THEN 'Requested by the team'
                              WHEN inv.entered_by IS NOT NULL THEN 'Entered by the team' ELSE 'Sent by the vendor' END,
                 'billed_before', (SELECT COALESCE(sum(o.gross_amount), 0) FROM public.invoices o
                                    WHERE o.contract_id = k.id AND o.id <> inv.id AND o.deleted_at IS NULL
                                      AND o.invoice_type <> 'retention_release'
                                      AND o.status NOT IN ('rejected', 'cancelled', 'submitted', 'revision_requested', 'on_hold')),
                 'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                    'label', bl ->> 'label', 'amount', il.amount,
                                    'line_amount', (bl ->> 'amount')::numeric, 'billable', (bl ->> 'billable')::numeric,
                                    'has_milestones', (bl ->> 'has_milestones')::boolean)
                                  ORDER BY bl ->> 'label'), '[]'::jsonb)
                             FROM public.invoice_lines il
                             JOIN jsonb_array_elements(public.fn_contract_billing_json(k.id)) bl
                               ON (bl ->> 'line_id')::uuid = il.budget_line_id
                            WHERE il.invoice_id = inv.id))
          FROM public.contracts k JOIN public.vendors vd ON vd.id = k.vendor_id
         WHERE k.id = inv.contract_id));
    END IF;
  END IF;
  RETURN v;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_contract_retention_releasable(UUID),
  public.fn_request_retention_release(UUID, UUID, UUID, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_request_retention_release(UUID, UUID, UUID, TEXT, UUID) TO service_role;

COMMIT;
