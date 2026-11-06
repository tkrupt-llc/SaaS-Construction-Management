-- Task 7.5: project budgets. A line needs a cost code and may add a phase, work
-- breakdown item and cost type. A budget is built as a draft by whoever can edit
-- the project, goes through the approval engine (process 'budget'), and approval
-- freezes it and shows it to the project team.
BEGIN;

-- ---------------------------------------------------------------------------
-- Lines: optional detail
-- ---------------------------------------------------------------------------
ALTER TABLE public.budget_lines
  ADD COLUMN phase_id     UUID REFERENCES public.project_phases(id)    ON DELETE RESTRICT,
  ADD COLUMN wbs_item_id  UUID REFERENCES public.project_wbs_items(id) ON DELETE RESTRICT,
  ADD COLUMN cost_type_id UUID REFERENCES public.cost_types(id)        ON DELETE RESTRICT;
COMMENT ON TABLE public.budget_lines IS 'A budget line: a cost code, with optional phase, work breakdown item and cost type. original_amount is editable while the budget is a draft.';

ALTER TABLE public.budget_lines DROP CONSTRAINT uq_budget_lines_code;
CREATE UNIQUE INDEX uq_budget_lines_detail ON public.budget_lines (
  budget_id, cost_code_id,
  COALESCE(phase_id,     '00000000-0000-0000-0000-000000000000'::uuid),
  COALESCE(wbs_item_id,  '00000000-0000-0000-0000-000000000000'::uuid),
  COALESCE(cost_type_id, '00000000-0000-0000-0000-000000000000'::uuid));
CREATE INDEX idx_budget_lines_phase ON public.budget_lines (phase_id)     WHERE phase_id IS NOT NULL;
CREATE INDEX idx_budget_lines_wbs   ON public.budget_lines (wbs_item_id)  WHERE wbs_item_id IS NOT NULL;
CREATE INDEX idx_budget_lines_type  ON public.budget_lines (cost_type_id) WHERE cost_type_id IS NOT NULL;

-- Detail must belong to the budget's project (and company), and be usable when
-- it is chosen; a line keeps a value that is turned off later.
CREATE OR REPLACE FUNCTION public.fn_budget_line_detail_rules()
RETURNS TRIGGER AS $$
DECLARE
  v_project UUID;
  v_org     UUID;
BEGIN
  SELECT project_id, organization_id INTO v_project, v_org FROM public.budgets WHERE id = NEW.budget_id;

  IF NEW.phase_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.project_phases WHERE id = NEW.phase_id AND project_id = v_project) THEN
    RAISE EXCEPTION 'That phase is not on this project' USING ERRCODE = 'PT422';
  END IF;
  IF NEW.wbs_item_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.wbs_item_id IS DISTINCT FROM OLD.wbs_item_id)
     AND NOT EXISTS (SELECT 1 FROM public.project_wbs_items
                      WHERE id = NEW.wbs_item_id AND project_id = v_project AND is_active AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'That work breakdown item is not active on this project' USING ERRCODE = 'PT422';
  END IF;
  IF NEW.cost_type_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.cost_type_id IS DISTINCT FROM OLD.cost_type_id)
     AND NOT EXISTS (SELECT 1 FROM public.cost_types
                      WHERE id = NEW.cost_type_id AND organization_id = v_org AND is_active) THEN
    RAISE EXCEPTION 'That cost type is not active' USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_03_budget_line_detail_rules
  BEFORE INSERT OR UPDATE OF budget_id, phase_id, wbs_item_id, cost_type_id ON public.budget_lines
  FOR EACH ROW EXECUTE FUNCTION public.fn_budget_line_detail_rules();

-- A phase on a budget line cannot be removed from the project.
CREATE OR REPLACE FUNCTION public.fn_project_phase_budget_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.budget_lines WHERE phase_id = OLD.id) THEN
    RAISE EXCEPTION 'This phase is used by the budget, so it cannot be removed' USING ERRCODE = 'PT409';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_project_phases_budget_guard
  BEFORE DELETE ON public.project_phases
  FOR EACH ROW EXECUTE FUNCTION public.fn_project_phase_budget_guard();

CREATE OR REPLACE FUNCTION public.fn_cost_type_in_use(p_cost_type_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.budget_lines WHERE cost_type_id = p_cost_type_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_wbs_item_in_use(p_item_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.budget_lines WHERE wbs_item_id = p_item_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Access: project editors read a draft; the team reads an approved budget.
-- ---------------------------------------------------------------------------
DROP POLICY org_read ON public.budgets;
DROP POLICY org_read ON public.budget_lines;
DROP POLICY org_read ON public.budget_adjustments;
CREATE POLICY team_read ON public.budgets FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid())
         AND (status = 'approved' OR public.fn_user_can_edit_project(organization_id, project_id, auth.uid())));
CREATE POLICY team_read ON public.budget_lines FOR SELECT TO authenticated
  USING (budget_id IN (SELECT id FROM public.budgets));
