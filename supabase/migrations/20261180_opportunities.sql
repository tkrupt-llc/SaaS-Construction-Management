-- Phase 6: opportunities and feasibility (System Flow doc steps 1, 2 and 5).
-- Builds on the base schema's opportunities, feasibility_scenarios,
-- v_feasibility_metrics and fn_feasibility_cash_flow. Go / no-go runs through the
-- approval engine (process 'go_no_go', no project), so the inbox, emails and
-- delegation apply; feasibility_reviews stays unused. Conversion creates the
-- project with its type and phases and a draft budget on the cost codes.
BEGIN;

-- ---------------------------------------------------------------------------
-- Permissions
-- ---------------------------------------------------------------------------
INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('opportunities.manage', 'Opportunities', 'Manage opportunities',
   'Add opportunities, see and edit every one, run feasibility and convert approved ones into projects.', 140),
  ('opportunities.view_all', 'Opportunities', 'View all opportunities',
   'See every opportunity and its feasibility, read-only.', 141);

INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
SELECT r.id, r.organization_id, g.permission_key
  FROM public.roles r
  JOIN (VALUES ('admin', 'opportunities.manage'), ('admin', 'opportunities.view_all'),
               ('development_manager', 'opportunities.manage'),
               ('executive', 'opportunities.view_all'), ('finance_manager', 'opportunities.view_all'),
               ('auditor', 'opportunities.view_all')) AS g(role_key, permission_key)
    ON g.role_key = r.key
ON CONFLICT DO NOTHING;

-- 20261168's function plus the opportunity permissions.
CREATE OR REPLACE FUNCTION public.fn_seed_starter_roles(p_organization_id UUID)
RETURNS VOID AS $$
  WITH starter(key, name, description, sort_order) AS (
    VALUES ('executive', 'Executive', 'Oversees every project; read-only by default.', 1),
           ('development_manager', 'Development Manager', 'Starts and develops projects.', 2),
           ('procurement_manager', 'Procurement Manager', 'Runs bidding and vendor selection.', 3),
           ('cost_controller', 'Cost Controller/QS', 'Owns the cost structure and cost control.', 4),
           ('finance_manager', 'Finance Manager', 'Reviews invoices and payments.', 5),
           ('site_engineer', 'Site Engineer', 'Works on the projects they are assigned to.', 6),
           ('auditor', 'Auditor', 'Read-only access, including audit history.', 7)
  ), grants(role_key, permission_key) AS (
    VALUES ('executive', 'members.view'), ('executive', 'projects.view_all'), ('executive', 'audit.view'),
           ('executive', 'opportunities.view_all'),
           ('development_manager', 'members.view'), ('development_manager', 'projects.view_all'),
           ('development_manager', 'projects.create'), ('development_manager', 'opportunities.manage'),
           ('procurement_manager', 'members.view'), ('procurement_manager', 'projects.view_all'),
           ('procurement_manager', 'vendors.manage'), ('procurement_manager', 'templates.manage'),
           ('cost_controller', 'members.view'), ('cost_controller', 'projects.view_all'),
           ('cost_controller', 'cost_codes.manage'),
           ('finance_manager', 'members.view'), ('finance_manager', 'projects.view_all'),
           ('finance_manager', 'cost_codes.manage'), ('finance_manager', 'payments.manage'),
           ('finance_manager', 'opportunities.view_all'),
           ('site_engineer', 'members.view'),
           ('auditor', 'members.view'), ('auditor', 'projects.view_all'), ('auditor', 'audit.view'),
           ('auditor', 'opportunities.view_all')
  ), added AS (
    INSERT INTO public.roles (organization_id, key, name, description, is_system)
    SELECT p_organization_id, s.key, s.name, s.description, FALSE
      FROM starter s
     WHERE NOT EXISTS (SELECT 1 FROM public.roles r
                        WHERE r.organization_id = p_organization_id
                          AND (r.key = s.key OR lower(r.name) = lower(s.name)))
     ORDER BY s.sort_order
    RETURNING id, organization_id, key
  )
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT a.id, a.organization_id, g.permission_key
    FROM added a JOIN grants g ON g.role_key = a.key
    JOIN public.permissions p ON p.key = g.permission_key
  ON CONFLICT DO NOTHING;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Targets for the feasibility checks
-- ---------------------------------------------------------------------------
INSERT INTO public.setting_definitions
  (key, module, label, description, value_type, default_value, min_value, max_value, allowed_levels, edit_permission, sort_order)
VALUES
  ('feasibility.min_margin_pct', 'Feasibility', 'Minimum margin (%)',
   'Feasibility flags a base case whose profit is below this share of revenue.', 'number', '15', 0, 100,
   ARRAY['organization'], 'opportunities.manage', 10),
  ('feasibility.min_contingency_pct', 'Feasibility', 'Minimum contingency (%)',
   'Feasibility flags contingency below this share of the other costs.', 'number', '5', 0, 100,
   ARRAY['organization'], 'opportunities.manage', 20),
  ('feasibility.max_financing_pct', 'Feasibility', 'Maximum financing cost (%)',
   'Feasibility flags financing costs above this share of total cost.', 'number', '10', 0, 100,
   ARRAY['organization'], 'opportunities.manage', 30);

