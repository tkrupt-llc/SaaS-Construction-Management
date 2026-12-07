-- Phase 9, task 4: invoices are reviewed through the approval engine (process 'invoice').
--   * each new invoice starts an approval request; a vendor's goes in under the contract's creator
--   * the outcome sets the invoice: approved_for_payment, rejected, revision_requested or cancelled
--   * changes requested: the vendor sends a corrected invoice, which cancels the old one
--   * approving a lower amount is left out until pilots (no partial_approved / amount_adjusted)
--   * the vendor is emailed the outcome; approvers see the invoice in the request's details

ALTER TABLE public.invoices ADD COLUMN run_id UUID REFERENCES public.approval_runs(id) ON DELETE RESTRICT;
CREATE INDEX idx_invoices_run ON public.invoices (run_id);

-- No partial approval for now.
UPDATE public.approval_processes
   SET actions = ARRAY['clarification_requested', 'on_hold']
 WHERE key = 'invoice';
UPDATE public.approval_steps s
   SET allowed_actions = ARRAY(SELECT a FROM unnest(s.allowed_actions) a WHERE a NOT IN ('partial_approved', 'amount_adjusted'))
  FROM public.approval_chains ch
 WHERE ch.id = s.chain_id AND ch.process_key = 'invoice';
UPDATE public.approval_run_steps s
   SET allowed_actions = ARRAY(SELECT a FROM unnest(s.allowed_actions) a WHERE a NOT IN ('partial_approved', 'amount_adjusted'))
  FROM public.approval_runs r
 WHERE r.id = s.run_id AND r.process_key = 'invoice' AND r.status IN ('pending', 'on_hold');