CREATE POLICY team_read ON public.budget_adjustments FOR SELECT TO authenticated
  USING (budget_line_id IN (SELECT id FROM public.budget_lines));

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------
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
           'forecast_variance', s.forecast_variance)
           ORDER BY s.cost_code, ph.position NULLS FIRST, w.name NULLS FIRST, t.sort_order NULLS FIRST), '[]'::jsonb)
    INTO v_lines
    FROM public.v_budget_line_status s
    JOIN public.budget_lines l ON l.id = s.budget_line_id
    LEFT JOIN public.project_phases ph ON ph.id = l.phase_id
    LEFT JOIN public.project_wbs_items w ON w.id = l.wbs_item_id
    LEFT JOIN public.cost_types t ON t.id = l.cost_type_id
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

-- The home page card: approved budgets on the projects this person can see.
CREATE OR REPLACE FUNCTION public.fn_budget_health(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'project_id', x.project_id, 'project_name', x.name, 'budget', x.budget, 'committed', x.committed,
           'percent_committed', CASE WHEN x.budget > 0 THEN round(x.committed / x.budget * 100, 1) ELSE 0 END,
           'over_budget', x.forecast > x.budget)
           ORDER BY x.name), '[]'::jsonb)
    FROM (
      SELECT b.project_id, p.name, sum(s.revised_amount) AS budget, sum(s.committed_cost) AS committed,
             sum(s.forecast_at_completion) AS forecast
        FROM public.budgets b
        JOIN public.projects p ON p.id = b.project_id AND p.deleted_at IS NULL
        JOIN public.v_budget_line_status s ON s.budget_id = b.id
       WHERE b.organization_id = p_organization_id AND b.status = 'approved'
         AND public.fn_user_can_see_project(p_organization_id, b.project_id, p_actor)
       GROUP BY b.project_id, p.name
    ) x;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Changing a draft