-- ---------------------------------------------------------------------------
-- Opportunities: the go / no-go request and when it was decided
-- ---------------------------------------------------------------------------
ALTER TABLE public.opportunities
  ADD COLUMN run_id     UUID REFERENCES public.approval_runs(id) ON DELETE RESTRICT,
  ADD COLUMN decided_at TIMESTAMPTZ;
COMMENT ON COLUMN public.opportunities.run_id IS 'The latest go / no-go request.';

-- Scenarios other than the base case can be removed while the opportunity is open.
DROP TRIGGER trg_block_delete ON public.feasibility_scenarios;

CREATE OR REPLACE FUNCTION public.fn_opportunity_type_label(p_type TEXT)
RETURNS TEXT AS $$
  SELECT CASE p_type
    WHEN 'raw_land' THEN 'Raw land acquisition'
    WHEN 'horizontal_development' THEN 'Horizontal land development'
    WHEN 'vertical_residential' THEN 'Vertical residential development'
    WHEN 'commercial' THEN 'Commercial development'
    WHEN 'infrastructure' THEN 'Infrastructure development'
    WHEN 'renovation' THEN 'Renovation or redevelopment'
    WHEN 'general_contracting' THEN 'General contracting'
  END;
$$ LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp;

-- Who sees an opportunity: holders of either opportunity permission, its owner and its creator.
CREATE OR REPLACE FUNCTION public.fn_opportunity_can_see(p_organization_id UUID, p_opportunity_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_is_active_member(p_organization_id, p_user) AND EXISTS (
    SELECT 1 FROM public.opportunities o
     WHERE o.id = p_opportunity_id AND o.organization_id = p_organization_id AND o.deleted_at IS NULL
       AND (public.fn_member_permissions(p_organization_id, p_user) && ARRAY['opportunities.manage', 'opportunities.view_all']
            OR o.owner_id = p_user OR o.created_by = p_user));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_opportunity_can_edit(p_organization_id UUID, p_opportunity_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_is_active_member(p_organization_id, p_user) AND EXISTS (
    SELECT 1 FROM public.opportunities o
     WHERE o.id = p_opportunity_id AND o.organization_id = p_organization_id AND o.deleted_at IS NULL
       AND ('opportunities.manage' = ANY (public.fn_member_permissions(p_organization_id, p_user))
            OR o.owner_id = p_user OR o.created_by = p_user));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Reading through the API only; the base schema's org-wide read is replaced.
DROP POLICY org_read ON public.opportunities;
CREATE POLICY team_read ON public.opportunities FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_opportunity_can_see(organization_id, id, auth.uid()));
DROP POLICY org_read ON public.feasibility_scenarios;
CREATE POLICY team_read ON public.feasibility_scenarios FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_opportunity_can_see(organization_id, opportunity_id, auth.uid()));
DROP POLICY org_read ON public.feasibility_reviews;
CREATE POLICY team_read ON public.feasibility_reviews FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_opportunity_can_see(organization_id, opportunity_id, auth.uid()));

-- An opportunity the actor may change, in a state that allows changes.
CREATE OR REPLACE FUNCTION public.fn_require_opportunity_edit(p_organization_id UUID, p_opportunity_id UUID, p_actor UUID)
RETURNS public.opportunities AS $$
DECLARE
  o public.opportunities;
BEGIN
  IF p_actor IS NULL OR NOT public.fn_opportunity_can_see(p_organization_id, p_opportunity_id, p_actor) THEN
    RAISE EXCEPTION 'Opportunity not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT public.fn_opportunity_can_edit(p_organization_id, p_opportunity_id, p_actor) THEN
    RAISE EXCEPTION 'Only its owner or someone who manages opportunities can change it' USING ERRCODE = 'PT403';
  END IF;
  SELECT * INTO o FROM public.opportunities WHERE id = p_opportunity_id FOR UPDATE;
  IF o.status IN ('approved', 'rejected', 'converted') THEN
    RAISE EXCEPTION 'This opportunity is % and can no longer change', replace(o.status, '_', ' ') USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.approval_runs WHERE id = o.run_id AND status IN ('pending', 'on_hold')) THEN
    RAISE EXCEPTION 'The go / no-go decision is under way: withdraw it to make changes' USING ERRCODE = 'PT409';
  END IF;
  RETURN o;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_opportunity_metrics(p_scenario_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'total_development_cost', m.total_development_cost, 'gross_development_value', m.gross_development_value,
           'gross_profit', m.gross_profit, 'net_profit', m.net_profit, 'margin_pct', m.margin_pct, 'roi_pct', m.roi_pct,
           'npv', m.npv, 'irr_pct', m.irr_annual_pct, 'cost_per_unit', m.cost_per_unit, 'cost_per_sqft', m.cost_per_sqft,
           'break_even_price_per_unit', m.break_even_price_per_unit, 'break_even_occupancy_pct', m.break_even_occupancy_pct,
           'funding_requirement', m.funding_requirement, 'equity_requirement', m.equity_requirement,
           'debt_requirement', m.debt_requirement, 'peak_cash_requirement', m.peak_cash_requirement,
           'viability', m.viability)
    FROM public.v_feasibility_metrics m WHERE m.scenario_id = p_scenario_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The rule-based review of the base case (System Flow doc 2.5, without AI).
