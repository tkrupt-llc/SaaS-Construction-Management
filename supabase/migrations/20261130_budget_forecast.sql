-- Task 7.6: forecasts. A project editor enters the expected remaining cost on a line
-- of an approved budget; empty means the automatic figure in v_budget_line_status.
-- The approved budget does not change, and each change is kept in audit_log.
BEGIN;

ALTER TABLE public.budget_lines
  ADD COLUMN forecast_note       TEXT,
  ADD COLUMN forecast_updated_by UUID REFERENCES public.users(id) ON DELETE RESTRICT,
  ADD COLUMN forecast_updated_at TIMESTAMPTZ,
  ADD CONSTRAINT chk_budget_lines_forecast_entry
    CHECK (forecast_uncommitted IS NOT NULL OR (forecast_note IS NULL AND forecast_updated_by IS NULL AND forecast_updated_at IS NULL));
COMMENT ON COLUMN public.budget_lines.forecast_uncommitted IS 'Expected remaining cost of work not yet contracted, entered by a project editor. NULL = automatic: the remaining revised budget. Zero is an entry.';
COMMENT ON COLUMN public.budget_lines.forecast_note IS 'Why the expected remaining cost was entered. Past values are in audit_log.';

CREATE TRIGGER trg_03_org_member_forecast_updated_by
  BEFORE INSERT OR UPDATE OF forecast_updated_by ON public.budget_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('forecast_updated_by');

CREATE OR REPLACE FUNCTION public.fn_budget_detail(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_edit   BOOLEAN := public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor);
  v_budget public.budgets;
  v_run    UUID;
  v_lines  JSONB;
BEGIN
  SELECT * INTO v_budget FROM public.budgets
   WHERE project_id = p_project_id AND organization_id = p_organization_id;
  IF NOT FOUND OR (v_budget.status = 'draft' AND NOT v_edit) THEN
    RETURN jsonb_build_object('budget', NULL, 'lines', '[]'::jsonb, 'totals', NULL, 'can_edit', v_edit);
  END IF;

  SELECT id INTO v_run FROM public.approval_runs
   WHERE process_key = 'budget' AND subject_id = v_budget.id AND status IN ('pending', 'on_hold');

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', s.budget_line_id, 'cost_code_id', l.cost_code_id, 'cost_code', s.cost_code,
           'cost_code_name', s.cost_code_name, 'top_code', top.code, 'top_name', top.name,
           'phase_id', l.phase_id, 'phase_name', ph.name,
           'wbs_item_id', l.wbs_item_id, 'wbs_name', w.name,
           'cost_type_id', l.cost_type_id, 'cost_type_name', t.name,
           'description', l.description, 'original_amount', s.original_amount,
           'adjustments_total', s.adjustments_total, 'revised_amount', s.revised_amount,
           'committed_cost', s.committed_cost, 'reserved_budget', s.reserved_budget,
           'approved_cost', s.approved_cost, 'paid_cost', s.paid_cost,
           'uncommitted_budget', s.uncommitted_budget, 'forecast_at_completion', s.forecast_at_completion,
           'forecast_variance', s.forecast_variance, 'forecast_uncommitted', l.forecast_uncommitted,
           'forecast_note', l.forecast_note, 'forecast_updated_at', l.forecast_updated_at,
           'forecast_updated_by_name', COALESCE(NULLIF(u.full_name, ''), u.email))
           ORDER BY s.cost_code, ph.position NULLS FIRST, w.name NULLS FIRST, t.sort_order NULLS FIRST), '[]'::jsonb)
    INTO v_lines
    FROM public.v_budget_line_status s
    JOIN public.budget_lines l ON l.id = s.budget_line_id
    LEFT JOIN public.project_phases ph ON ph.id = l.phase_id
    LEFT JOIN public.project_wbs_items w ON w.id = l.wbs_item_id
    LEFT JOIN public.cost_types t ON t.id = l.cost_type_id
    LEFT JOIN public.users u ON u.id = l.forecast_updated_by
    CROSS JOIN LATERAL (
      WITH RECURSIVE up AS (
        SELECT id, parent_id, code, name FROM public.cost_codes WHERE id = l.cost_code_id
        UNION ALL
        SELECT c.id, c.parent_id, c.code, c.name FROM public.cost_codes c JOIN up ON c.id = up.parent_id
      )
      SELECT code, name FROM up WHERE parent_id IS NULL LIMIT 1
    ) top
   WHERE s.budget_id = v_budget.id;

  RETURN jsonb_build_object(
    'budget', jsonb_build_object('id', v_budget.id, 'status', v_budget.status, 'in_review', v_run IS NOT NULL,
                                 'run_id', v_run, 'approved_by', v_budget.approved_by,
                                 'approved_at', v_budget.approved_at, 'currency', v_budget.currency),
    'lines', v_lines,
    'totals', (SELECT jsonb_build_object(
                        'budget', COALESCE(sum(revised_amount), 0), 'committed', COALESCE(sum(committed_cost), 0),
                        'paid', COALESCE(sum(paid_cost), 0), 'forecast', COALESCE(sum(forecast_at_completion), 0),
                        'remaining', COALESCE(sum(uncommitted_budget), 0), 'variance', COALESCE(sum(forecast_variance), 0))
                 FROM public.v_budget_line_status WHERE budget_id = v_budget.id),
    'can_edit', v_edit);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- p_amount NULL returns the line to the automatic figure.
CREATE OR REPLACE FUNCTION public.fn_set_budget_forecast(
  p_organization_id UUID, p_project_id UUID, p_line_id UUID, p_amount NUMERIC, p_note TEXT, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_budget public.budgets;
  v_line   public.budget_lines;
  v_note   TEXT := CASE WHEN p_amount IS NULL THEN NULL ELSE NULLIF(btrim(p_note), '') END;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  SELECT * INTO v_budget FROM public.budgets
   WHERE project_id = p_project_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO v_line FROM public.budget_lines
   WHERE id = p_line_id AND budget_id = v_budget.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
  IF v_budget.status <> 'approved' THEN
    RAISE EXCEPTION 'Forecasts open once the budget is approved' USING ERRCODE = 'PT409';
  END IF;
  IF p_amount IS NOT NULL AND p_amount < 0 THEN
    RAISE EXCEPTION 'The expected remaining cost cannot be negative' USING ERRCODE = 'PT422';
  END IF;

  UPDATE public.budget_lines
     SET forecast_uncommitted = p_amount, forecast_note = v_note,
         forecast_updated_by = CASE WHEN p_amount IS NULL THEN NULL ELSE p_actor END,
         forecast_updated_at = CASE WHEN p_amount IS NULL THEN NULL ELSE NOW() END
   WHERE id = v_line.id;

  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'budget_line.forecast_changed', 'budget_line', v_line.id,
          jsonb_build_object('from', v_line.forecast_uncommitted, 'to', p_amount, 'note', v_note));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_set_budget_forecast(UUID, UUID, UUID, NUMERIC, TEXT, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_set_budget_forecast(UUID, UUID, UUID, NUMERIC, TEXT, UUID) TO service_role;

COMMIT;