-- ---------------------------------------------------------------------------
-- The draft to change, locked, or the reason it cannot be changed.
CREATE OR REPLACE FUNCTION public.fn_budget_for_edit(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS public.budgets AS $$
DECLARE
  v_budget public.budgets;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  SELECT * INTO v_budget FROM public.budgets
   WHERE project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Start the budget first' USING ERRCODE = 'PT404';
  END IF;
  IF v_budget.status <> 'draft' THEN
    RAISE EXCEPTION 'An approved budget cannot be edited' USING ERRCODE = 'PT409';
  END IF;
  IF EXISTS (SELECT 1 FROM public.approval_runs
              WHERE process_key = 'budget' AND subject_id = v_budget.id AND status IN ('pending', 'on_hold')) THEN
    RAISE EXCEPTION 'This budget is under review' USING ERRCODE = 'PT409';
  END IF;
  RETURN v_budget;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_budget_line_taken(
  p_budget_id UUID, p_line_id UUID, p_code UUID, p_phase UUID, p_wbs UUID, p_type UUID)
RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.budget_lines
              WHERE budget_id = p_budget_id AND id IS DISTINCT FROM p_line_id AND cost_code_id = p_code
                AND phase_id IS NOT DISTINCT FROM p_phase AND wbs_item_id IS NOT DISTINCT FROM p_wbs
                AND cost_type_id IS NOT DISTINCT FROM p_type) THEN
    RAISE EXCEPTION 'The budget already has a line with this cost code and detail' USING ERRCODE = 'PT409';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_start_budget(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF EXISTS (SELECT 1 FROM public.budgets WHERE project_id = p_project_id) THEN
    RAISE EXCEPTION 'This project already has a budget' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO public.budgets (organization_id, project_id, created_by)
  VALUES (p_organization_id, p_project_id, p_actor)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Adds every line, or none. p_lines: [{cost_code_id, phase_id, wbs_item_id, cost_type_id, description, original_amount}]
CREATE OR REPLACE FUNCTION public.fn_add_budget_lines(
  p_organization_id UUID, p_project_id UUID, p_lines JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_budget public.budgets := public.fn_budget_for_edit(p_organization_id, p_project_id, p_actor);
  e        JSONB;
BEGIN
  FOR e IN SELECT value FROM jsonb_array_elements(p_lines) LOOP
    PERFORM public.fn_budget_line_taken(v_budget.id, NULL, (e->>'cost_code_id')::uuid, (e->>'phase_id')::uuid,
                                        (e->>'wbs_item_id')::uuid, (e->>'cost_type_id')::uuid);
    INSERT INTO public.budget_lines (organization_id, budget_id, cost_code_id, phase_id, wbs_item_id, cost_type_id,
                                     description, original_amount)
    VALUES (p_organization_id, v_budget.id, (e->>'cost_code_id')::uuid, (e->>'phase_id')::uuid,
            (e->>'wbs_item_id')::uuid, (e->>'cost_type_id')::uuid, NULLIF(btrim(e->>'description'), ''),
            (e->>'original_amount')::numeric);
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_changes holds only the fields being changed.
CREATE OR REPLACE FUNCTION public.fn_update_budget_line(
  p_organization_id UUID, p_project_id UUID, p_line_id UUID, p_changes JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_budget public.budgets := public.fn_budget_for_edit(p_organization_id, p_project_id, p_actor);
  v_line   public.budget_lines;
BEGIN
  SELECT * INTO v_line FROM public.budget_lines WHERE id = p_line_id AND budget_id = v_budget.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_changes ? 'cost_code_id' THEN v_line.cost_code_id := (p_changes->>'cost_code_id')::uuid; END IF;
  IF p_changes ? 'phase_id' THEN v_line.phase_id := (p_changes->>'phase_id')::uuid; END IF;
  IF p_changes ? 'wbs_item_id' THEN v_line.wbs_item_id := (p_changes->>'wbs_item_id')::uuid; END IF;
  IF p_changes ? 'cost_type_id' THEN v_line.cost_type_id := (p_changes->>'cost_type_id')::uuid; END IF;
  IF p_changes ? 'description' THEN v_line.description := NULLIF(btrim(p_changes->>'description'), ''); END IF;
  IF p_changes ? 'original_amount' THEN v_line.original_amount := (p_changes->>'original_amount')::numeric; END IF;
  PERFORM public.fn_budget_line_taken(v_budget.id, v_line.id, v_line.cost_code_id, v_line.phase_id,
                                      v_line.wbs_item_id, v_line.cost_type_id);
  UPDATE public.budget_lines
     SET cost_code_id = v_line.cost_code_id, phase_id = v_line.phase_id, wbs_item_id = v_line.wbs_item_id,
         cost_type_id = v_line.cost_type_id, description = v_line.description, original_amount = v_line.original_amount
   WHERE id = v_line.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_budget_line(
  p_organization_id UUID, p_project_id UUID, p_line_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_budget public.budgets := public.fn_budget_for_edit(p_organization_id, p_project_id, p_actor);
BEGIN
  DELETE FROM public.budget_lines WHERE id = p_line_id AND budget_id = v_budget.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Budget line not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Approval
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_submit_budget(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_budget public.budgets := public.fn_budget_for_edit(p_organization_id, p_project_id, p_actor);
  v_total  NUMERIC;
  v_name   TEXT;
  v_run    UUID;
BEGIN
  SELECT sum(original_amount) INTO v_total FROM public.budget_lines WHERE budget_id = v_budget.id;
  IF COALESCE(v_total, 0) <= 0 THEN
    RAISE EXCEPTION 'Add at least one line with an amount first' USING ERRCODE = 'PT422';
  END IF;
  SELECT name INTO v_name FROM public.projects WHERE id = p_project_id;
  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'budget', v_budget.id, p_project_id, left('Budget: ' || v_name, 200), v_total, p_actor);
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of the budget process. A rejected or withdrawn request leaves a draft.
CREATE OR REPLACE FUNCTION public.fn_budget_approval_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  v_run    public.approval_runs;
  v_by     UUID;
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id;
  IF v_run.status <> 'approved' THEN
    RETURN;
  END IF;
  SELECT decided_by INTO v_by FROM public.approval_run_steps
   WHERE run_id = p_run_id AND decided_by IS NOT NULL ORDER BY position DESC LIMIT 1;
  PERFORM set_config('app.budget_approval', 'on', true);
  UPDATE public.budgets
     SET status = 'approved', approved_by = COALESCE(v_by, v_run.submitted_by), approved_at = NOW()
   WHERE id = v_run.subject_id AND status = 'draft';
  PERFORM set_config('app.budget_approval', 'off', true);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

INSERT INTO public.approval_processes (key, label, description, has_amount, actions, sort_order, on_finish) VALUES
  ('budget', 'Budget', 'Approving a project budget before it is published to the team.', TRUE,
   ARRAY['clarification_requested', 'on_hold'], 60, 'public.fn_budget_approval_finished(uuid)'::regprocedure);

REVOKE ALL ON FUNCTION
  public.fn_budget_line_detail_rules(),
  public.fn_project_phase_budget_guard(),
  public.fn_budget_detail(UUID, UUID, UUID),
  public.fn_budget_health(UUID, UUID),
  public.fn_budget_for_edit(UUID, UUID, UUID),
  public.fn_budget_line_taken(UUID, UUID, UUID, UUID, UUID, UUID),
  public.fn_start_budget(UUID, UUID, UUID),
  public.fn_add_budget_lines(UUID, UUID, JSONB, UUID),
  public.fn_update_budget_line(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_budget_line(UUID, UUID, UUID, UUID),
  public.fn_submit_budget(UUID, UUID, UUID),
  public.fn_budget_approval_finished(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_budget_detail(UUID, UUID, UUID),
  public.fn_budget_health(UUID, UUID),
  public.fn_start_budget(UUID, UUID, UUID),
  public.fn_add_budget_lines(UUID, UUID, JSONB, UUID),
  public.fn_update_budget_line(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_budget_line(UUID, UUID, UUID, UUID),
  public.fn_submit_budget(UUID, UUID, UUID),
  public.fn_budget_approval_finished(UUID)
  TO service_role;

COMMIT;
