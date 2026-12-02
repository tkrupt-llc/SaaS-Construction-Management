-- Task 8.12: change orders on signed contracts. A change order adds or takes away an
-- amount on the contract's budget lines (and may add days); it goes through the Change
-- order approval. Approved: the contract amount, its lines (so committed cost) and its
-- end date change. Rejected or withdrawn: nothing changes. As in Procore, only approved
-- change orders are committed; the contract keeps its original amount.
BEGIN;

ALTER TABLE public.change_orders
  ADD COLUMN run_id UUID REFERENCES public.approval_runs(id) ON DELETE RESTRICT,
  DROP CONSTRAINT chk_change_orders_decided,
  DROP CONSTRAINT chk_change_orders_reject_reason;
ALTER TABLE public.change_orders ADD CONSTRAINT chk_change_orders_description CHECK (length(description) <= 10000);
CREATE INDEX idx_change_orders_run ON public.change_orders (run_id);
COMMENT ON TABLE public.change_orders IS 'A change to a signed contract, by budget line, decided through the Change order approval. submitted (in approval), approved, rejected or cancelled (withdrawn).';

CREATE TABLE public.change_order_lines (
  id              UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  change_order_id UUID          NOT NULL REFERENCES public.change_orders(id) ON DELETE RESTRICT,
  budget_line_id  UUID          NOT NULL REFERENCES public.budget_lines(id) ON DELETE RESTRICT,
  amount          DECIMAL(15,2) NOT NULL CHECK (amount <> 0),
  CONSTRAINT uq_change_order_lines UNIQUE (change_order_id, budget_line_id)
);
CREATE INDEX idx_change_order_lines_line ON public.change_order_lines (budget_line_id);
ALTER TABLE public.change_order_lines ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.change_order_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_change_order_id BEFORE INSERT OR UPDATE OF organization_id, change_order_id ON public.change_order_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('change_orders', 'change_order_id');
CREATE TRIGGER trg_01_org_same_budget_line_id BEFORE INSERT OR UPDATE OF organization_id, budget_line_id ON public.change_order_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('budget_lines', 'budget_line_id');

-- The old direct functions are replaced by the approval below.
DROP FUNCTION IF EXISTS public.fn_create_change_order(UUID, UUID, TEXT, TEXT, NUMERIC, INTEGER, UUID);
DROP FUNCTION IF EXISTS public.fn_decide_change_order(UUID, UUID, TEXT, TEXT, UUID);

