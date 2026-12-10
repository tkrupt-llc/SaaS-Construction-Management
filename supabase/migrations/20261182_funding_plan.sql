-- Funding plan (System Flow doc step 3; docs/superpowers/specs/2026-12-10-funding-plan-design.md).
-- Uses the base schema's funding_sources, funding_draws and project_cash_entries. The base view
-- v_project_cash_flow finds contracts through tasks and is not used.
BEGIN;

ALTER TABLE public.funding_draws
  ADD COLUMN phase_id UUID REFERENCES public.project_phases(id) ON DELETE SET NULL;
COMMENT ON COLUMN public.funding_draws.phase_id IS 'The project phase the money is for, if any.';

-- Funding is for people who run or oversee the project, not everyone on its team.
CREATE OR REPLACE FUNCTION public.fn_funding_can_see(p_organization_id UUID, p_project_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_user_can_see_project(p_organization_id, p_project_id, p_user)
     AND (public.fn_user_can_edit_project(p_organization_id, p_project_id, p_user)
          OR COALESCE(public.fn_member_permissions(p_organization_id, p_user) && ARRAY['projects.view_all', 'payments.manage'], FALSE));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_funding_can_edit(p_organization_id UUID, p_project_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_user_can_see_project(p_organization_id, p_project_id, p_user)
     AND (public.fn_user_can_edit_project(p_organization_id, p_project_id, p_user)
          OR COALESCE('payments.manage' = ANY (public.fn_member_permissions(p_organization_id, p_user)), FALSE))
     AND EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND status <> 'completed');
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_require_funding(p_organization_id UUID, p_project_id UUID, p_actor UUID, p_edit BOOLEAN)
RETURNS VOID AS $$
BEGIN
  IF p_actor IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.projects
                     WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT COALESCE(public.fn_funding_can_see(p_organization_id, p_project_id, p_actor), FALSE) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT p_edit THEN
    RETURN;
  END IF;
  PERFORM 1 FROM public.projects WHERE id = p_project_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND status = 'completed') THEN
    RAISE EXCEPTION 'The project is closed, so it can''t change' USING ERRCODE = 'PT409';
  END IF;
  IF NOT public.fn_funding_can_edit(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Only the project''s managers and people who manage payments can change its funding' USING ERRCODE = 'PT403';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

DROP POLICY org_read ON public.funding_sources;
CREATE POLICY team_read ON public.funding_sources FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_funding_can_see(organization_id, project_id, auth.uid()));
DROP POLICY org_read ON public.funding_draws;
CREATE POLICY team_read ON public.funding_draws FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND EXISTS (SELECT 1 FROM public.funding_sources s WHERE s.id = funding_source_id));
DROP POLICY org_read ON public.project_cash_entries;
CREATE POLICY team_read ON public.project_cash_entries FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_funding_can_see(organization_id, project_id, auth.uid()));

-- ---------------------------------------------------------------------------
-- The monthly forecast
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_project_cash(p_project_id UUID)
RETURNS JSONB AS $$
DECLARE
  v_p      public.projects;
  v_this   DATE;
  v_end    DATE;
  v_cost   NUMERIC;
  v_rest   NUMERIC;
  v_n      INTEGER;
  v_events JSONB;
  v_months JSONB;
