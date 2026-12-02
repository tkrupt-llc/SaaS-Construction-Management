-- The approval engine calls a withdrawn request 'cancelled': a change order withdrawn
-- from Approvals is cancelled too (20261155 only knew 'withdrawn').
BEGIN;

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

  IF r.status IN ('rejected', 'cancelled', 'withdrawn') THEN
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

COMMIT;