-- Who a request goes in under: the team member who entered it, else the contract's creator, else an owner or admin.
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
    c.organization_id, 'invoice', i.id, c.project_id,
    left(i.invoice_code || ' (' || i.invoice_number || ') on ' || c.contract_number, 200), i.gross_amount, v_by);
  UPDATE public.invoices SET run_id = v_run WHERE id = i.id;
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- An invoice sent back for changes is replaced by the next one.
CREATE OR REPLACE FUNCTION public.fn_replace_returned_invoices(p_contract_id UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM set_config('app.invoice_transition', 'on', true);
  UPDATE public.invoices SET status = 'cancelled'
   WHERE contract_id = p_contract_id AND status = 'revision_requested' AND deleted_at IS NULL;
  PERFORM set_config('app.invoice_transition', 'off', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_submit_vendor_invoice(p_token_hash TEXT, p_data JSONB, p_file JSONB)
RETURNS UUID AS $$
DECLARE
  c    public.contracts := public.fn_contract_link_contract(p_token_hash);
  v_id UUID;
BEGIN
  IF c.id IS NULL THEN
    RAISE EXCEPTION 'This link is not valid. Use the link in your most recent email.' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_replace_returned_invoices(c.id);
  v_id := public.fn_create_invoice(c.id, p_data, p_file,
            (SELECT vendor_contact_id FROM public.contract_links WHERE token_hash = p_token_hash), NULL);
  PERFORM public.fn_start_invoice_review(v_id, NULL);
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_enter_invoice(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_data JSONB, p_file JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c    public.contracts := public.fn_contract_for_billing(p_organization_id, p_project_id, p_contract_id, p_actor);
  v_id UUID;
BEGIN
  PERFORM public.fn_replace_returned_invoices(c.id);
  v_id := public.fn_create_invoice(c.id, p_data, p_file, NULL, p_actor);
  PERFORM public.fn_start_invoice_review(v_id, p_actor);
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of the invoice process: the request's outcome becomes the invoice's status.
CREATE OR REPLACE FUNCTION public.fn_invoice_review_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  r        public.approval_runs;
  i        public.invoices;
  v_notes  TEXT;
  v_status TEXT;
  v_email  TEXT;
  v_name   TEXT;
BEGIN
  SELECT * INTO r FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO i FROM public.invoices WHERE id = r.subject_id FOR UPDATE;   -- by subject: run_id may not be set yet
  IF NOT FOUND OR i.status <> 'submitted' THEN
    RETURN;
  END IF;
  v_status := CASE r.status WHEN 'approved' THEN 'approved_for_payment' WHEN 'rejected' THEN 'rejected'
                            WHEN 'revision_requested' THEN 'revision_requested' WHEN 'cancelled' THEN 'cancelled' END;
  IF v_status IS NULL THEN
    RETURN;
  END IF;
  SELECT d.notes INTO v_notes FROM public.approval_decisions d
   WHERE d.run_id = p_run_id AND d.action IN ('rejected', 'revision_requested') ORDER BY d.created_at DESC LIMIT 1;

  PERFORM set_config('app.invoice_transition', 'on', true);
  UPDATE public.invoices
     SET status = v_status,
         rejection_reason = CASE WHEN v_status IN ('rejected', 'revision_requested') THEN v_notes END,
         approved_gross_amount = CASE WHEN v_status = 'approved_for_payment' THEN gross_amount END,
         approved_retention_amount = CASE WHEN v_status = 'approved_for_payment' THEN retention_amount END,
         approved_payable_amount = CASE WHEN v_status = 'approved_for_payment' THEN payable_amount END
   WHERE id = i.id;
  PERFORM set_config('app.invoice_transition', 'off', true);

  INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
  VALUES (i.organization_id, 'invoice.' || v_status, 'invoice', i.id,
          jsonb_build_object('code', i.invoice_code, 'invoice_number', i.invoice_number, 'run_id', p_run_id,
                             'amount', i.gross_amount, 'reason', v_notes));

  -- Tell the vendor: whoever sent it, else the contact on the contract's link.
  IF v_status <> 'cancelled' THEN
    SELECT vc.email, vc.full_name INTO v_email, v_name FROM public.vendor_contacts vc
     WHERE vc.id = COALESCE(i.submitted_by_contact_id,
                            (SELECT l.vendor_contact_id FROM public.contract_links l
                              WHERE l.contract_id = i.contract_id AND l.revoked_at IS NULL LIMIT 1));
    IF v_email IS NOT NULL THEN
      PERFORM public.fn_queue_email(i.organization_id, v_email, 'vendor_contact', 'general', 'invoice_decided',
                jsonb_build_object('organization_name', o.name, 'contact_name', v_name, 'project_name', p.name,
                                   'contract_number', c.contract_number, 'invoice_number', i.invoice_number,
                                   'code', i.invoice_code, 'outcome', v_status, 'reason', v_notes,
                                   'amount', i.payable_amount, 'currency', i.currency, 'due_date', i.due_date),
                'invoices', i.id)
         FROM public.contracts c, public.organizations o, public.projects p
        WHERE c.id = i.contract_id AND o.id = c.organization_id AND p.id = c.project_id;
    END IF;
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
UPDATE public.approval_processes SET on_finish = 'public.fn_invoice_review_finished(uuid)'::regprocedure WHERE key = 'invoice';

CREATE OR REPLACE FUNCTION public.fn_contract_invoices(p_contract_id UUID, p_team BOOLEAN)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', i.id, 'code', i.invoice_code, 'invoice_number', i.invoice_number, 'invoice_type', i.invoice_type,
           'invoice_date', i.invoice_date, 'due_date', i.due_date, 'status', i.status, 'submitted_at', i.submitted_at,
           'gross', i.gross_amount, 'retention', i.retention_amount, 'tax', i.tax_amount, 'payable', i.payable_amount,
           'paid', COALESCE((SELECT sum(amount_paid) FROM public.payments p WHERE p.invoice_id = i.id AND p.status = 'confirmed'), 0),
           'file_name', i.invoice_file_name, 'notes', i.notes, 'rejection_reason', i.rejection_reason,
           'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_id', il.budget_line_id, 'amount', il.amount,
                                     'label', public.fn_budget_line_label(il.budget_line_id) ->> 'label')), '[]'::jsonb)
                       FROM public.invoice_lines il WHERE il.invoice_id = i.id))
           || CASE WHEN p_team THEN jsonb_build_object('entered_by', COALESCE(NULLIF(u.full_name, ''), u.email),
                                                       'submitted_by', vc.full_name, 'run_id', i.run_id,
                                                       'review', (SELECT jsonb_build_object('status', r.status, 'step', s.name)
                                                                    FROM public.approval_runs r
                                                                    LEFT JOIN public.approval_run_steps s
                                                                           ON s.run_id = r.id AND s.position = r.current_position
                                                                   WHERE r.id = i.run_id))
                ELSE '{}'::jsonb END
           ORDER BY i.submitted_at DESC), '[]'::jsonb)
    FROM public.invoices i
    LEFT JOIN public.users u ON u.id = i.entered_by
    LEFT JOIN public.vendor_contacts vc ON vc.id = i.submitted_by_contact_id
   WHERE i.contract_id = p_contract_id AND i.deleted_at IS NULL;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_open_contract_link(p_token_hash TEXT)
RETURNS JSONB AS $$
DECLARE
  c public.contracts := public.fn_contract_link_contract(p_token_hash);
  j JSONB;
