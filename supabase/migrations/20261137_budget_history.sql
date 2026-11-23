-- Task 7.8, agreed with the user on 2026-11-23 (option A): each budget line shows its
-- history, and an approved budget can take new lines at zero, funded afterwards by a
-- change request. No snapshots, reopening or company lock rules (later, if asked).
BEGIN;

-- Adds every line, or none. A draft takes any amounts; an approved budget only lines
-- at zero (the line trigger also enforces this). Not while the budget is in review.
CREATE OR REPLACE FUNCTION public.fn_add_budget_lines(
  p_organization_id UUID, p_project_id UUID, p_lines JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_budget public.budgets;
  e        JSONB;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  SELECT * INTO v_budget FROM public.budgets
   WHERE project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Start the budget first' USING ERRCODE = 'PT404';
  END IF;
  IF v_budget.status = 'draft' THEN
    v_budget := public.fn_budget_for_edit(p_organization_id, p_project_id, p_actor);
  ELSIF EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) x WHERE COALESCE((x->>'original_amount')::numeric, 0) <> 0) THEN
    RAISE EXCEPTION 'Lines added to an approved budget start at zero; fund them with a change request'
      USING ERRCODE = 'PT422';
  END IF;

  FOR e IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    PERFORM public.fn_budget_line_taken(v_budget.id, NULL, (e->>'cost_code_id')::uuid, (e->>'phase_id')::uuid,
                                        (e->>'wbs_item_id')::uuid, (e->>'cost_type_id')::uuid);
    INSERT INTO public.budget_lines (organization_id, budget_id, cost_code_id, phase_id, wbs_item_id, cost_type_id,
                                     description, original_amount)
    VALUES (p_organization_id, v_budget.id, (e->>'cost_code_id')::uuid, (e->>'phase_id')::uuid,
            (e->>'wbs_item_id')::uuid, (e->>'cost_type_id')::uuid, NULLIF(btrim(e->>'description'), ''),
            COALESCE((e->>'original_amount')::numeric, 0));
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A line's history, oldest first: its original amount (with the budget approval or,
-- for a line added later, when it was added), each approved budget change, and each
-- forecast entry. Hidden like the budget: a draft only for project editors.
CREATE OR REPLACE FUNCTION public.fn_budget_line_history(
  p_organization_id UUID, p_project_id UUID, p_line_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_budget public.budgets;
  v_line   public.budget_lines;
  v_added_later BOOLEAN;
BEGIN
  SELECT b.* INTO v_budget FROM public.budgets b
    JOIN public.budget_lines l ON l.budget_id = b.id
   WHERE l.id = p_line_id AND b.project_id = p_project_id AND b.organization_id = p_organization_id;
  IF NOT FOUND OR (v_budget.status = 'draft'
                   AND NOT public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor)) THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO v_line FROM public.budget_lines WHERE id = p_line_id;
  v_added_later := v_budget.approved_at IS NOT NULL AND v_line.created_at > v_budget.approved_at;

  RETURN COALESCE((
    SELECT jsonb_agg(h ORDER BY h->>'at', h->>'kind')
      FROM (
        SELECT jsonb_build_object(
                 'kind', CASE WHEN v_added_later THEN 'added' ELSE 'original' END,
                 'at', CASE WHEN v_added_later OR v_budget.approved_at IS NULL THEN v_line.created_at
                            ELSE v_budget.approved_at END,
                 'amount', v_line.original_amount,
                 'by', CASE WHEN v_added_later THEN NULL
                            ELSE (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u
                                   WHERE u.id = v_budget.approved_by) END,
                 'note', CASE WHEN v_added_later THEN 'Added to the approved budget'
                              WHEN v_budget.status = 'approved' THEN 'Budget approved'
                              ELSE 'Draft amount' END) AS h
        UNION ALL
        SELECT jsonb_build_object(
                 'kind', a.kind, 'at', a.created_at, 'amount', a.amount,
                 'by', COALESCE(NULLIF(u.full_name, ''), u.email), 'note', a.reason,
                 'approved_by', (SELECT COALESCE(NULLIF(au.full_name, ''), au.email)
                                   FROM public.budget_changes c
                                   JOIN public.approval_run_steps s ON s.run_id = c.run_id AND s.decided_by IS NOT NULL
                                   JOIN public.users au ON au.id = s.decided_by
                                  WHERE c.budget_id = v_budget.id AND c.status = 'approved'
                                    AND a.reason = 'Budget change ' || c.change_number || ': ' || c.title
                                  ORDER BY s.position DESC LIMIT 1))
          FROM public.budget_adjustments a
          JOIN public.users u ON u.id = a.created_by
         WHERE a.budget_line_id = p_line_id
        UNION ALL
        SELECT jsonb_build_object(
                 'kind', 'forecast', 'at', g.created_at,
                 'amount', g.details->'to', 'previous', g.details->'from',
                 'by', COALESCE(NULLIF(u.full_name, ''), u.email), 'note', g.details->>'note')
          FROM public.audit_log g
          LEFT JOIN public.users u ON u.id = g.actor_user_id
         WHERE g.organization_id = p_organization_id AND g.entity_id = p_line_id
           AND g.action = 'budget_line.forecast_changed'
      ) rows), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_budget_line_history(UUID, UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_budget_line_history(UUID, UUID, UUID, UUID) TO service_role;

COMMIT;