CREATE OR REPLACE FUNCTION public.fn_opportunity_checks(p_organization_id UUID, p_opportunity_id UUID)
RETURNS JSONB AS $$
DECLARE
  o          public.opportunities;
  b          public.feasibility_scenarios;
  m          JSONB;
  v_checks   JSONB := '[]'::jsonb;
  v_margin   NUMERIC := (public.fn_setting(p_organization_id, 'feasibility.min_margin_pct') #>> '{}')::numeric;
  v_cont     NUMERIC := (public.fn_setting(p_organization_id, 'feasibility.min_contingency_pct') #>> '{}')::numeric;
  v_fin      NUMERIC := (public.fn_setting(p_organization_id, 'feasibility.max_financing_pct') #>> '{}')::numeric;
  v_tdc      NUMERIC;
  v_missing  TEXT[];
  v_losing   TEXT[];
  v_past     NUMERIC;
  v_count    INTEGER;
BEGIN
  SELECT * INTO o FROM public.opportunities WHERE id = p_opportunity_id AND organization_id = p_organization_id;
  SELECT * INTO b FROM public.feasibility_scenarios WHERE opportunity_id = p_opportunity_id AND kind = 'base';
  IF NOT FOUND THEN
    RETURN v_checks;
  END IF;
  m := public.fn_opportunity_metrics(b.id);
  v_tdc := (m ->> 'total_development_cost')::numeric;

  IF v_tdc = 0 THEN
    RETURN jsonb_build_array(jsonb_build_object('key', 'no_costs', 'level', 'problem', 'message', 'No costs entered yet.'));
  END IF;
  IF (m ->> 'gross_development_value')::numeric = 0 THEN
    v_checks := v_checks || jsonb_build_object('key', 'no_revenue', 'level', 'problem', 'message', 'No revenue entered yet.');
  END IF;

  SELECT array_agg(label ORDER BY ord) INTO v_missing
    FROM (VALUES (1, 'land', b.land_cost), (2, 'legal and due diligence', b.legal_due_diligence_cost),
                 (3, 'entitlements', b.entitlement_cost), (4, 'horizontal development', b.horizontal_cost),
                 (5, 'vertical construction', b.vertical_cost), (6, 'professional fees', b.professional_fees),
                 (7, 'financing', b.financing_cost), (8, 'marketing and sales', b.marketing_sales_cost),
                 (9, 'contingency', b.contingency)) AS c(ord, label, amount)
   WHERE amount = 0;
  IF v_missing IS NOT NULL THEN
    v_checks := v_checks || jsonb_build_object('key', 'missing_costs', 'level', 'warning',
      'message', 'No cost entered for ' || array_to_string(v_missing, ', ') || '.');
  END IF;

  IF b.contingency > 0 AND v_tdc > b.contingency AND b.contingency / (v_tdc - b.contingency) * 100 < v_cont THEN
    v_checks := v_checks || jsonb_build_object('key', 'low_contingency', 'level', 'warning',
      'message', 'Contingency is ' || round(b.contingency / (v_tdc - b.contingency) * 100, 1) || '% of the other costs; the target is at least '
                 || v_cont || '%.');
  END IF;

  IF (m ->> 'margin_pct') IS NOT NULL AND (m ->> 'margin_pct')::numeric < v_margin THEN
    v_checks := v_checks || jsonb_build_object('key', 'weak_margin',
      'level', CASE WHEN (m ->> 'margin_pct')::numeric <= 0 THEN 'problem' ELSE 'warning' END,
      'message', CASE WHEN (m ->> 'margin_pct')::numeric <= 0 THEN 'The base case loses money.'
                      ELSE 'Margin is ' || (m ->> 'margin_pct') || '%, below the ' || v_margin || '% target.' END);
  END IF;

  IF b.financing_cost / v_tdc * 100 > v_fin THEN
    v_checks := v_checks || jsonb_build_object('key', 'high_financing', 'level', 'warning',
      'message', 'Financing is ' || round(b.financing_cost / v_tdc * 100, 1) || '% of total cost, above the ' || v_fin || '% limit.');
  END IF;

  SELECT array_agg(s.name ORDER BY s.created_at) INTO v_losing
    FROM public.feasibility_scenarios s
   WHERE s.opportunity_id = p_opportunity_id AND s.kind <> 'base'
     AND (public.fn_opportunity_metrics(s.id) ->> 'gross_profit')::numeric < 0;
  IF v_losing IS NOT NULL THEN
    v_checks := v_checks || jsonb_build_object('key', 'scenario_loss', 'level', 'warning',
      'message', 'Loses money in: ' || array_to_string(v_losing, ', ') || '.');
  END IF;

  -- Cost per unit against approved or converted opportunities of the same type.
  IF (m ->> 'cost_per_unit') IS NOT NULL THEN
    SELECT avg((public.fn_opportunity_metrics(s.id) ->> 'cost_per_unit')::numeric), count(*) INTO v_past, v_count
      FROM public.opportunities p JOIN public.feasibility_scenarios s ON s.opportunity_id = p.id AND s.kind = 'base'
     WHERE p.organization_id = p_organization_id AND p.id <> p_opportunity_id AND p.deleted_at IS NULL
       AND p.opportunity_type = o.opportunity_type AND p.status IN ('approved', 'converted') AND s.units > 0;
    IF v_count > 0 AND v_past > 0 AND abs((m ->> 'cost_per_unit')::numeric - v_past) / v_past > 0.25 THEN
      v_checks := v_checks || jsonb_build_object('key', 'unusual_cost_per_unit', 'level', 'warning',
        'message', 'Cost per unit is ' || round(abs((m ->> 'cost_per_unit')::numeric - v_past) / v_past * 100) || '% '
                   || CASE WHEN (m ->> 'cost_per_unit')::numeric > v_past THEN 'above' ELSE 'below' END
                   || ' the average of ' || v_count || ' past ' || lower(public.fn_opportunity_type_label(o.opportunity_type))
                   || CASE WHEN v_count = 1 THEN ' opportunity.' ELSE ' opportunities.' END);
    END IF;
  END IF;
  RETURN v_checks;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_opportunity_row(o public.opportunities)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
           'id', o.id, 'name', o.name, 'opportunity_type', o.opportunity_type,
           'type_label', public.fn_opportunity_type_label(o.opportunity_type), 'location', o.location,
           'land_area', o.land_area, 'land_area_unit', o.land_area_unit, 'gross_floor_area_sqft', o.gross_floor_area_sqft,
           'proposed_development_type', o.proposed_development_type, 'estimated_units', o.estimated_units,
           'expected_duration_months', o.expected_duration_months, 'source', o.source,
           'expected_decision_date', o.expected_decision_date, 'owner_id', o.owner_id,
           'owner_name', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = o.owner_id),
           'currency', o.currency, 'status', o.status, 'notes', o.notes, 'project_id', o.project_id,
           'project_name', (SELECT p.name FROM public.projects p WHERE p.id = o.project_id),
           'run_id', o.run_id, 'decided_at', o.decided_at,
           'in_review', EXISTS (SELECT 1 FROM public.approval_runs r WHERE r.id = o.run_id AND r.status IN ('pending', 'on_hold')),
           'created_at', o.created_at, 'updated_at', o.updated_at);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_opportunities(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(public.fn_opportunity_row(o)
                            || jsonb_build_object('base', public.fn_opportunity_metrics(s.id))
                            ORDER BY o.created_at DESC), '[]'::jsonb)
    FROM public.opportunities o
    LEFT JOIN public.feasibility_scenarios s ON s.opportunity_id = o.id AND s.kind = 'base'
   WHERE o.organization_id = p_organization_id AND o.deleted_at IS NULL
     AND public.fn_opportunity_can_see(p_organization_id, o.id, p_actor);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_opportunity_detail(p_organization_id UUID, p_opportunity_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  o      public.opportunities;
  v_edit BOOLEAN;
  v_open BOOLEAN;
  v_base UUID;
BEGIN
  IF NOT public.fn_opportunity_can_see(p_organization_id, p_opportunity_id, p_actor) THEN
    RAISE EXCEPTION 'Opportunity not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT * INTO o FROM public.opportunities WHERE id = p_opportunity_id;
  v_edit := public.fn_opportunity_can_edit(p_organization_id, p_opportunity_id, p_actor);
  v_open := EXISTS (SELECT 1 FROM public.approval_runs WHERE id = o.run_id AND status IN ('pending', 'on_hold'));
  SELECT id INTO v_base FROM public.feasibility_scenarios WHERE opportunity_id = o.id AND kind = 'base';

  RETURN jsonb_build_object(
    'opportunity', public.fn_opportunity_row(o),
    'scenarios', (SELECT COALESCE(jsonb_agg(
                     (to_jsonb(s) - 'organization_id' - 'opportunity_id' - 'created_by' - 'created_at' - 'updated_at')
                     || jsonb_build_object('metrics', public.fn_opportunity_metrics(s.id))
                     ORDER BY s.kind <> 'base', s.created_at), '[]'::jsonb)
                    FROM public.feasibility_scenarios s WHERE s.opportunity_id = o.id),
    'cash_flow', (SELECT COALESCE(jsonb_agg(jsonb_build_object('month', f.month, 'cost', round(f.cost, 2),
                                                               'revenue', round(f.revenue, 2), 'cumulative', round(f.cumulative, 2))
                                            ORDER BY f.month), '[]'::jsonb)
                    FROM public.fn_feasibility_cash_flow(v_base) f),
    'checks', public.fn_opportunity_checks(p_organization_id, o.id),
    'run', (SELECT jsonb_build_object('id', r.id, 'status', r.status, 'finished_at', r.finished_at)
              FROM public.approval_runs r WHERE r.id = o.run_id),
    'can_edit', v_edit,
    'editable', v_edit AND NOT v_open AND o.status NOT IN ('approved', 'rejected', 'converted'),
    'can_convert', v_edit AND o.status = 'approved'
                   AND 'projects.create' = ANY (public.fn_member_permissions(p_organization_id, p_actor)));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Changing
-- ---------------------------------------------------------------------------
-- Fields an opportunity takes from JSON; status follows fn_opportunity_rules.
CREATE OR REPLACE FUNCTION public.fn_opportunity_fields(p_changes JSONB)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb)
    FROM jsonb_each(COALESCE(p_changes, '{}'::jsonb))
   WHERE key IN ('name', 'opportunity_type', 'location', 'land_area', 'land_area_unit', 'gross_floor_area_sqft',
                 'proposed_development_type', 'estimated_units', 'expected_duration_months', 'source',
                 'expected_decision_date', 'owner_id', 'notes', 'status');
$$ LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_create_opportunity(p_organization_id UUID, p_actor UUID, p_details JSONB)
RETURNS UUID AS $$
DECLARE
  d    JSONB := public.fn_opportunity_fields(p_details) - 'status';
  o    public.opportunities;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'opportunities.manage');
  IF btrim(COALESCE(d ->> 'name', '')) = '' OR public.fn_opportunity_type_label(d ->> 'opportunity_type') IS NULL THEN
    RAISE EXCEPTION 'An opportunity needs a name and a type' USING ERRCODE = 'PT422';
  END IF;
  o := jsonb_populate_record(NULL::public.opportunities, d || jsonb_build_object(
         'id', gen_random_uuid(), 'organization_id', p_organization_id, 'name', btrim(d ->> 'name'), 'status', 'new',
         'created_by', p_actor, 'owner_id', COALESCE(d ->> 'owner_id', p_actor::text),
         'land_area_unit', COALESCE(d ->> 'land_area_unit', 'sqft'), 'created_at', now(), 'updated_at', now()));
  INSERT INTO public.opportunities SELECT o.*;

  INSERT INTO public.feasibility_scenarios (organization_id, opportunity_id, name, kind, units, duration_months, created_by)
  VALUES (p_organization_id, o.id, 'Base case', 'base', COALESCE(o.estimated_units, 0),
          COALESCE(o.expected_duration_months, 12), p_actor);
  RETURN o.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Only the keys present change; status moves among the open statuses only.