BEGIN
  IF c.id IS NULL THEN
    RETURN NULL;
  END IF;
  UPDATE public.contract_links SET opened_at = COALESCE(opened_at, NOW()) WHERE token_hash = p_token_hash;
  j := public.fn_contract_json(c.id, FALSE);
  RETURN jsonb_build_object(
           'organization_name', o.name, 'project_name', p.name, 'timezone', o.timezone,
           'contract_number', c.contract_number, 'contract_type', c.contract_type, 'title', c.title, 'scope', c.scope,
           'vendor_name', j ->> 'vendor_name', 'currency', c.currency, 'amount', c.contract_amount,
           'original_amount', c.original_contract_amount, 'retention_rate', c.retention_rate,
           'payment_terms_days', c.payment_terms_days, 'warranty_months', c.warranty_months,
           'delay_penalty_per_day', c.delay_penalty_per_day, 'start_date', c.start_date, 'end_date', c.end_date,
           'signed_at', c.signed_at,
           'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_id', x ->> 'line_id', 'label', x ->> 'label',
                                                                  'amount', (x ->> 'amount')::numeric)), '[]'::jsonb)
                       FROM jsonb_array_elements(j -> 'lines') x WHERE (x ->> 'amount')::numeric > 0),
           'milestones', (SELECT COALESCE(jsonb_agg(x - 'done_by'), '[]'::jsonb)
                            FROM jsonb_array_elements(public.fn_contract_milestones(c.id)) x),
           'billing', public.fn_contract_billing_json(c.id),
           'invoices', public.fn_contract_invoices(c.id, FALSE),
           'invoice_totals', public.fn_contract_invoice_totals(c.id),
           'can_invoice', NOT EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                                         AND status IN ('submitted', 'on_hold')),
           'files', j -> 'files',
           'package_files', j -> 'package_files',
           'change_orders', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                     'code', co.change_order_code, 'title', co.title, 'description', co.description,
                                     'amount', co.amount_change, 'decided_at', co.decided_at) ORDER BY co.decided_at), '[]'::jsonb)
                               FROM public.change_orders co WHERE co.contract_id = c.id AND co.status = 'approved'))
    FROM public.organizations o, public.projects p
   WHERE o.id = c.organization_id AND p.id = c.project_id;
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
  ELSIF r.process_key = 'invoice' THEN
    SELECT * INTO inv FROM public.invoices WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND THEN
      RETURN v || jsonb_build_object('invoice', (
        SELECT jsonb_build_object(
                 'invoice_id', inv.id, 'project_id', k.project_id, 'contract_id', k.id,
                 'code', inv.invoice_code, 'invoice_number', inv.invoice_number, 'invoice_date', inv.invoice_date,
                 'due_date', inv.due_date, 'vendor_name', vd.company_name,
                 'contract_number', k.contract_number, 'contract_title', k.title, 'contract_amount', k.contract_amount,
                 'retention_rate', k.retention_rate,
                 'gross', inv.gross_amount, 'retention', inv.retention_amount, 'tax', inv.tax_amount,
                 'payable', inv.payable_amount, 'file_name', inv.invoice_file_name, 'notes', inv.notes,
                 'from', CASE WHEN inv.entered_by IS NOT NULL THEN 'Entered by the team' ELSE 'Sent by the vendor' END,
                 'billed_before', (SELECT COALESCE(sum(o.gross_amount), 0) FROM public.invoices o
                                    WHERE o.contract_id = k.id AND o.id <> inv.id AND o.deleted_at IS NULL
                                      AND o.invoice_type <> 'retention_release'
                                      AND o.status NOT IN ('rejected', 'cancelled', 'submitted', 'revision_requested', 'on_hold')),
                 'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                                    'label', b ->> 'label', 'amount', il.amount,
                                    'line_amount', (b ->> 'amount')::numeric, 'billable', (b ->> 'billable')::numeric,
                                    'has_milestones', (b ->> 'has_milestones')::boolean)
                                  ORDER BY b ->> 'label'), '[]'::jsonb)
                             FROM public.invoice_lines il
                             JOIN jsonb_array_elements(public.fn_contract_billing_json(k.id)) b
                               ON (b ->> 'line_id')::uuid = il.budget_line_id
                            WHERE il.invoice_id = inv.id))
          FROM public.contracts k JOIN public.vendors vd ON vd.id = k.vendor_id
         WHERE k.id = inv.contract_id));
    END IF;
  END IF;
  RETURN v;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_start_invoice_review(UUID, UUID), public.fn_replace_returned_invoices(UUID),
  public.fn_invoice_review_finished(UUID) FROM PUBLIC, anon, authenticated;