-- ---------------------------------------------------------------------------
-- Asking for a change
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_request_change_order(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  c       public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
  x       RECORD;
  v_id    UUID;
  v_code  TEXT;
  v_total NUMERIC := 0;
  v_days  INTEGER := COALESCE((p_data ->> 'schedule_days')::int, 0);
  v_title TEXT := NULLIF(btrim(p_data ->> 'title'), '');
  v_run   UUID;
BEGIN
  IF c.status <> 'executed' THEN
    RAISE EXCEPTION 'Change orders are for signed contracts' USING ERRCODE = 'PT409';
  END IF;
  IF v_title IS NULL OR length(v_title) > 200 THEN
    RAISE EXCEPTION 'Give the change order a title (up to 200 characters)' USING ERRCODE = 'PT422';
  END IF;
  IF v_days NOT BETWEEN -3650 AND 3650 THEN
    RAISE EXCEPTION 'Days must be between -3650 and 3650' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(*) <> count(DISTINCT e ->> 'line_id') FROM jsonb_array_elements(COALESCE(p_data -> 'lines', '[]')) e) THEN
    RAISE EXCEPTION 'Each budget line can be in the change order once' USING ERRCODE = 'PT422';
  END IF;
  FOR x IN SELECT (e ->> 'line_id')::uuid AS line_id, round((e ->> 'amount')::numeric, 2) AS amount
             FROM jsonb_array_elements(COALESCE(p_data -> 'lines', '[]')) e LOOP
    IF x.amount IS NULL THEN
      RAISE EXCEPTION 'Every line needs an amount' USING ERRCODE = 'PT422';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.budget_lines l JOIN public.budgets b ON b.id = l.budget_id
                    WHERE l.id = x.line_id AND b.project_id = p_project_id AND b.status = 'approved') THEN
      RAISE EXCEPTION 'A line is not on this project''s approved budget' USING ERRCODE = 'PT422';
    END IF;
    IF COALESCE((SELECT amount FROM public.contract_budget_allocations WHERE contract_id = c.id AND budget_line_id = x.line_id), 0)
       + x.amount < 0 THEN
      RAISE EXCEPTION 'A line can''t go below zero on the contract' USING ERRCODE = 'PT422';
    END IF;
    v_total := v_total + x.amount;
  END LOOP;
  IF v_total = 0 AND v_days = 0 THEN
    RAISE EXCEPTION 'The change order changes nothing: add an amount or days' USING ERRCODE = 'PT422';
  END IF;
  IF c.contract_amount + v_total < 0 THEN
    RAISE EXCEPTION 'The contract amount would be below zero' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.change_orders (organization_id, contract_id, change_number, title, description, amount_change,
                                    schedule_change_days, requested_by, change_order_code)
  VALUES (p_organization_id, c.id, 1, v_title, NULLIF(btrim(p_data ->> 'description'), ''), v_total, v_days, p_actor, 'x')
  RETURNING id, change_order_code INTO v_id, v_code;
  INSERT INTO public.change_order_lines (organization_id, change_order_id, budget_line_id, amount)
  SELECT p_organization_id, v_id, (e ->> 'line_id')::uuid, round((e ->> 'amount')::numeric, 2)
    FROM jsonb_array_elements(COALESCE(p_data -> 'lines', '[]')) e
   WHERE round((e ->> 'amount')::numeric, 2) <> 0;

  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.change_order_requested', 'contract', c.id,
          jsonb_build_object('change_order_id', v_id, 'code', v_code, 'amount', v_total, 'days', v_days));
  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'change_order', v_id, p_project_id,
    left(v_code || ' on ' || c.contract_number || ': ' || v_title, 200), v_total, p_actor);
  UPDATE public.change_orders SET run_id = v_run WHERE id = v_id;
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of the change order process. Runs started outside this (no change order) are left alone.
CREATE OR REPLACE FUNCTION public.fn_change_order_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  r      public.approval_runs;
  co     public.change_orders;
  c      public.contracts;
  x      RECORD;
  v_by   UUID;
BEGIN
  SELECT * INTO r FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO co FROM public.change_orders WHERE run_id = p_run_id FOR UPDATE;
  IF NOT FOUND OR co.status <> 'submitted' THEN
    RETURN;
  END IF;
  SELECT s.decided_by INTO v_by FROM public.approval_run_steps s
   WHERE s.run_id = p_run_id AND s.decided_by IS NOT NULL ORDER BY s.position DESC LIMIT 1;

  IF r.status IN ('rejected', 'withdrawn') THEN
    UPDATE public.change_orders SET status = CASE WHEN r.status = 'rejected' THEN 'rejected' ELSE 'cancelled' END,
                                    decided_by = v_by, decided_at = now()
     WHERE id = co.id;
    RETURN;
  END IF;
  IF r.status <> 'approved' THEN
    RETURN;
  END IF;

  SELECT * INTO c FROM public.contracts WHERE id = co.contract_id FOR UPDATE;
  IF c.status <> 'executed' OR c.contract_amount + co.amount_change < 0 THEN
    UPDATE public.change_orders SET status = 'cancelled', decided_at = now(),
                                    decision_notes = 'The contract changed before approval; ask again'
     WHERE id = co.id;
    RETURN;
  END IF;

  -- A rise moves the amount first, a cut moves the lines first, so lines never exceed the amount.
  PERFORM set_config('app.contract_amount_change', 'on', true);
  IF co.amount_change > 0 THEN
    UPDATE public.contracts SET contract_amount = contract_amount + co.amount_change WHERE id = c.id;
  END IF;
  FOR x IN SELECT budget_line_id, amount FROM public.change_order_lines WHERE change_order_id = co.id ORDER BY amount LOOP
    INSERT INTO public.contract_budget_allocations (organization_id, contract_id, budget_line_id, amount)
    VALUES (c.organization_id, c.id, x.budget_line_id, GREATEST(x.amount, 0))
    ON CONFLICT (contract_id, budget_line_id)
      DO UPDATE SET amount = GREATEST(public.contract_budget_allocations.amount + x.amount, 0);
  END LOOP;
  IF co.amount_change < 0 THEN
    UPDATE public.contracts SET contract_amount = contract_amount + co.amount_change WHERE id = c.id;
  END IF;
  UPDATE public.contracts SET end_date = end_date + co.schedule_change_days
   WHERE id = c.id AND end_date IS NOT NULL AND co.schedule_change_days <> 0;
  PERFORM set_config('app.contract_amount_change', 'off', true);

  PERFORM set_config('app.change_order_apply', 'on', true);
  UPDATE public.change_orders SET status = 'approved', decided_by = v_by, decided_at = now() WHERE id = co.id;
  PERFORM set_config('app.change_order_apply', 'off', true);
  INSERT INTO public.audit_log (organization_id, action, entity_type, entity_id, details)
  VALUES (c.organization_id, 'contract.change_order_approved', 'contract', c.id,
          jsonb_build_object('change_order_id', co.id, 'code', co.change_order_code, 'amount', co.amount_change,
                             'days', co.schedule_change_days, 'contract_amount', c.contract_amount + co.amount_change));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