CREATE OR REPLACE FUNCTION public.fn_update_opportunity(
  p_organization_id UUID, p_opportunity_id UUID, p_actor UUID, p_changes JSONB)
RETURNS VOID AS $$
DECLARE
  c JSONB := public.fn_opportunity_fields(p_changes);
  o public.opportunities;
BEGIN
  o := public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  IF (c ? 'name' AND btrim(COALESCE(c ->> 'name', '')) = '')
     OR (c ? 'opportunity_type' AND public.fn_opportunity_type_label(c ->> 'opportunity_type') IS NULL)
     OR (c ? 'status' AND c ->> 'status' IS NULL) THEN
    RAISE EXCEPTION 'An opportunity needs a name, a type and a status' USING ERRCODE = 'PT422';
  END IF;
  IF c ? 'name' THEN
    c := c || jsonb_build_object('name', btrim(c ->> 'name'));
  END IF;
  o := jsonb_populate_record(o, c);
  UPDATE public.opportunities SET
    name = o.name, opportunity_type = o.opportunity_type, location = o.location, land_area = o.land_area,
    land_area_unit = COALESCE(o.land_area_unit, 'sqft'), gross_floor_area_sqft = o.gross_floor_area_sqft,
    proposed_development_type = o.proposed_development_type, estimated_units = o.estimated_units,
    expected_duration_months = o.expected_duration_months, source = o.source,
    expected_decision_date = o.expected_decision_date, owner_id = o.owner_id, notes = o.notes, status = o.status
   WHERE id = p_opportunity_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A new scenario starts as a copy of the base case with the doc's named adjustment.
