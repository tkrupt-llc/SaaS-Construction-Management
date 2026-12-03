-- The budget by bid package: each package's budget (its lines' revised amounts), its
-- award, its contract, what is committed (a signed contract's amount) and what is left,
-- with the lines in no package beside them. Read by everyone who sees the project.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_budget_by_package(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_budget public.budgets;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO v_budget FROM public.budgets WHERE project_id = p_project_id AND status = 'approved';
  IF NOT FOUND THEN
    RETURN jsonb_build_object('packages', '[]'::jsonb, 'unpackaged', NULL);
  END IF;

  RETURN jsonb_build_object(
    'packages', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', p.id, 'name', p.name, 'status', p.status, 'lines', x.lines, 'budget', x.budget,
               'award', CASE WHEN a.id IS NULL THEN NULL ELSE jsonb_build_object(
                          'vendor_name', v.company_name, 'amount', a.award_amount) END,
               'contract', CASE WHEN k.id IS NULL THEN NULL ELSE jsonb_build_object(
                             'id', k.id, 'number', k.contract_number, 'status', k.status, 'amount', k.contract_amount,
                             'original_amount', k.original_contract_amount) END,
               'committed', CASE WHEN k.status = 'executed' THEN k.contract_amount ELSE 0 END,
               'pending_changes', COALESCE((SELECT sum(co.amount_change) FROM public.change_orders co
                                             WHERE co.contract_id = k.id AND co.status = 'submitted'), 0),
               'remaining', x.budget - CASE WHEN k.status = 'executed' THEN k.contract_amount ELSE 0 END)
             ORDER BY p.created_at)
        FROM public.bid_packages p
        CROSS JOIN LATERAL (
          SELECT count(*) AS lines, COALESCE(sum(s.revised_amount), 0) AS budget
            FROM public.bid_package_lines pl JOIN public.v_budget_line_status s ON s.budget_line_id = pl.budget_line_id
           WHERE pl.bid_package_id = p.id) x
        LEFT JOIN public.awards a ON a.bid_package_id = p.id AND a.status = 'awarded'
        LEFT JOIN public.vendors v ON v.id = a.vendor_id
        LEFT JOIN public.contracts k ON k.award_id = a.id AND k.status <> 'terminated'
       WHERE p.project_id = p_project_id AND p.organization_id = p_organization_id AND p.status <> 'cancelled'), '[]'::jsonb),
    'unpackaged', (
      SELECT jsonb_build_object('lines', count(*), 'budget', COALESCE(sum(s.revised_amount), 0),
                                'committed', COALESCE(sum(s.committed_cost), 0),
                                'remaining', COALESCE(sum(s.revised_amount - s.committed_cost), 0))
        FROM public.v_budget_line_status s
       WHERE s.budget_id = v_budget.id
         AND NOT EXISTS (SELECT 1 FROM public.bid_package_lines pl JOIN public.bid_packages p ON p.id = pl.bid_package_id
                          WHERE pl.budget_line_id = s.budget_line_id AND p.status <> 'cancelled')));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_budget_by_package(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_budget_by_package(UUID, UUID, UUID) TO service_role;

COMMIT;
