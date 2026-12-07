-- Phase 9, task 7: approved and paid cost on the budget.
-- Before, a contract's approved and paid amounts were spread over its budget lines by the contract's
-- split. Invoices now bill named lines, so each line counts what was billed on it: approved cost is its
-- amount on approved invoices, paid cost the payments' share of it (without tax; retention counts when
-- the release is paid). The budget totals and the By bid package card gain Approved and Paid,
-- and the contracts list shows what each signed contract has billed, held and paid.
BEGIN;

CREATE OR REPLACE VIEW public.v_budget_line_status WITH (security_invoker = true) AS
SELECT bl.organization_id,
    b.project_id,
    b.id AS budget_id,
    bl.id AS budget_line_id,
    cc.code AS cost_code,
    cc.name AS cost_code_name,
    bl.original_amount,
    COALESCE(adj.total, 0::numeric) AS adjustments_total,
    bl.original_amount + COALESCE(adj.total, 0::numeric) AS revised_amount,
    COALESCE(al.committed, 0::numeric) AS committed_cost,
    COALESCE(al.reserved, 0::numeric) AS reserved_budget,
    COALESCE(act.approved, 0::numeric) AS approved_cost,
    round(COALESCE(act.paid, 0::numeric) + COALESCE(rel.paid, 0::numeric), 2) AS paid_cost,
    bl.original_amount + COALESCE(adj.total, 0::numeric) - COALESCE(al.committed, 0::numeric) - COALESCE(al.reserved, 0::numeric) AS uncommitted_budget,
    COALESCE(al.committed, 0::numeric) + COALESCE(al.reserved, 0::numeric)
      + COALESCE(bl.forecast_uncommitted, GREATEST(bl.original_amount + COALESCE(adj.total, 0::numeric) - COALESCE(al.committed, 0::numeric) - COALESCE(al.reserved, 0::numeric), 0::numeric)) AS forecast_at_completion,
    bl.original_amount + COALESCE(adj.total, 0::numeric)
      - (COALESCE(al.committed, 0::numeric) + COALESCE(al.reserved, 0::numeric)
         + COALESCE(bl.forecast_uncommitted, GREATEST(bl.original_amount + COALESCE(adj.total, 0::numeric) - COALESCE(al.committed, 0::numeric) - COALESCE(al.reserved, 0::numeric), 0::numeric))) AS forecast_variance
   FROM budget_lines bl
     JOIN budgets b ON b.id = bl.budget_id
     JOIN cost_codes cc ON cc.id = bl.cost_code_id
     LEFT JOIN LATERAL (SELECT sum(budget_adjustments.amount) AS total
           FROM budget_adjustments WHERE budget_adjustments.budget_line_id = bl.id) adj ON true
     LEFT JOIN LATERAL (SELECT sum(a.amount) FILTER (WHERE c.status::text = ANY (ARRAY['executed', 'active', 'completed'])) AS committed,
            sum(a.amount) FILTER (WHERE c.status::text = 'sent_for_signature') AS reserved
           FROM contract_budget_allocations a JOIN contracts c ON c.id = a.contract_id
          WHERE a.budget_line_id = bl.id) al ON true
     -- Approved cost: the line's amounts on approved invoices. Paid: each payment's share of the line,
     -- without tax and without the retention held back (that is paid when released).
     LEFT JOIN LATERAL (SELECT sum(il.amount) AS approved,
            sum(il.amount / NULLIF(i.gross_amount, 0) * (i.gross_amount - i.retention_amount) / NULLIF(i.payable_amount, 0)
                * COALESCE((SELECT sum(py.amount_paid) FROM payments py WHERE py.invoice_id = i.id AND py.status = 'confirmed'), 0)) AS paid
           FROM invoice_lines il JOIN invoices i ON i.id = il.invoice_id
          WHERE il.budget_line_id = bl.id AND i.deleted_at IS NULL AND i.invoice_type IN ('progress', 'final')
            AND i.status IN ('approved_for_payment', 'partially_paid', 'paid')) act ON true
     -- Retention paid on release: shared over the contract's lines by their approved amounts.
     LEFT JOIN LATERAL (SELECT sum(r.paid * x.line_gross / NULLIF(x.total_gross, 0)) AS paid
           FROM (SELECT ri.contract_id, sum(py.amount_paid) AS paid
                   FROM invoices ri JOIN payments py ON py.invoice_id = ri.id AND py.status = 'confirmed'
                  WHERE ri.invoice_type = 'retention_release' AND ri.deleted_at IS NULL
                    AND ri.contract_id IN (SELECT i.contract_id FROM invoice_lines il JOIN invoices i ON i.id = il.invoice_id
                                            WHERE il.budget_line_id = bl.id)
                  GROUP BY ri.contract_id) r
           CROSS JOIN LATERAL (SELECT sum(il.amount) FILTER (WHERE il.budget_line_id = bl.id) AS line_gross, sum(il.amount) AS total_gross
                                 FROM invoice_lines il JOIN invoices i ON i.id = il.invoice_id
                                WHERE i.contract_id = r.contract_id AND i.deleted_at IS NULL
                                  AND i.invoice_type IN ('progress', 'final') AND i.status IN ('approved_for_payment', 'partially_paid', 'paid')) x) rel ON true;

