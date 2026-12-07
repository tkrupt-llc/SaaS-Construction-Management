-- Task 10.2 follow-up: budget changes keep the time they were decided, so the project report places an
-- approved change in the right period even if the row is touched later. Set by a trigger when the status
-- leaves in_review; earlier decisions take their approval run's finish time.
BEGIN;

ALTER TABLE public.budget_changes ADD COLUMN IF NOT EXISTS decided_at TIMESTAMPTZ;

UPDATE public.budget_changes bc
   SET decided_at = COALESCE(r.finished_at, bc.updated_at)
  FROM public.budget_changes x LEFT JOIN public.approval_runs r ON r.id = x.run_id
 WHERE x.id = bc.id AND bc.status <> 'in_review' AND bc.decided_at IS NULL;

CREATE OR REPLACE FUNCTION public.fn_budget_change_decided_at()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status AND OLD.status = 'in_review' AND NEW.status <> 'in_review' THEN
    NEW.decided_at := now();
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

DROP TRIGGER IF EXISTS trg_budget_changes_decided_at ON public.budget_changes;
CREATE TRIGGER trg_budget_changes_decided_at BEFORE UPDATE OF status ON public.budget_changes
  FOR EACH ROW EXECUTE FUNCTION public.fn_budget_change_decided_at();

-- The report reads the decision time (as in 20261176, with decided_at for budget changes).
CREATE OR REPLACE FUNCTION public.fn_project_report(
  p_organization_id UUID, p_project_id UUID, p_actor UUID, p_from DATE, p_to DATE)
RETURNS JSONB AS $$
DECLARE
  v_dash  JSONB := public.fn_project_dashboard(p_organization_id, p_project_id, p_actor);  -- checks access
  v_today DATE := public.fn_org_today(p_organization_id);
