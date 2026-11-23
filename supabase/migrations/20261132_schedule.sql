-- Task 7.9: project tasks and the schedule baseline. A task can now exist before
-- bidding, so its bid-era fields become optional. A schedule goes through the
-- approval engine (process 'schedule_baseline'); approval copies each task's dates to
-- its baseline.
BEGIN;

ALTER TABLE public.tasks
  ALTER COLUMN trade_id DROP NOT NULL,
  ALTER COLUMN phase    DROP NOT NULL,
  ALTER COLUMN bid_type DROP NOT NULL,
  ADD COLUMN project_phase_id    UUID REFERENCES public.project_phases(id)    ON DELETE RESTRICT,
  ADD COLUMN wbs_item_id         UUID REFERENCES public.project_wbs_items(id) ON DELETE RESTRICT,
  ADD COLUMN cost_code_id        UUID REFERENCES public.cost_codes(id)        ON DELETE RESTRICT,
  ADD COLUMN responsible_user_id UUID REFERENCES public.users(id)             ON DELETE RESTRICT,
  ADD COLUMN start_date          DATE,
  ADD COLUMN end_date            DATE,
  ADD COLUMN baseline_start      DATE,
  ADD COLUMN baseline_end        DATE,
  ADD CONSTRAINT chk_tasks_dates CHECK (end_date >= start_date);
COMMENT ON TABLE public.tasks IS 'Work on a project: planned with dates and a baseline, and later bid and contracted. Soft-deleted.';
COMMENT ON COLUMN public.tasks.baseline_end IS 'End date in the last approved schedule baseline. NULL until a baseline includes this task.';
CREATE INDEX idx_tasks_project_phase ON public.tasks (project_phase_id) WHERE project_phase_id IS NOT NULL;
CREATE INDEX idx_tasks_wbs ON public.tasks (wbs_item_id) WHERE wbs_item_id IS NOT NULL;
CREATE INDEX idx_tasks_cost_code ON public.tasks (cost_code_id) WHERE cost_code_id IS NOT NULL;
CREATE INDEX idx_tasks_responsible ON public.tasks (responsible_user_id) WHERE responsible_user_id IS NOT NULL;

-- Detail must belong to this project and company, and be usable when it is chosen.
CREATE OR REPLACE FUNCTION public.fn_task_detail_rules()
RETURNS TRIGGER AS $$
BEGIN
  IF NEW.project_phase_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.project_phase_id IS DISTINCT FROM OLD.project_phase_id)
     AND NOT EXISTS (SELECT 1 FROM public.project_phases WHERE id = NEW.project_phase_id AND project_id = NEW.project_id) THEN
    RAISE EXCEPTION 'That phase is not on this project' USING ERRCODE = 'PT422';
  END IF;
  IF NEW.wbs_item_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.wbs_item_id IS DISTINCT FROM OLD.wbs_item_id)
     AND NOT EXISTS (SELECT 1 FROM public.project_wbs_items
                      WHERE id = NEW.wbs_item_id AND project_id = NEW.project_id AND is_active AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'That work breakdown item is not active on this project' USING ERRCODE = 'PT422';
  END IF;
  IF NEW.cost_code_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.cost_code_id IS DISTINCT FROM OLD.cost_code_id)
     AND NOT EXISTS (SELECT 1 FROM public.cost_codes
                      WHERE id = NEW.cost_code_id AND organization_id = NEW.organization_id
                        AND is_active AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'That cost code is not active' USING ERRCODE = 'PT422';
  END IF;
  IF NEW.responsible_user_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.responsible_user_id IS DISTINCT FROM OLD.responsible_user_id)
     AND NOT EXISTS (SELECT 1 FROM public.project_members
                      WHERE project_id = NEW.project_id AND user_id = NEW.responsible_user_id) THEN
    RAISE EXCEPTION 'The responsible person must be on the project team' USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_03_task_detail_rules
  BEFORE INSERT OR UPDATE OF project_phase_id, wbs_item_id, cost_code_id, responsible_user_id ON public.tasks
  FOR EACH ROW EXECUTE FUNCTION public.fn_task_detail_rules();