CREATE OR REPLACE FUNCTION public.fn_budget_detail(p_organization_id uuid, p_project_id uuid, p_actor uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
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
           'forecast_updated_by_name', COALESCE(NULLIF(u.full_name, ''), u.email),
           'is_contingency', l.is_contingency)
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
                        'approved', COALESCE(sum(approved_cost), 0), 'paid', COALESCE(sum(paid_cost), 0), 'forecast', COALESCE(sum(forecast_at_completion), 0),
                        'remaining', COALESCE(sum(uncommitted_budget), 0), 'variance', COALESCE(sum(forecast_variance), 0),
                        'contingency_left', COALESCE(sum(uncommitted_budget) FILTER (
                          WHERE budget_line_id IN (SELECT id FROM public.budget_lines
                                                    WHERE budget_id = v_budget.id AND is_contingency)), 0))
                 FROM public.v_budget_line_status WHERE budget_id = v_budget.id),
    'can_edit', v_edit);
END;
$function$;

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
               'approved', x.approved, 'paid', x.paid,
               'pending_changes', COALESCE((SELECT sum(co.amount_change) FROM public.change_orders co
                                             WHERE co.contract_id = k.id AND co.status = 'submitted'), 0),
               'remaining', x.budget - CASE WHEN k.status = 'executed' THEN k.contract_amount ELSE 0 END)
             ORDER BY p.created_at)
        FROM public.bid_packages p
        CROSS JOIN LATERAL (
          SELECT count(*) AS lines, COALESCE(sum(s.revised_amount), 0) AS budget,
                 COALESCE(sum(s.approved_cost), 0) AS approved, COALESCE(sum(s.paid_cost), 0) AS paid
            FROM public.bid_package_lines pl JOIN public.v_budget_line_status s ON s.budget_line_id = pl.budget_line_id
           WHERE pl.bid_package_id = p.id) x
        LEFT JOIN public.awards a ON a.bid_package_id = p.id AND a.status = 'awarded'
        LEFT JOIN public.vendors v ON v.id = a.vendor_id
        LEFT JOIN public.contracts k ON k.award_id = a.id AND k.status <> 'terminated'
       WHERE p.project_id = p_project_id AND p.organization_id = p_organization_id AND p.status <> 'cancelled'), '[]'::jsonb),
    'unpackaged', (
      SELECT jsonb_build_object('lines', count(*), 'budget', COALESCE(sum(s.revised_amount), 0),
                                'committed', COALESCE(sum(s.committed_cost), 0),
                                'approved', COALESCE(sum(s.approved_cost), 0), 'paid', COALESCE(sum(s.paid_cost), 0),
                                'remaining', COALESCE(sum(s.revised_amount - s.committed_cost), 0))
        FROM public.v_budget_line_status s
       WHERE s.budget_id = v_budget.id
         AND NOT EXISTS (SELECT 1 FROM public.bid_package_lines pl JOIN public.bid_packages p ON p.id = pl.bid_package_id
                          WHERE pl.budget_line_id = s.budget_line_id AND p.status <> 'cancelled')));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The contracts list shows each signed contract's billed, retention held and paid.
CREATE OR REPLACE FUNCTION public.fn_contracts(p_organization_id uuid, p_project_id uuid, p_actor uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object(
             'id', c.id, 'contract_number', c.contract_number, 'contract_type', c.contract_type, 'status', c.status,
             'title', c.title, 'amount', c.contract_amount, 'currency', c.currency, 'vendor_id', c.vendor_id,
             'vendor_name', v.company_name, 'package_id', a.bid_package_id, 'signed_at', c.signed_at,
             'created_at', c.created_at,
             'invoice_totals', CASE WHEN c.status = 'executed' THEN public.fn_contract_invoice_totals(c.id) END,
             'signature_status', (SELECT e.status FROM public.docusign_envelopes e WHERE e.contract_id = c.id
                                   ORDER BY e.created_at DESC LIMIT 1)) ORDER BY c.created_at DESC)
      FROM public.contracts c
      JOIN public.vendors v ON v.id = c.vendor_id
      JOIN public.awards a ON a.id = c.award_id
     WHERE c.project_id = p_project_id AND c.organization_id = p_organization_id), '[]'::jsonb);
END;
$function$;

COMMIT;