BEGIN
  RETURN jsonb_build_object(
    'organization', (SELECT name FROM public.organizations WHERE id = p_organization_id),
    'currency', (SELECT currency FROM public.organization_settings WHERE organization_id = p_organization_id),
    'project', (SELECT jsonb_build_object('name', p.name, 'status', p.status, 'address',
                         NULLIF(concat_ws(', ', NULLIF(p.address, ''), NULLIF(p.city, ''), NULLIF(concat_ws(' ', p.state, p.zip_code), '')), ''),
                         'client', p.client_name, 'start_date', p.start_date, 'end_date', p.estimated_end_date)
                  FROM public.projects p WHERE p.id = p_project_id),
    'from', p_from, 'to', p_to, 'today', v_today,
    'money', v_dash,

    'budget', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                 'cost_code', s.cost_code, 'name', s.cost_code_name, 'original', s.original_amount,
                 'changes', s.adjustments_total, 'budget', s.revised_amount, 'committed', s.committed_cost,
                 'approved', s.approved_cost, 'paid', s.paid_cost, 'forecast', s.forecast_at_completion,
                 'variance', s.forecast_variance) ORDER BY s.cost_code), '[]'::jsonb)
                 FROM public.v_budget_line_status s JOIN public.budgets b ON b.id = s.budget_id
                WHERE s.project_id = p_project_id AND b.status = 'approved'),

    'contracts', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'number', c.contract_number, 'title', c.title, 'vendor', v.company_name, 'status', c.status,
                    'original', c.original_contract_amount, 'value', c.contract_amount,
                    'billed', (t.x ->> 'billed')::numeric, 'retention_held', (t.x ->> 'retention_held')::numeric,
                    'paid', (t.x ->> 'paid')::numeric,
                    'percent_billed', CASE WHEN c.contract_amount > 0
                                           THEN round((t.x ->> 'billed')::numeric / c.contract_amount * 100, 1) ELSE 0 END)
                    ORDER BY c.contract_number), '[]'::jsonb)
                    FROM public.contracts c JOIN public.vendors v ON v.id = c.vendor_id
                    CROSS JOIN LATERAL (SELECT public.fn_contract_invoice_totals(c.id) AS x) t
                   WHERE c.project_id = p_project_id AND c.status IN ('executed', 'active', 'completed')),

    -- Approved in the period: budget changes and contract change orders.
    'changes', (SELECT COALESCE(jsonb_agg(r ORDER BY r ->> 'date', r ->> 'number'), '[]'::jsonb) FROM (
                  SELECT jsonb_build_object('kind', 'Budget change', 'number', '#' || bc.change_number,
                           'title', bc.title, 'amount', bc.amount, 'date', bc.decided_at::date,
                           'detail', CASE WHEN bc.funding = 'contingency' THEN 'From contingency' ELSE 'Transfer' END) AS r
                    FROM public.budget_changes bc
                   WHERE bc.project_id = p_project_id AND bc.status = 'approved'
                     AND (p_from IS NULL OR bc.decided_at::date >= p_from) AND (p_to IS NULL OR bc.decided_at::date <= p_to)
                  UNION ALL
                  SELECT jsonb_build_object('kind', 'Change order', 'number', k.change_order_code, 'title', k.title,
                           'amount', k.amount_change, 'date', k.decided_at::date,
                           'detail', c.contract_number || ' · ' || v.company_name)
                    FROM public.change_orders k JOIN public.contracts c ON c.id = k.contract_id
                    JOIN public.vendors v ON v.id = c.vendor_id
                   WHERE c.project_id = p_project_id AND k.status = 'approved'
                     AND (p_from IS NULL OR k.decided_at::date >= p_from) AND (p_to IS NULL OR k.decided_at::date <= p_to)) q),

    'invoices', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'number', i.invoice_code, 'vendor_number', i.invoice_number, 'vendor', v.company_name,
                   'contract', c.contract_number,
                   'type', CASE WHEN i.invoice_type = 'retention_release' THEN 'Retention release' ELSE 'Progress' END,
                   'date', i.invoice_date, 'due_date', i.due_date, 'status', i.status,
                   'gross', COALESCE(i.approved_gross_amount, i.gross_amount),
                   'retention', COALESCE(i.approved_retention_amount, i.retention_amount), 'tax', i.tax_amount,
                   'payable', COALESCE(i.approved_payable_amount, i.payable_amount), 'paid', x.paid)
                   ORDER BY i.invoice_date, i.invoice_code), '[]'::jsonb)
                   FROM public.invoices i JOIN public.contracts c ON c.id = i.contract_id
                   JOIN public.vendors v ON v.id = i.vendor_id
                   CROSS JOIN LATERAL (SELECT COALESCE(sum(py.amount_paid), 0) AS paid FROM public.payments py
                                        WHERE py.invoice_id = i.id AND py.status = 'confirmed') x
                  WHERE c.project_id = p_project_id AND i.deleted_at IS NULL AND i.status NOT IN ('cancelled')
                    AND (p_from IS NULL OR i.invoice_date >= p_from) AND (p_to IS NULL OR i.invoice_date <= p_to)),

    'payments', (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'date', py.payment_date, 'vendor', v.company_name, 'invoice', i.invoice_code,
                   'contract', c.contract_number, 'amount', py.amount_paid, 'method', py.payment_method,
                   'reference', py.transaction_reference) ORDER BY py.payment_date, py.created_at), '[]'::jsonb)
                   FROM public.payments py JOIN public.invoices i ON i.id = py.invoice_id
                   JOIN public.contracts c ON c.id = i.contract_id JOIN public.vendors v ON v.id = i.vendor_id
                  WHERE c.project_id = p_project_id AND py.status = 'confirmed'
                    AND (p_from IS NULL OR py.payment_date >= p_from) AND (p_to IS NULL OR py.payment_date <= p_to)),

    -- As of today: tasks past their end date and approved invoices past due.
    'late', (SELECT COALESCE(jsonb_agg(r ORDER BY r ->> 'due'), '[]'::jsonb) FROM (
               SELECT jsonb_build_object('kind', 'Task', 'name', t.name, 'due', t.end_date,
                        'days_late', v_today - t.end_date, 'amount', NULL) AS r
                 FROM public.tasks t
                WHERE t.project_id = p_project_id AND t.deleted_at IS NULL AND t.end_date < v_today
                  AND t.status NOT IN ('completed', 'cancelled')
               UNION ALL
               SELECT jsonb_build_object('kind', 'Invoice', 'name', i.invoice_code || ' · ' || v.company_name,
                        'due', i.due_date, 'days_late', v_today - i.due_date, 'amount', i.approved_payable_amount - x.paid)
                 FROM public.invoices i JOIN public.contracts c ON c.id = i.contract_id
                 JOIN public.vendors v ON v.id = i.vendor_id
                 CROSS JOIN LATERAL (SELECT COALESCE(sum(py.amount_paid), 0) AS paid FROM public.payments py
                                      WHERE py.invoice_id = i.id AND py.status = 'confirmed') x
                WHERE c.project_id = p_project_id AND i.deleted_at IS NULL
                  AND i.status IN ('approved_for_payment', 'partially_paid') AND i.due_date < v_today
                  AND i.approved_payable_amount - x.paid > 0) q));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