UPDATE public.approval_processes SET on_finish = 'public.fn_change_order_finished(uuid)'::regprocedure WHERE key = 'change_order';

-- A contract's change orders, newest first.
CREATE OR REPLACE FUNCTION public.fn_contract_change_orders(p_contract_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', co.id, 'code', co.change_order_code, 'title', co.title, 'description', co.description,
           'amount', co.amount_change, 'schedule_days', co.schedule_change_days, 'status', co.status,
           'run_id', co.run_id, 'created_at', co.created_at, 'decided_at', co.decided_at,
           'requested_by', COALESCE(NULLIF(u.full_name, ''), u.email),
           'lines', (SELECT COALESCE(jsonb_agg(jsonb_build_object('line_id', l.budget_line_id, 'amount', l.amount,
                                     'label', public.fn_budget_line_label(l.budget_line_id) ->> 'label')
                                     ORDER BY public.fn_budget_line_label(l.budget_line_id) ->> 'label'), '[]'::jsonb)
                       FROM public.change_order_lines l WHERE l.change_order_id = co.id))
           ORDER BY co.created_at DESC), '[]'::jsonb)
    FROM public.change_orders co LEFT JOIN public.users u ON u.id = co.requested_by
   WHERE co.contract_id = p_contract_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_contract(p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_contracts(p_organization_id, p_project_id, p_actor);  -- the project check
  IF NOT EXISTS (SELECT 1 FROM public.contracts WHERE id = p_contract_id AND project_id = p_project_id
                    AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Contract not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN public.fn_contract_json(p_contract_id, public.fn_user_can_bid(p_organization_id, p_project_id, p_actor))
         || jsonb_build_object('signature', public.fn_contract_signature(p_contract_id),
                               'original_amount', (SELECT original_contract_amount FROM public.contracts WHERE id = p_contract_id),
                               'change_orders', public.fn_contract_change_orders(p_contract_id));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- A contract with a change order in approval can't be voided underneath it.
CREATE OR REPLACE FUNCTION public.fn_void_contract(
  p_organization_id UUID, p_project_id UUID, p_contract_id UUID, p_reason TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  c public.contracts := public.fn_contract_for_edit(p_organization_id, p_project_id, p_contract_id, p_actor);
BEGIN
  IF c.status NOT IN ('draft', 'executed') THEN
    RAISE EXCEPTION 'This contract can''t be voided' USING ERRCODE = 'PT409';
  END IF;
  IF NULLIF(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION 'Say why it is void' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.invoices WHERE contract_id = c.id AND deleted_at IS NULL
                AND status NOT IN ('rejected', 'cancelled')) THEN
    RAISE EXCEPTION 'The contract has invoices, so it can''t be voided' USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.change_orders WHERE contract_id = c.id AND status = 'submitted') THEN
    RAISE EXCEPTION 'A change order is in approval; withdraw it first' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.contracts SET status = 'terminated', void_reason = btrim(p_reason) WHERE id = c.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'contract.voided', 'contract', c.id, jsonb_build_object('reason', btrim(p_reason)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- 20261148's details plus change orders.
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
  END IF;
  RETURN v;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;


REVOKE ALL ON FUNCTION public.fn_request_change_order(UUID, UUID, UUID, JSONB, UUID), public.fn_change_order_finished(UUID),
  public.fn_contract_change_orders(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_request_change_order(UUID, UUID, UUID, JSONB, UUID) TO service_role;

COMMIT;