BEGIN
  SELECT * INTO v_p FROM public.projects WHERE id = p_project_id;
  v_this := date_trunc('month', public.fn_org_today(v_p.organization_id))::date;
  SELECT COALESCE(sum(s.forecast_at_completion), 0) INTO v_cost
    FROM public.v_budget_line_status s WHERE s.project_id = p_project_id;

  -- Everything with a date: kind, month, amount. Planned money that is late counts this month.
  WITH ev AS (
    SELECT 'funding' AS kind,
           CASE WHEN d.status = 'received' THEN d.draw_month ELSE GREATEST(d.draw_month, v_this) END AS m, d.amount
      FROM public.funding_draws d JOIN public.funding_sources f ON f.id = d.funding_source_id
     WHERE f.project_id = p_project_id AND f.deleted_at IS NULL AND d.status <> 'cancelled'
    UNION ALL
    SELECT CASE e.category WHEN 'expenditure' THEN 'cost' WHEN 'debt_repayment' THEN 'repayment' ELSE 'income' END,
           CASE WHEN e.basis = 'actual' THEN e.entry_month ELSE GREATEST(e.entry_month, v_this) END, e.amount
      FROM public.project_cash_entries e WHERE e.project_id = p_project_id AND e.voided_at IS NULL
    UNION ALL
    SELECT 'cost', date_trunc('month', py.payment_date)::date, py.amount_paid
      FROM public.payments py JOIN public.invoices i ON i.id = py.invoice_id JOIN public.contracts c ON c.id = i.contract_id
     WHERE c.project_id = p_project_id AND py.status = 'confirmed'
    UNION ALL
    SELECT 'cost', GREATEST(date_trunc('month', COALESCE(i.due_date, v_this))::date, v_this),
           i.approved_payable_amount - COALESCE((SELECT sum(py.amount_paid) FROM public.payments py
                                                  WHERE py.invoice_id = i.id AND py.status = 'confirmed'), 0)
      FROM public.invoices i JOIN public.contracts c ON c.id = i.contract_id
     WHERE c.project_id = p_project_id AND i.deleted_at IS NULL AND i.status IN ('approved_for_payment', 'partially_paid')
    UNION ALL
    SELECT 'cost', GREATEST(date_trunc('month', ms.due_date)::date, v_this), ms.amount
      FROM public.contract_milestones ms JOIN public.contracts c ON c.id = ms.contract_id
     WHERE c.project_id = p_project_id AND c.status = 'executed' AND ms.done_at IS NULL AND ms.due_date IS NOT NULL
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'kind', kind, 'a', amount,
           'm', LEAST(GREATEST(m, (v_this - interval '10 years')::date), (v_this + interval '10 years')::date))), '[]'::jsonb)
    INTO v_events FROM ev WHERE amount <> 0;

  -- The rest of the forecast cost, spread evenly to the planned end date.
  SELECT GREATEST(v_cost - COALESCE(sum((x ->> 'a')::numeric), 0), 0) INTO v_rest
    FROM jsonb_array_elements(v_events) x WHERE x ->> 'kind' = 'cost';
  IF v_p.status IN ('completed', 'cancelled') THEN
    v_rest := 0;
  END IF;
  IF v_rest > 0 AND v_p.estimated_end_date IS NOT NULL THEN
    v_end := LEAST(GREATEST(date_trunc('month', v_p.estimated_end_date)::date, v_this), (v_this + interval '10 years')::date);
    v_n := (extract(year FROM age(v_end, v_this)) * 12 + extract(month FROM age(v_end, v_this)))::int + 1;
    v_events := v_events || (
      SELECT jsonb_agg(jsonb_build_object(
               'kind', 'cost', 'm', (v_this + make_interval(months => g))::date,
               'a', CASE WHEN g = v_n - 1 THEN v_rest - round(v_rest / v_n, 2) * (v_n - 1) ELSE round(v_rest / v_n, 2) END))
        FROM generate_series(0, v_n - 1) g);
  END IF;

  WITH ev AS (
    SELECT x ->> 'kind' AS kind, (x ->> 'm')::date AS m, (x ->> 'a')::numeric AS a FROM jsonb_array_elements(v_events) x),
  span AS (
    SELECT LEAST(min(m), v_this) AS first_m, GREATEST(max(m), (v_this + interval '5 months')::date) AS last_m FROM ev),
  by_month AS (
    SELECT g::date AS m,
           COALESCE(sum(ev.a) FILTER (WHERE ev.kind = 'funding'), 0) AS funding,
           COALESCE(sum(ev.a) FILTER (WHERE ev.kind = 'income'), 0) AS income,
           COALESCE(sum(ev.a) FILTER (WHERE ev.kind = 'cost'), 0) AS cost,
           COALESCE(sum(ev.a) FILTER (WHERE ev.kind = 'repayment'), 0) AS repayment
      FROM span CROSS JOIN LATERAL generate_series(span.first_m::timestamp, span.last_m::timestamp, interval '1 month') g
      LEFT JOIN ev ON ev.m = g::date
     GROUP BY g),
  net AS (SELECT b.*, funding + income - cost - repayment AS n FROM by_month b)
  SELECT jsonb_agg(jsonb_build_object(
           'month', to_char(m, 'YYYY-MM'), 'opening', closing - n, 'funding', funding, 'income', income,
           'cost', cost, 'repayment', repayment, 'closing', closing, 'past', m < v_this) ORDER BY m)
    INTO v_months FROM (SELECT net.*, sum(n) OVER (ORDER BY m) AS closing FROM net) z;

  RETURN jsonb_build_object('this_month', to_char(v_this, 'YYYY-MM'), 'months', v_months, 'cost', v_cost,
                            'undated_cost', CASE WHEN v_p.estimated_end_date IS NULL THEN v_rest ELSE 0 END);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_project_funding(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_cash JSONB;
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, FALSE);
  v_cash := public.fn_project_cash(p_project_id);
  RETURN v_cash || jsonb_build_object(
    'can_edit', public.fn_funding_can_edit(p_organization_id, p_project_id, p_actor),
    'budget_approved', EXISTS (SELECT 1 FROM public.budgets WHERE project_id = p_project_id AND status = 'approved'),
    'funding_total', (SELECT COALESCE(sum(committed_amount), 0) FROM public.funding_sources
                       WHERE project_id = p_project_id AND deleted_at IS NULL),
    'sources', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                  'id', f.id, 'source_type', f.source_type, 'name', f.name, 'amount', f.committed_amount,
                  'interest_rate_pct', f.interest_rate_pct, 'status', f.status, 'notes', f.notes,
                  'draws', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                              'id', d.id, 'month', to_char(d.draw_month, 'YYYY-MM'), 'amount', d.amount,
                              'received', d.status = 'received', 'phase_id', d.phase_id, 'notes', d.notes,
                              'late', d.status = 'planned' AND to_char(d.draw_month, 'YYYY-MM') < v_cash ->> 'this_month')
                              ORDER BY d.draw_month, d.created_at), '[]'::jsonb)
                              FROM public.funding_draws d WHERE d.funding_source_id = f.id AND d.status <> 'cancelled'))
                  ORDER BY f.created_at), '[]'::jsonb)
                  FROM public.funding_sources f WHERE f.project_id = p_project_id AND f.deleted_at IS NULL),
    'entries', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                  'id', e.id, 'category', e.category, 'month', to_char(e.entry_month, 'YYYY-MM'), 'amount', e.amount,
                  'done', e.basis = 'actual', 'description', e.description,
                  'late', e.basis = 'planned' AND to_char(e.entry_month, 'YYYY-MM') < v_cash ->> 'this_month')
                  ORDER BY e.entry_month, e.created_at), '[]'::jsonb)
                  FROM public.project_cash_entries e WHERE e.project_id = p_project_id AND e.voided_at IS NULL),
    'feasibility', (SELECT jsonb_build_object('equity', (m ->> 'equity_requirement')::numeric, 'debt', (m ->> 'debt_requirement')::numeric)
                      FROM public.opportunities o
                      JOIN public.feasibility_scenarios s ON s.opportunity_id = o.id AND s.kind = 'base'
                      CROSS JOIN LATERAL (SELECT public.fn_opportunity_metrics(s.id) AS m) x
                     WHERE o.project_id = p_project_id AND o.organization_id = p_organization_id LIMIT 1));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Changes. A NULL id adds.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_save_funding_source(
  p_organization_id UUID, p_project_id UUID, p_source_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id     UUID;
  v_amount NUMERIC := (p_data ->> 'amount')::numeric;
  v_draws  NUMERIC;
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, TRUE);
  IF p_source_id IS NULL THEN
    INSERT INTO public.funding_sources (organization_id, project_id, source_type, name, committed_amount,
                                        interest_rate_pct, status, notes, created_by)
    VALUES (p_organization_id, p_project_id, p_data ->> 'source_type', btrim(p_data ->> 'name'), v_amount,
            (p_data ->> 'interest_rate_pct')::numeric, p_data ->> 'status', NULLIF(btrim(p_data ->> 'notes'), ''), p_actor)
    RETURNING id INTO v_id;
    RETURN v_id;
  END IF;
  SELECT id INTO v_id FROM public.funding_sources
   WHERE id = p_source_id AND project_id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Funding source not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT COALESCE(sum(amount), 0) INTO v_draws
    FROM public.funding_draws WHERE funding_source_id = v_id AND status <> 'cancelled';
  IF v_amount < v_draws THEN
    RAISE EXCEPTION 'Its payments already add up to %', v_draws USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.funding_sources
     SET source_type = p_data ->> 'source_type', name = btrim(p_data ->> 'name'), committed_amount = v_amount,
         interest_rate_pct = (p_data ->> 'interest_rate_pct')::numeric, status = p_data ->> 'status',
         notes = NULLIF(btrim(p_data ->> 'notes'), '')
   WHERE id = v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_funding_source(
  p_organization_id UUID, p_project_id UUID, p_source_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, TRUE);
  PERFORM 1 FROM public.funding_sources
   WHERE id = p_source_id AND project_id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Funding source not found' USING ERRCODE = 'PT404';
  END IF;
  IF EXISTS (SELECT 1 FROM public.funding_draws WHERE funding_source_id = p_source_id AND status = 'received') THEN
    RAISE EXCEPTION 'Money has been received from this source, so it can''t be removed' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.funding_draws SET status = 'cancelled' WHERE funding_source_id = p_source_id AND status = 'planned';
  UPDATE public.funding_sources SET deleted_at = NOW() WHERE id = p_source_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_funding_draw(
  p_organization_id UUID, p_project_id UUID, p_draw_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_source   UUID := (p_data ->> 'source_id')::uuid;
  v_phase    UUID := (p_data ->> 'phase_id')::uuid;
  v_month    DATE := (p_data ->> 'month')::date;
  v_received BOOLEAN := (p_data ->> 'received')::boolean;
  v_status   TEXT := CASE WHEN v_received THEN 'received' ELSE 'planned' END;
  v_id       UUID;
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, TRUE);
  IF NOT EXISTS (SELECT 1 FROM public.funding_sources
                  WHERE id = v_source AND project_id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Funding source not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_phase IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.project_phases WHERE id = v_phase AND project_id = p_project_id) THEN
    RAISE EXCEPTION 'Phase not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_received AND v_month > public.fn_org_today(p_organization_id) THEN
    RAISE EXCEPTION 'Money can''t be received in a future month' USING ERRCODE = 'PT422';
  END IF;
  IF p_draw_id IS NULL THEN
    INSERT INTO public.funding_draws (organization_id, funding_source_id, draw_month, amount, status, received_at, phase_id, notes)
    VALUES (p_organization_id, v_source, v_month, (p_data ->> 'amount')::numeric, v_status,
            CASE WHEN v_received THEN NOW() END, v_phase, NULLIF(btrim(p_data ->> 'notes'), ''))
    RETURNING id INTO v_id;
    RETURN v_id;
  END IF;
  UPDATE public.funding_draws d
     SET draw_month = v_month, amount = (p_data ->> 'amount')::numeric, status = v_status,
         received_at = CASE WHEN v_received THEN COALESCE(d.received_at, NOW()) END, phase_id = v_phase,
         notes = NULLIF(btrim(p_data ->> 'notes'), '')
   WHERE d.id = p_draw_id AND d.funding_source_id = v_source AND d.status <> 'cancelled'
  RETURNING d.id INTO v_id;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Payment not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_funding_draw(
  p_organization_id UUID, p_project_id UUID, p_draw_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, TRUE);
  UPDATE public.funding_draws d SET status = 'cancelled'
    FROM public.funding_sources f
   WHERE d.id = p_draw_id AND f.id = d.funding_source_id AND f.project_id = p_project_id
     AND f.organization_id = p_organization_id AND d.status <> 'cancelled';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_cash_entry(
  p_organization_id UUID, p_project_id UUID, p_entry_id UUID, p_data JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_month DATE := (p_data ->> 'month')::date;
  v_done  BOOLEAN := (p_data ->> 'done')::boolean;
  v_basis TEXT := CASE WHEN v_done THEN 'actual' ELSE 'planned' END;
  v_id    UUID;
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, TRUE);
  IF v_done AND v_month > public.fn_org_today(p_organization_id) THEN
    RAISE EXCEPTION 'Money can''t be received or paid in a future month' USING ERRCODE = 'PT422';
  END IF;
  IF p_entry_id IS NULL THEN
    INSERT INTO public.project_cash_entries (organization_id, project_id, entry_month, category, basis, amount, description, created_by)
    VALUES (p_organization_id, p_project_id, v_month, p_data ->> 'category', v_basis,
            (p_data ->> 'amount')::numeric, NULLIF(btrim(p_data ->> 'description'), ''), p_actor)
    RETURNING id INTO v_id;
    RETURN v_id;
  END IF;
  UPDATE public.project_cash_entries
     SET entry_month = v_month, category = p_data ->> 'category', basis = v_basis,
         amount = (p_data ->> 'amount')::numeric, description = NULLIF(btrim(p_data ->> 'description'), '')
   WHERE id = p_entry_id AND project_id = p_project_id AND organization_id = p_organization_id AND voided_at IS NULL
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Entry not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_cash_entry(
  p_organization_id UUID, p_project_id UUID, p_entry_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_funding(p_organization_id, p_project_id, p_actor, TRUE);
  UPDATE public.project_cash_entries SET voided_at = NOW()
   WHERE id = p_entry_id AND project_id = p_project_id AND organization_id = p_organization_id AND voided_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Entry not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_funding_can_see(UUID, UUID, UUID),
  public.fn_funding_can_edit(UUID, UUID, UUID),
  public.fn_require_funding(UUID, UUID, UUID, BOOLEAN),
  public.fn_project_cash(UUID),
  public.fn_project_funding(UUID, UUID, UUID),
  public.fn_save_funding_source(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_funding_source(UUID, UUID, UUID, UUID),
  public.fn_save_funding_draw(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_funding_draw(UUID, UUID, UUID, UUID),
  public.fn_save_cash_entry(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_cash_entry(UUID, UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_project_funding(UUID, UUID, UUID),
  public.fn_save_funding_source(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_funding_source(UUID, UUID, UUID, UUID),
  public.fn_save_funding_draw(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_funding_draw(UUID, UUID, UUID, UUID),
  public.fn_save_cash_entry(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_cash_entry(UUID, UUID, UUID, UUID)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_funding_can_see(UUID, UUID, UUID) TO authenticated, service_role;

COMMIT;