-- Items a live task uses cannot be removed.
CREATE OR REPLACE FUNCTION public.fn_project_phase_task_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.tasks WHERE project_phase_id = OLD.id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'This phase is used by a task, so it cannot be removed' USING ERRCODE = 'PT409';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE TRIGGER trg_project_phases_task_guard
  BEFORE DELETE ON public.project_phases
  FOR EACH ROW EXECUTE FUNCTION public.fn_project_phase_task_guard();

CREATE OR REPLACE FUNCTION public.fn_cost_code_in_use(p_cost_code_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.budget_lines WHERE cost_code_id = p_cost_code_id)
      OR EXISTS (SELECT 1 FROM public.tasks WHERE cost_code_id = p_cost_code_id AND deleted_at IS NULL);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_wbs_item_in_use(p_item_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.budget_lines WHERE wbs_item_id = p_item_id)
      OR EXISTS (SELECT 1 FROM public.tasks WHERE wbs_item_id = p_item_id AND deleted_at IS NULL);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The project team reads tasks.
DROP POLICY org_read ON public.tasks;
CREATE POLICY team_read ON public.tasks FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));

CREATE TABLE public.schedule_baselines (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id      UUID         NOT NULL REFERENCES public.projects(id)      ON DELETE RESTRICT,
  status          VARCHAR(12)  NOT NULL DEFAULT 'in_review'
                               CHECK (status IN ('in_review', 'approved', 'rejected', 'withdrawn')),
  run_id          UUID         REFERENCES public.approval_runs(id)          ON DELETE RESTRICT,
  requested_by    UUID         NOT NULL REFERENCES public.users(id)         ON DELETE RESTRICT,
  approved_at     TIMESTAMPTZ,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE public.schedule_baselines IS 'Each time a project schedule is submitted as a baseline. The latest approved one set the baseline dates on tasks.';
CREATE INDEX idx_schedule_baselines_project ON public.schedule_baselines (project_id, created_at DESC);
CREATE UNIQUE INDEX uq_schedule_baselines_open ON public.schedule_baselines (project_id) WHERE status = 'in_review';

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.schedule_baselines
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_schedule_baselines_updated_at BEFORE UPDATE ON public.schedule_baselines
  FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();

ALTER TABLE public.schedule_baselines ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_read ON public.schedule_baselines FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
REVOKE ALL ON public.schedule_baselines FROM anon, authenticated;
GRANT SELECT ON public.schedule_baselines TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.schedule_baselines TO service_role;

-- Reading. Status: in_review, else approved once a baseline exists, else none.
CREATE OR REPLACE FUNCTION public.fn_project_schedule(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_open     public.schedule_baselines;
  v_approved public.schedule_baselines;
  v_tasks    JSONB;
BEGIN
  SELECT * INTO v_open FROM public.schedule_baselines
   WHERE project_id = p_project_id AND organization_id = p_organization_id AND status = 'in_review';
  SELECT * INTO v_approved FROM public.schedule_baselines
   WHERE project_id = p_project_id AND organization_id = p_organization_id AND status = 'approved'
   ORDER BY approved_at DESC LIMIT 1;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', t.id, 'name', t.name, 'description', t.description,
           'phase_id', t.project_phase_id, 'phase_name', ph.name,
           'wbs_item_id', t.wbs_item_id, 'wbs_name', w.name,
           'cost_code_id', t.cost_code_id, 'cost_code', c.code, 'cost_code_name', c.name,
           'responsible_user_id', t.responsible_user_id,
           'responsible_name', COALESCE(NULLIF(u.full_name, ''), u.email),
           'start_date', t.start_date, 'end_date', t.end_date,
           'baseline_start', t.baseline_start, 'baseline_end', t.baseline_end,
           'slip_days', t.end_date - t.baseline_end)
           ORDER BY ph.position NULLS LAST, t.start_date NULLS LAST, t.name), '[]'::jsonb)
    INTO v_tasks
    FROM public.tasks t
    LEFT JOIN public.project_phases ph ON ph.id = t.project_phase_id
    LEFT JOIN public.project_wbs_items w ON w.id = t.wbs_item_id
    LEFT JOIN public.cost_codes c ON c.id = t.cost_code_id
    LEFT JOIN public.users u ON u.id = t.responsible_user_id
   WHERE t.project_id = p_project_id AND t.organization_id = p_organization_id AND t.deleted_at IS NULL;

  RETURN jsonb_build_object(
    'tasks', v_tasks,
    'schedule', jsonb_build_object(
      'status', CASE WHEN v_open.id IS NOT NULL THEN 'in_review' WHEN v_approved.id IS NOT NULL THEN 'approved' ELSE 'none' END,
      'run_id', v_open.run_id, 'approved_at', v_approved.approved_at),
    'can_edit', public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor));
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Checks the caller can change this project's schedule now.
CREATE OR REPLACE FUNCTION public.fn_schedule_for_edit(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  PERFORM 1 FROM public.projects WHERE id = p_project_id FOR UPDATE;
  IF EXISTS (SELECT 1 FROM public.schedule_baselines WHERE project_id = p_project_id AND status = 'in_review') THEN
    RAISE EXCEPTION 'This schedule is under review' USING ERRCODE = 'PT409';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_task_id NULL adds a task. p_changes holds only the fields being changed.
CREATE OR REPLACE FUNCTION public.fn_save_task(
  p_organization_id UUID, p_project_id UUID, p_task_id UUID, p_changes JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_task  public.tasks;
  v_order INTEGER;
BEGIN
  PERFORM public.fn_schedule_for_edit(p_organization_id, p_project_id, p_actor);
  IF p_task_id IS NOT NULL THEN
    SELECT * INTO v_task FROM public.tasks
     WHERE id = p_task_id AND project_id = p_project_id AND organization_id = p_organization_id
       AND deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Task not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;

  IF p_changes ? 'name' THEN v_task.name := btrim(p_changes->>'name'); END IF;
  IF btrim(COALESCE(v_task.name, '')) = '' THEN
    RAISE EXCEPTION 'Add a task name' USING ERRCODE = 'PT422';
  END IF;
  IF p_changes ? 'description' THEN v_task.description := NULLIF(btrim(p_changes->>'description'), ''); END IF;
  IF p_changes ? 'phase_id' THEN v_task.project_phase_id := (p_changes->>'phase_id')::uuid; END IF;
  IF p_changes ? 'wbs_item_id' THEN v_task.wbs_item_id := (p_changes->>'wbs_item_id')::uuid; END IF;
  IF p_changes ? 'cost_code_id' THEN v_task.cost_code_id := (p_changes->>'cost_code_id')::uuid; END IF;
  IF p_changes ? 'responsible_user_id' THEN v_task.responsible_user_id := (p_changes->>'responsible_user_id')::uuid; END IF;
  IF p_changes ? 'start_date' THEN v_task.start_date := (p_changes->>'start_date')::date; END IF;
  IF p_changes ? 'end_date' THEN v_task.end_date := (p_changes->>'end_date')::date; END IF;
  IF v_task.end_date < v_task.start_date THEN
    RAISE EXCEPTION 'The end date cannot be before the start date' USING ERRCODE = 'PT422';
  END IF;

  IF p_task_id IS NULL THEN
    SELECT COALESCE(max(sort_order), 0) + 1 INTO v_order FROM public.tasks WHERE project_id = p_project_id;
    INSERT INTO public.tasks (organization_id, project_id, name, description, project_phase_id, wbs_item_id, cost_code_id,
                              responsible_user_id, start_date, end_date, sort_order, created_by)
    VALUES (p_organization_id, p_project_id, v_task.name, v_task.description, v_task.project_phase_id, v_task.wbs_item_id,
            v_task.cost_code_id, v_task.responsible_user_id, v_task.start_date, v_task.end_date, v_order, p_actor);
  ELSE
    UPDATE public.tasks
       SET name = v_task.name, description = v_task.description, project_phase_id = v_task.project_phase_id,
           wbs_item_id = v_task.wbs_item_id, cost_code_id = v_task.cost_code_id,
           responsible_user_id = v_task.responsible_user_id, start_date = v_task.start_date, end_date = v_task.end_date
     WHERE id = p_task_id;
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_task(
  p_organization_id UUID, p_project_id UUID, p_task_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_schedule_for_edit(p_organization_id, p_project_id, p_actor);
  UPDATE public.tasks SET deleted_at = NOW()
   WHERE id = p_task_id AND project_id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_submit_schedule(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id   UUID;
  v_run  UUID;
  v_name TEXT;
BEGIN
  PERFORM public.fn_schedule_for_edit(p_organization_id, p_project_id, p_actor);
  IF NOT EXISTS (SELECT 1 FROM public.tasks WHERE project_id = p_project_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Add at least one task first' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tasks WHERE project_id = p_project_id AND deleted_at IS NULL
                AND (start_date IS NULL OR end_date IS NULL)) THEN
    RAISE EXCEPTION 'Every task needs a start and an end date' USING ERRCODE = 'PT422';
  END IF;
  SELECT name INTO v_name FROM public.projects WHERE id = p_project_id;
  INSERT INTO public.schedule_baselines (organization_id, project_id, requested_by)
  VALUES (p_organization_id, p_project_id, p_actor) RETURNING id INTO v_id;
  SELECT id INTO v_run FROM public.fn_start_approval(
    p_organization_id, 'schedule_baseline', v_id, p_project_id, left('Schedule baseline: ' || v_name, 200), NULL, p_actor);
  UPDATE public.schedule_baselines SET run_id = v_run WHERE id = v_id;
  RETURN v_run;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- on_finish of the schedule_baseline process.
CREATE OR REPLACE FUNCTION public.fn_schedule_baseline_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  v_run  public.approval_runs;
  v_base public.schedule_baselines;
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO v_base FROM public.schedule_baselines WHERE id = v_run.subject_id FOR UPDATE;
  IF NOT FOUND OR v_base.status <> 'in_review' THEN
    RETURN;
  END IF;
  IF v_run.status <> 'approved' THEN
    UPDATE public.schedule_baselines
       SET status = CASE WHEN v_run.status = 'rejected' THEN 'rejected' ELSE 'withdrawn' END
     WHERE id = v_base.id;
    RETURN;
  END IF;
  UPDATE public.tasks SET baseline_start = start_date, baseline_end = end_date
   WHERE project_id = v_base.project_id AND deleted_at IS NULL;
  UPDATE public.schedule_baselines SET status = 'approved', approved_at = NOW() WHERE id = v_base.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

INSERT INTO public.approval_processes (key, label, description, has_amount, actions, sort_order, on_finish) VALUES
  ('schedule_baseline', 'Schedule baseline', 'Approving a project schedule as the baseline to compare progress against.', FALSE,
   ARRAY['clarification_requested', 'on_hold'], 67, 'public.fn_schedule_baseline_finished(uuid)'::regprocedure);

REVOKE ALL ON FUNCTION
  public.fn_task_detail_rules(),
  public.fn_project_phase_task_guard(),
  public.fn_project_schedule(UUID, UUID, UUID),
  public.fn_schedule_for_edit(UUID, UUID, UUID),
  public.fn_save_task(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_task(UUID, UUID, UUID, UUID),
  public.fn_submit_schedule(UUID, UUID, UUID),
  public.fn_schedule_baseline_finished(UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION
  public.fn_project_schedule(UUID, UUID, UUID),
  public.fn_save_task(UUID, UUID, UUID, JSONB, UUID),
  public.fn_delete_task(UUID, UUID, UUID, UUID),
  public.fn_submit_schedule(UUID, UUID, UUID),
  public.fn_schedule_baseline_finished(UUID)
  TO service_role;

COMMIT;
