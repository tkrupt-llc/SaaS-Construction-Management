-- Phase 9, task 8: approved invoices and payments as rows for a CSV download (QuickBooks or other
-- accounting). Invoices come one row per billed line, so each can go to its own account; a retention
-- release has one row. Dates filter on the invoice date and the payment date. For Manage payments.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_export_invoices(p_organization_id UUID, p_from DATE, p_to DATE)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(r ORDER BY r ->> 'invoice_date', r ->> 'our_number', r ->> 'cost_code'), '[]'::jsonb) FROM (
    SELECT jsonb_build_object(
             'vendor', v.company_name, 'invoice_number', i.invoice_number, 'our_number', i.invoice_code,
             'type', CASE WHEN i.invoice_type = 'retention_release' THEN 'Retention release' ELSE 'Progress' END,
             'invoice_date', i.invoice_date, 'due_date', i.due_date, 'status', i.status,
             'project', p.name, 'contract', c.contract_number,
             'cost_code', COALESCE(lb.label ->> 'label', 'Retention'),
             'line_amount', COALESCE(il.amount, i.approved_gross_amount),
             'invoice_gross', i.approved_gross_amount, 'retention', i.approved_retention_amount, 'tax', i.tax_amount,
             'payable', i.approved_payable_amount,
             'paid', COALESCE((SELECT sum(py.amount_paid) FROM public.payments py
                                WHERE py.invoice_id = i.id AND py.status = 'confirmed'), 0),
             'currency', i.currency) AS r
      FROM public.invoices i
      JOIN public.contracts c ON c.id = i.contract_id
      JOIN public.projects p ON p.id = c.project_id
      JOIN public.vendors v ON v.id = i.vendor_id
      LEFT JOIN public.invoice_lines il ON il.invoice_id = i.id
      LEFT JOIN LATERAL (SELECT public.fn_budget_line_label(il.budget_line_id) AS label) lb ON il.invoice_id IS NOT NULL
     WHERE i.organization_id = p_organization_id AND i.deleted_at IS NULL
       AND i.status IN ('approved_for_payment', 'partially_paid', 'paid')
       AND (p_from IS NULL OR i.invoice_date >= p_from) AND (p_to IS NULL OR i.invoice_date <= p_to)) q;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_export_payments(p_organization_id UUID, p_from DATE, p_to DATE)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'payment_date', py.payment_date, 'vendor', v.company_name, 'invoice_number', i.invoice_number,
           'our_number', i.invoice_code, 'project', p.name, 'contract', c.contract_number,
           'amount', py.amount_paid, 'currency', py.currency, 'method', py.payment_method,
           'reference', py.transaction_reference,
           'status', CASE WHEN py.status = 'reversed' THEN 'Undone' ELSE 'Paid' END,
           'undo_reason', py.reversal_reason, 'notes', py.notes,
           'recorded_by', COALESCE(NULLIF(u.full_name, ''), u.email))
           ORDER BY py.payment_date, py.created_at), '[]'::jsonb)
    FROM public.payments py
    JOIN public.invoices i ON i.id = py.invoice_id
    JOIN public.contracts c ON c.id = i.contract_id
    JOIN public.projects p ON p.id = c.project_id
    JOIN public.vendors v ON v.id = i.vendor_id
    LEFT JOIN public.users u ON u.id = py.recorded_by
   WHERE py.organization_id = p_organization_id
     AND (p_from IS NULL OR py.payment_date >= p_from) AND (p_to IS NULL OR py.payment_date <= p_to);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_export_invoices(UUID, DATE, DATE), public.fn_export_payments(UUID, DATE, DATE)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_export_invoices(UUID, DATE, DATE), public.fn_export_payments(UUID, DATE, DATE)
  TO service_role;

COMMIT;