CREATE OR REPLACE FUNCTION public.fn_add_feasibility_scenario(
  p_organization_id UUID, p_opportunity_id UUID, p_kind TEXT, p_name TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  b    public.feasibility_scenarios;
  k    TEXT := COALESCE(p_kind, 'custom');
  v_id UUID;
BEGIN
  PERFORM public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  IF k = 'base' OR k NOT IN ('best', 'worst', 'delayed_construction', 'higher_material_cost', 'lower_selling_price',
                             'higher_interest_rate', 'lower_occupancy', 'custom') THEN
    RAISE EXCEPTION 'Choose a scenario type' USING ERRCODE = 'PT422';
  END IF;
  SELECT * INTO b FROM public.feasibility_scenarios WHERE opportunity_id = p_opportunity_id AND kind = 'base';
  b.id := gen_random_uuid();
  b.kind := k;
  b.name := COALESCE(NULLIF(btrim(p_name), ''), CASE k
    WHEN 'best' THEN 'Best case' WHEN 'worst' THEN 'Worst case' WHEN 'delayed_construction' THEN 'Delayed construction'
    WHEN 'higher_material_cost' THEN 'Higher material cost' WHEN 'lower_selling_price' THEN 'Lower selling price'
    WHEN 'higher_interest_rate' THEN 'Higher interest rate' WHEN 'lower_occupancy' THEN 'Lower occupancy'
    ELSE 'Custom scenario' END);
  b.created_by := p_actor;
  b.created_at := now();
  b.updated_at := now();
  IF k IN ('best', 'worst') THEN
    -- Best: costs 5% lower, revenue 10% higher. Worst: costs 10% higher, revenue 10% lower, six months later.
    b.horizontal_cost := round(b.horizontal_cost * CASE k WHEN 'best' THEN 0.95 ELSE 1.10 END, 2);
    b.vertical_cost := round(b.vertical_cost * CASE k WHEN 'best' THEN 0.95 ELSE 1.10 END, 2);
    b.professional_fees := round(b.professional_fees * CASE k WHEN 'best' THEN 0.95 ELSE 1.10 END, 2);
    b.price_per_unit := round(b.price_per_unit * CASE k WHEN 'best' THEN 1.10 ELSE 0.90 END, 2);
    b.plot_sales := round(b.plot_sales * CASE k WHEN 'best' THEN 1.10 ELSE 0.90 END, 2);
    b.rental_income := round(b.rental_income * CASE k WHEN 'best' THEN 1.10 ELSE 0.90 END, 2);
    b.commercial_leasing_income := round(b.commercial_leasing_income * CASE k WHEN 'best' THEN 1.10 ELSE 0.90 END, 2);
    IF k = 'worst' THEN
      b.duration_months := LEAST(b.duration_months + 6, 240);
    END IF;
  ELSIF k = 'delayed_construction' THEN
    b.duration_months := LEAST(b.duration_months + 6, 240);
  ELSIF k = 'higher_material_cost' THEN
    b.horizontal_cost := round(b.horizontal_cost * 1.15, 2);
    b.vertical_cost := round(b.vertical_cost * 1.15, 2);
  ELSIF k = 'lower_selling_price' THEN
    b.price_per_unit := round(b.price_per_unit * 0.90, 2);
    b.plot_sales := round(b.plot_sales * 0.90, 2);
  ELSIF k = 'higher_interest_rate' THEN
    b.financing_cost := round(b.financing_cost * 1.25, 2);
    b.discount_rate_pct := LEAST(b.discount_rate_pct + 2, 100);
  ELSIF k = 'lower_occupancy' THEN
    b.occupancy_pct := GREATEST(b.occupancy_pct - 15, 0);
  END IF;
  INSERT INTO public.feasibility_scenarios SELECT b.* RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_update_feasibility_scenario(
  p_organization_id UUID, p_opportunity_id UUID, p_scenario_id UUID, p_changes JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  s public.feasibility_scenarios;
  c JSONB;
BEGIN
  PERFORM public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  SELECT * INTO s FROM public.feasibility_scenarios WHERE id = p_scenario_id AND opportunity_id = p_opportunity_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Scenario not found' USING ERRCODE = 'PT404';
  END IF;
  SELECT COALESCE(jsonb_object_agg(key, value), '{}'::jsonb) INTO c
    FROM jsonb_each(COALESCE(p_changes, '{}'::jsonb))
   WHERE key IN ('name', 'land_cost', 'legal_due_diligence_cost', 'entitlement_cost', 'horizontal_cost', 'vertical_cost',
                 'professional_fees', 'financing_cost', 'marketing_sales_cost', 'contingency', 'units', 'price_per_unit',
                 'plot_sales', 'rental_income', 'commercial_leasing_income', 'parking_revenue', 'service_charges',
                 'occupancy_pct', 'duration_months', 'sales_months', 'discount_rate_pct', 'equity_pct',
                 'profit_tax_rate_pct', 'notes')
     AND (key IN ('notes') OR value <> 'null'::jsonb);
  IF c ? 'name' AND btrim(COALESCE(c ->> 'name', '')) = '' THEN
    RAISE EXCEPTION 'A scenario needs a name' USING ERRCODE = 'PT422';
  END IF;
  s := jsonb_populate_record(s, c);
  UPDATE public.feasibility_scenarios SET
    name = btrim(s.name), land_cost = s.land_cost, legal_due_diligence_cost = s.legal_due_diligence_cost,
    entitlement_cost = s.entitlement_cost, horizontal_cost = s.horizontal_cost, vertical_cost = s.vertical_cost,
    professional_fees = s.professional_fees, financing_cost = s.financing_cost,
    marketing_sales_cost = s.marketing_sales_cost, contingency = s.contingency, units = s.units,
    price_per_unit = s.price_per_unit, plot_sales = s.plot_sales, rental_income = s.rental_income,
    commercial_leasing_income = s.commercial_leasing_income, parking_revenue = s.parking_revenue,
    service_charges = s.service_charges, occupancy_pct = s.occupancy_pct, duration_months = s.duration_months,
    sales_months = s.sales_months, discount_rate_pct = s.discount_rate_pct, equity_pct = s.equity_pct,
    profit_tax_rate_pct = s.profit_tax_rate_pct, notes = s.notes
   WHERE id = p_scenario_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_feasibility_scenario(
  p_organization_id UUID, p_opportunity_id UUID, p_scenario_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  IF EXISTS (SELECT 1 FROM public.feasibility_scenarios WHERE id = p_scenario_id AND opportunity_id = p_opportunity_id
                                                           AND kind = 'base') THEN
    RAISE EXCEPTION 'The base case cannot be removed' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.feasibility_scenarios WHERE id = p_scenario_id AND opportunity_id = p_opportunity_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Scenario not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Go / no-go
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_submit_go_no_go(p_organization_id UUID, p_opportunity_id UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  o     public.opportunities;
  v_run UUID;
BEGIN
  o := public.fn_require_opportunity_edit(p_organization_id, p_opportunity_id, p_actor);
  IF COALESCE((SELECT (public.fn_opportunity_metrics(s.id) ->> 'total_development_cost')::numeric
                 FROM public.feasibility_scenarios s WHERE s.opportunity_id = o.id AND s.kind = 'base'), 0) = 0 THEN
    RAISE EXCEPTION 'Enter the base case costs before asking for a decision' USING ERRCODE = 'PT422';
  END IF;

  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'go_no_go', o.id, NULL, left('Go / no-go: ' || o.name, 200), NULL, p_actor);
  PERFORM set_config('app.opportunity_transition', 'on', true);
  UPDATE public.opportunities SET run_id = v_run,
         status = CASE WHEN status = 'approved' THEN status ELSE 'feasibility_in_progress' END
   WHERE id = o.id;
  PERFORM set_config('app.opportunity_transition', 'off', true);
  -- No step applied: the request was approved on submission and already finished.
  PERFORM public.fn_go_no_go_finished(v_run)
     FROM public.approval_runs WHERE id = v_run AND status = 'approved';
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of go_no_go: Go approves, No-go rejects, Revise (or a withdrawn request) reopens evaluation.
CREATE OR REPLACE FUNCTION public.fn_go_no_go_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  r      public.approval_runs;
  o      public.opportunities;
  v_next TEXT;
BEGIN
  SELECT * INTO r FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO o FROM public.opportunities WHERE id = r.subject_id AND organization_id = r.organization_id FOR UPDATE;
  IF NOT FOUND OR o.status IN ('approved', 'rejected', 'converted') THEN
    RETURN;
  END IF;
  v_next := CASE r.status WHEN 'approved' THEN 'approved' WHEN 'rejected' THEN 'rejected' ELSE 'under_evaluation' END;
  PERFORM set_config('app.opportunity_transition', 'on', true);
  UPDATE public.opportunities SET status = v_next, run_id = r.id,
         decided_at = CASE WHEN v_next IN ('approved', 'rejected') THEN r.finished_at ELSE decided_at END
   WHERE id = o.id;
  PERFORM set_config('app.opportunity_transition', 'off', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

UPDATE public.approval_processes
   SET on_finish = 'public.fn_go_no_go_finished(uuid)'::regprocedure,
       description = 'Deciding whether to pursue an opportunity: go, no-go or revise.'
 WHERE key = 'go_no_go';

-- ---------------------------------------------------------------------------
-- Conversion: the approved base case becomes the project and its draft budget
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_convert_opportunity(p_organization_id UUID, p_opportunity_id UUID, p_created_by UUID)
RETURNS SETOF public.projects AS $$
DECLARE
  o       public.opportunities;
  s       public.feasibility_scenarios;
  v_type  UUID;
  v_role  UUID;
  v_p     public.projects;
  v_b     UUID;
  r       RECORD;
  v_code  UUID;
BEGIN
  IF p_created_by IS NULL OR NOT public.fn_opportunity_can_see(p_organization_id, p_opportunity_id, p_created_by) THEN
    RAISE EXCEPTION 'Opportunity not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT public.fn_opportunity_can_edit(p_organization_id, p_opportunity_id, p_created_by) THEN
    RAISE EXCEPTION 'Only its owner or someone who manages opportunities can convert it' USING ERRCODE = 'PT403';
  END IF;
  SELECT * INTO o FROM public.opportunities WHERE id = p_opportunity_id FOR UPDATE;
  IF o.status <> 'approved' THEN
    RAISE EXCEPTION 'Only an approved opportunity can become a project' USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO s FROM public.feasibility_scenarios WHERE opportunity_id = o.id AND kind = 'base';

  -- The project type of the same name, else the company's first active type.
  SELECT id INTO v_type FROM public.project_types
   WHERE organization_id = p_organization_id AND is_active
   ORDER BY lower(name) <> lower(public.fn_opportunity_type_label(o.opportunity_type)), sort_order, name LIMIT 1;
  IF v_type IS NULL THEN
    RAISE EXCEPTION 'Add a project type in Project setup first' USING ERRCODE = 'PT422';
  END IF;
  SELECT id INTO v_role FROM public.project_roles
   WHERE organization_id = p_organization_id AND is_active AND manages_project ORDER BY sort_order LIMIT 1;

  SELECT * INTO v_p FROM public.fn_create_project(
    p_organization_id, p_created_by, o.name, v_type, 'planning',
    jsonb_build_object('address', o.location,
                       'description', concat_ws(E'\n', 'From opportunity: ' || o.name, o.notes)),
    v_role);
  IF o.owner_id IS NOT NULL AND o.owner_id <> p_created_by
     AND public.fn_is_active_member(p_organization_id, o.owner_id) THEN
    INSERT INTO public.project_members (organization_id, project_id, user_id, added_by)
    VALUES (p_organization_id, v_p.id, o.owner_id, p_created_by) ON CONFLICT DO NOTHING;
  END IF;

  INSERT INTO public.budgets (organization_id, project_id, currency, notes, created_by)
  VALUES (p_organization_id, v_p.id, o.currency, 'From the approved feasibility of ' || o.name, p_created_by)
  RETURNING id INTO v_b;
  FOR r IN
    SELECT * FROM (VALUES
      ('01', s.land_cost, FALSE),
      ('02', s.legal_due_diligence_cost + s.entitlement_cost, FALSE),
      ('03', s.professional_fees, FALSE),
      ('04', s.horizontal_cost, FALSE),
      ('05', s.vertical_cost, FALSE),
      ('07', s.marketing_sales_cost, FALSE),
      ('08', s.financing_cost, FALSE),
      ('09', s.contingency, TRUE)
    ) AS m(code, amount, is_contingency) WHERE m.amount > 0
  LOOP
    SELECT id INTO v_code FROM public.cost_codes
     WHERE organization_id = p_organization_id AND parent_id IS NULL AND lower(code) = r.code
       AND deleted_at IS NULL AND is_active;
    IF v_code IS NULL THEN
      RAISE EXCEPTION 'Cost code % is missing or inactive: restore it in Cost codes before converting', r.code
        USING ERRCODE = 'PT422';
    END IF;
    INSERT INTO public.budget_lines (organization_id, budget_id, cost_code_id, original_amount, description, is_contingency)
    VALUES (p_organization_id, v_b, v_code, r.amount, 'From feasibility', r.is_contingency);
  END LOOP;

  PERFORM set_config('app.opportunity_transition', 'on', true);
  UPDATE public.opportunities SET status = 'converted', project_id = v_p.id WHERE id = o.id;
  PERFORM set_config('app.opportunity_transition', 'off', true);
  RETURN NEXT v_p;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION
  public.fn_seed_starter_roles(UUID),
  public.fn_opportunity_can_see(UUID, UUID, UUID),
  public.fn_opportunity_can_edit(UUID, UUID, UUID),
  public.fn_require_opportunity_edit(UUID, UUID, UUID),
  public.fn_opportunity_metrics(UUID),
  public.fn_opportunity_checks(UUID, UUID),
  public.fn_opportunity_row(public.opportunities),
  public.fn_opportunities(UUID, UUID),
  public.fn_opportunity_detail(UUID, UUID, UUID),
  public.fn_create_opportunity(UUID, UUID, JSONB),
  public.fn_update_opportunity(UUID, UUID, UUID, JSONB),
  public.fn_add_feasibility_scenario(UUID, UUID, TEXT, TEXT, UUID),
  public.fn_update_feasibility_scenario(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_feasibility_scenario(UUID, UUID, UUID, UUID),
  public.fn_submit_go_no_go(UUID, UUID, UUID),
  public.fn_go_no_go_finished(UUID),
  public.fn_convert_opportunity(UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_seed_starter_roles(UUID),
  public.fn_opportunities(UUID, UUID),
  public.fn_opportunity_detail(UUID, UUID, UUID),
  public.fn_create_opportunity(UUID, UUID, JSONB),
  public.fn_update_opportunity(UUID, UUID, UUID, JSONB),
  public.fn_add_feasibility_scenario(UUID, UUID, TEXT, TEXT, UUID),
  public.fn_update_feasibility_scenario(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_feasibility_scenario(UUID, UUID, UUID, UUID),
  public.fn_submit_go_no_go(UUID, UUID, UUID),
  public.fn_go_no_go_finished(UUID),
  public.fn_convert_opportunity(UUID, UUID, UUID)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_opportunity_can_see(UUID, UUID, UUID) TO authenticated, service_role;

COMMIT;
