-- Task 10.1: dashboards and forecast (option B, docs/superpowers/specs/2026-12-07-dashboards-design.md).
--   * one project's money in one place, and its cash flow: six months paid, six months expected
--   * a portfolio of every project the member can see, with the same cash flow added up
--   * a budget alert when a project's forecast runs a set percent over its budget
BEGIN;

ALTER TABLE public.organization_settings
  ADD COLUMN budget_alert_percent NUMERIC(5,2) NOT NULL DEFAULT 5 CHECK (budget_alert_percent BETWEEN 0 AND 100);
COMMENT ON COLUMN public.organization_settings.budget_alert_percent IS
  'A project is flagged when its forecast at completion is this many percent or more over its budget.';

-- Projects whose alert went out; a row is removed once the project is back under, so the next crossing alerts again.
CREATE TABLE public.project_budget_alerts (
  project_id       UUID PRIMARY KEY REFERENCES public.projects(id) ON DELETE CASCADE,
  organization_id  UUID NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  variance_percent NUMERIC(8,1) NOT NULL,
  alerted_at       TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
ALTER TABLE public.project_budget_alerts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.project_budget_alerts FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, DELETE ON public.project_budget_alerts TO service_role;

INSERT INTO public.notification_catalog
  (key, label, description, email_available, in_app_available, email_default, in_app_default, sort_order)
VALUES ('budget_alert', 'Budget alerts', 'A project''s forecast runs over its budget by your organization''s alert level.',
        TRUE, TRUE, TRUE, TRUE, 60)
ON CONFLICT (key) DO NOTHING;

-- One project's money: the approved budget, its contracts and their invoices.
CREATE OR REPLACE FUNCTION public.fn_project_money(p_project_id UUID)
RETURNS JSONB AS $$
  WITH p AS (SELECT id, organization_id FROM public.projects WHERE id = p_project_id),
  lines AS (
    SELECT COALESCE(sum(s.original_amount), 0) AS original_budget, COALESCE(sum(s.revised_amount), 0) AS budget,
           COALESCE(sum(s.committed_cost), 0) AS committed, COALESCE(sum(s.uncommitted_budget), 0) AS uncommitted,
           COALESCE(sum(s.approved_cost), 0) AS approved_cost, COALESCE(sum(s.paid_cost), 0) AS paid_cost,
           COALESCE(sum(s.forecast_at_completion), 0) AS forecast, count(*) > 0 AS has_budget
      FROM public.v_budget_line_status s JOIN public.budgets b ON b.id = s.budget_id
     WHERE s.project_id = p_project_id AND b.status = 'approved'),
  inv AS (
    SELECT COALESCE(sum(i.gross_amount) FILTER (WHERE i.status IN ('submitted', 'on_hold')), 0) AS in_review,
           count(*) FILTER (WHERE i.status IN ('submitted', 'on_hold')) AS in_review_count,
           COALESCE(sum(i.approved_payable_amount - x.paid) FILTER (WHERE i.status IN ('approved_for_payment', 'partially_paid')), 0) AS payables,
           count(*) FILTER (WHERE i.status IN ('approved_for_payment', 'partially_paid') AND i.due_date < public.fn_org_today(i.organization_id)
                              AND i.approved_payable_amount - x.paid > 0) AS overdue_count,
           COALESCE(sum(i.approved_payable_amount - x.paid) FILTER (WHERE i.status IN ('approved_for_payment', 'partially_paid')
                              AND i.due_date < public.fn_org_today(i.organization_id)), 0) AS overdue_amount
      FROM public.invoices i JOIN public.contracts c ON c.id = i.contract_id
      CROSS JOIN LATERAL (SELECT COALESCE(sum(py.amount_paid), 0) AS paid FROM public.payments py
                           WHERE py.invoice_id = i.id AND py.status = 'confirmed') x
     WHERE c.project_id = p_project_id AND i.deleted_at IS NULL),
  ret AS (
    SELECT COALESCE(sum((public.fn_contract_invoice_totals(c.id) ->> 'retention_held')::numeric), 0) AS held
      FROM public.contracts c WHERE c.project_id = p_project_id AND c.status IN ('executed', 'completed')),
  co AS (
    SELECT count(*) AS n, COALESCE(sum(k.amount_change), 0) AS amount
      FROM public.change_orders k JOIN public.contracts c ON c.id = k.contract_id
     WHERE c.project_id = p_project_id AND k.status = 'submitted'),
  late AS (
    SELECT count(*) AS n FROM public.tasks t, p
     WHERE t.project_id = p_project_id AND t.deleted_at IS NULL AND t.end_date < public.fn_org_today(p.organization_id)
       AND t.status NOT IN ('completed', 'cancelled'))
  SELECT jsonb_build_object(
    'has_budget', l.has_budget,
    'original_budget', l.original_budget, 'budget', l.budget, 'committed', l.committed, 'uncommitted', l.uncommitted,
    'in_review', inv.in_review, 'in_review_count', inv.in_review_count,
    'approved_cost', l.approved_cost, 'paid', l.paid_cost, 'payables', inv.payables, 'retention_held', ret.held,
    'forecast', l.forecast, 'cost_to_complete', GREATEST(l.forecast - l.approved_cost, 0),
    'variance', l.budget - l.forecast,
    'variance_percent', CASE WHEN l.budget > 0 THEN round((l.forecast - l.budget) / l.budget * 100, 1) ELSE 0 END,
    'percent_committed', CASE WHEN l.budget > 0 THEN round(l.committed / l.budget * 100, 1) ELSE 0 END,
    'pending_change_orders', co.n, 'pending_change_amount', co.amount,
    'overdue_count', inv.overdue_count, 'overdue_amount', inv.overdue_amount,
    'late_tasks', late.n)
    FROM lines l, inv, ret, co, late;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Twelve months for the given projects: six paid, then this month and five more expected.
-- Expected = approved invoices left to pay (by due date) and milestones not yet done (by due date);
-- whatever is already due counts in this month.
CREATE OR REPLACE FUNCTION public.fn_cash_flow(p_organization_id UUID, p_project_ids UUID[])
RETURNS JSONB AS $$
  WITH t AS (SELECT date_trunc('month', public.fn_org_today(p_organization_id))::date AS this_month),
  months AS (SELECT (t.this_month + make_interval(months => g))::date AS m FROM t, generate_series(-6, 5) g),
  paid AS (
    SELECT date_trunc('month', py.payment_date)::date AS m, sum(py.amount_paid) AS amount
      FROM public.payments py JOIN public.invoices i ON i.id = py.invoice_id JOIN public.contracts c ON c.id = i.contract_id
     WHERE c.project_id = ANY (p_project_ids) AND py.status = 'confirmed' AND c.organization_id = p_organization_id
     GROUP BY 1),
  owed AS (
    SELECT GREATEST(date_trunc('month', COALESCE(i.due_date, t.this_month))::date, t.this_month) AS m,
           i.approved_payable_amount - COALESCE((SELECT sum(py.amount_paid) FROM public.payments py
                                                  WHERE py.invoice_id = i.id AND py.status = 'confirmed'), 0) AS amount
      FROM public.invoices i JOIN public.contracts c ON c.id = i.contract_id, t
     WHERE c.project_id = ANY (p_project_ids) AND c.organization_id = p_organization_id AND i.deleted_at IS NULL
       AND i.status IN ('approved_for_payment', 'partially_paid')
    UNION ALL
    SELECT GREATEST(date_trunc('month', ms.due_date)::date, t.this_month), ms.amount
      FROM public.contract_milestones ms JOIN public.contracts c ON c.id = ms.contract_id, t
     WHERE c.project_id = ANY (p_project_ids) AND c.organization_id = p_organization_id AND c.status = 'executed'
       AND ms.done_at IS NULL AND ms.due_date IS NOT NULL),
  expected AS (SELECT m, sum(amount) AS amount FROM owed GROUP BY m)
  SELECT jsonb_agg(jsonb_build_object(
           'month', to_char(months.m, 'YYYY-MM'),
           'paid', CASE WHEN months.m < t.this_month THEN COALESCE(paid.amount, 0) END,
           'expected', CASE WHEN months.m >= t.this_month THEN COALESCE(expected.amount, 0) END,
           'paid_so_far', CASE WHEN months.m = t.this_month THEN COALESCE(paid.amount, 0) END)
         ORDER BY months.m)
    FROM months CROSS JOIN t
    LEFT JOIN paid ON paid.m = months.m
    LEFT JOIN expected ON expected.m = months.m;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_budget_alert_percent(p_organization_id UUID)
RETURNS NUMERIC AS $$
  SELECT COALESCE((SELECT budget_alert_percent FROM public.organization_settings WHERE organization_id = p_organization_id), 5);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_project_dashboard(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_money JSONB;
  v_alert NUMERIC := public.fn_budget_alert_percent(p_organization_id);
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  v_money := public.fn_project_money(p_project_id);
  RETURN v_money || jsonb_build_object(
    'alert_percent', v_alert,
    'over_alert', (v_money ->> 'has_budget')::boolean AND (v_money ->> 'variance_percent')::numeric >= v_alert
                  AND (v_money ->> 'variance_percent')::numeric > 0,
    'cash_flow', public.fn_cash_flow(p_organization_id, ARRAY[p_project_id]));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Every project the member can see that has an approved budget or a signed contract.
CREATE OR REPLACE FUNCTION public.fn_portfolio(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_alert NUMERIC := public.fn_budget_alert_percent(p_organization_id);
  v_ids   UUID[];
  v_rows  JSONB;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.memberships WHERE organization_id = p_organization_id AND user_id = p_actor AND is_active) THEN
    RAISE EXCEPTION 'Not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  SELECT array_agg(p.id) INTO v_ids
    FROM public.projects p
   WHERE p.organization_id = p_organization_id AND p.deleted_at IS NULL AND p.status <> 'cancelled'
     AND public.fn_user_can_see_project(p_organization_id, p.id, p_actor)
     AND (EXISTS (SELECT 1 FROM public.budgets b WHERE b.project_id = p.id AND b.status = 'approved')
          OR EXISTS (SELECT 1 FROM public.contracts c WHERE c.project_id = p.id AND c.status IN ('executed', 'completed')));
  SELECT COALESCE(jsonb_agg(x.r ORDER BY x.name), '[]'::jsonb) INTO v_rows
    FROM (SELECT p.name, jsonb_build_object('project_id', p.id, 'project_name', p.name, 'status', p.status)
                 || m.money
                 || jsonb_build_object('over_alert', (m.money ->> 'has_budget')::boolean
                                        AND (m.money ->> 'variance_percent')::numeric >= v_alert
                                        AND (m.money ->> 'variance_percent')::numeric > 0) AS r
            FROM public.projects p CROSS JOIN LATERAL (SELECT public.fn_project_money(p.id) AS money) m
           WHERE p.id = ANY (COALESCE(v_ids, '{}'))) x;
  RETURN jsonb_build_object(
    'alert_percent', v_alert,
    'currency', (SELECT currency FROM public.organization_settings WHERE organization_id = p_organization_id),
    'projects', v_rows,
    'cash_flow', public.fn_cash_flow(p_organization_id, COALESCE(v_ids, '{}')));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_budget_alert(p_organization_id UUID, p_percent NUMERIC, p_actor UUID)
RETURNS NUMERIC AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  IF p_percent IS NULL OR p_percent < 0 OR p_percent > 100 THEN
    RAISE EXCEPTION 'Enter a percent from 0 to 100' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.organization_settings (organization_id, budget_alert_percent, updated_by)
  VALUES (p_organization_id, round(p_percent, 2), p_actor)
  ON CONFLICT (organization_id) DO UPDATE SET budget_alert_percent = EXCLUDED.budget_alert_percent,
                                              updated_by = EXCLUDED.updated_by, updated_at = NOW();
  RETURN round(p_percent, 2);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Run by the email worker every few hours: one alert per crossing, to owners, admins and the project team.
CREATE OR REPLACE FUNCTION public.fn_queue_budget_alerts()
RETURNS INTEGER AS $$
DECLARE
  r       RECORD;
  u       RECORD;
  v_count INTEGER := 0;
  v_title TEXT;
BEGIN
  FOR r IN
    SELECT p.id, p.organization_id, p.name, m.money, public.fn_budget_alert_percent(p.organization_id) AS alert,
           (SELECT currency FROM public.organization_settings s WHERE s.organization_id = p.organization_id) AS currency
      FROM public.projects p CROSS JOIN LATERAL (SELECT public.fn_project_money(p.id) AS money) m
     WHERE p.deleted_at IS NULL AND p.status NOT IN ('completed', 'cancelled')
       AND EXISTS (SELECT 1 FROM public.budgets b WHERE b.project_id = p.id AND b.status = 'approved')
  LOOP
    IF (r.money ->> 'variance_percent')::numeric > 0 AND (r.money ->> 'variance_percent')::numeric >= r.alert THEN
      CONTINUE WHEN EXISTS (SELECT 1 FROM public.project_budget_alerts WHERE project_id = r.id);
      INSERT INTO public.project_budget_alerts (project_id, organization_id, variance_percent)
      VALUES (r.id, r.organization_id, (r.money ->> 'variance_percent')::numeric);
      v_title := left(r.name || ' is forecast ' || (r.money ->> 'variance_percent') || '% over budget', 200);
      FOR u IN
        SELECT DISTINCT us.email FROM public.users us
          JOIN public.memberships ms ON ms.user_id = us.id AND ms.organization_id = r.organization_id AND ms.is_active
         WHERE ms.role IN ('owner', 'admin')
            OR EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = r.id AND pm.user_id = us.id)
      LOOP
        PERFORM public.fn_queue_email(r.organization_id, u.email, 'user', 'general', 'budget_alert',
          jsonb_build_object('title', v_title, 'project_name', r.name, 'currency', r.currency,
                             'variance_percent', r.money ->> 'variance_percent', 'alert_percent', r.alert,
                             'budget', r.money ->> 'budget', 'forecast', r.money ->> 'forecast'),
          'project', r.id);
        v_count := v_count + 1;
      END LOOP;
    ELSE
      DELETE FROM public.project_budget_alerts WHERE project_id = r.id;
    END IF;
  END LOOP;
  RETURN v_count;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_project_money(UUID), public.fn_cash_flow(UUID, UUID[]), public.fn_budget_alert_percent(UUID),
  public.fn_project_dashboard(UUID, UUID, UUID), public.fn_portfolio(UUID, UUID), public.fn_save_budget_alert(UUID, NUMERIC, UUID),
  public.fn_queue_budget_alerts() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_project_dashboard(UUID, UUID, UUID), public.fn_portfolio(UUID, UUID),
  public.fn_save_budget_alert(UUID, NUMERIC, UUID), public.fn_queue_budget_alerts(), public.fn_budget_alert_percent(UUID)
  TO service_role;

COMMIT;
