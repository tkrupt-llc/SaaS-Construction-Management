BEGIN;

-- Approval time limits (Phase 4): a step may say "days to complete: N, business
-- or calendar days". A request's step copies it, and gets its due date (in the
-- organization's timezone) when it becomes current. paused_on is used by the
-- paused clock (20261106).

ALTER TABLE public.approval_steps
  ADD COLUMN due_days SMALLINT CHECK (due_days BETWEEN 1 AND 365),
  ADD COLUMN due_day_type VARCHAR(10) CHECK (due_day_type IN ('business', 'calendar')),
  ADD CONSTRAINT chk_approval_steps_due CHECK ((due_days IS NULL) = (due_day_type IS NULL));

ALTER TABLE public.approval_run_steps
  ADD COLUMN due_days SMALLINT CHECK (due_days BETWEEN 1 AND 365),
  ADD COLUMN due_day_type VARCHAR(10) CHECK (due_day_type IN ('business', 'calendar')),
  ADD COLUMN due_on DATE,
  ADD COLUMN paused_on DATE,
  ADD CONSTRAINT chk_approval_run_steps_due CHECK ((due_days IS NULL) = (due_day_type IS NULL));
COMMENT ON COLUMN public.approval_run_steps.due_on IS 'Last day to decide this step, in the organization''s timezone; NULL when the step has no time limit or is not current yet.';
COMMENT ON COLUMN public.approval_run_steps.paused_on IS 'The day the clock stopped (on hold, or waiting for a clarification answer); NULL while it runs.';

-- The due date of a step that becomes current on p_from; NULL without a limit.
CREATE OR REPLACE FUNCTION public.fn_approval_due_on(p_organization_id UUID, p_from DATE, p_days SMALLINT, p_type TEXT)
RETURNS DATE AS $$
  SELECT CASE WHEN p_days IS NULL THEN NULL
              WHEN p_type = 'calendar' THEN p_from + p_days
              ELSE public.fn_add_business_days(p_organization_id, p_from, p_days) END;
$$ LANGUAGE sql STABLE SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_approval_chain(
  p_organization_id UUID, p_process_key TEXT, p_project_id UUID, p_steps JSONB, p_actor UUID
)
RETURNS SETOF public.approval_chains AS $$
DECLARE
  p        public.approval_processes;
  v_chain  public.approval_chains;
  v_step   JSONB;
  v_pos    INTEGER := 0;
  v_role   TEXT;
  v_user   UUID;
  v_above  NUMERIC;
  v_up_to  NUMERIC;
  v_acts   TEXT[];
  v_due    SMALLINT;
  v_unit   TEXT;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  SELECT * INTO p FROM public.approval_processes WHERE key = p_process_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown approval process: %', p_process_key USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('projects', p_project_id, p_organization_id);
  IF p_steps IS NULL OR jsonb_typeof(p_steps) <> 'array' OR jsonb_array_length(p_steps) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'A chain needs between 1 and 10 steps' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.approval_chains (organization_id, process_key, project_id, updated_by)
  VALUES (p_organization_id, p_process_key, p_project_id, p_actor)
  ON CONFLICT (organization_id, process_key, (COALESCE(project_id, '00000000-0000-0000-0000-000000000000'::uuid)))
  DO UPDATE SET updated_by = EXCLUDED.updated_by, updated_at = NOW()
  RETURNING * INTO v_chain;
  DELETE FROM public.approval_steps WHERE chain_id = v_chain.id;

  FOR v_step IN SELECT value FROM jsonb_array_elements(p_steps) LOOP
    v_pos := v_pos + 1;
    IF jsonb_typeof(v_step) <> 'object' OR btrim(COALESCE(v_step ->> 'name', '')) = '' THEN
      RAISE EXCEPTION 'Step %: give the step a name', v_pos USING ERRCODE = 'PT422';
    END IF;
    v_role := NULLIF(v_step ->> 'approver_role', '');
    v_user := NULLIF(v_step ->> 'approver_user_id', '')::uuid;
    IF (v_role IS NULL) = (v_user IS NULL) THEN
      RAISE EXCEPTION 'Step %: choose either a role or a person to approve', v_pos USING ERRCODE = 'PT422';
    END IF;
    IF v_role IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.roles WHERE organization_id = p_organization_id AND key = v_role) THEN
      RAISE EXCEPTION 'Step %: unknown role %', v_pos, v_role USING ERRCODE = 'PT422';
    END IF;
    v_above := public.fn_approval_step_amount(v_step, 'applies_above', v_pos, p);
    v_up_to := public.fn_approval_step_amount(v_step, 'applies_up_to', v_pos, p);
    IF v_up_to <= v_above THEN
      RAISE EXCEPTION 'Step %: the upper amount must be more than the lower one', v_pos USING ERRCODE = 'PT422';
    END IF;
    IF COALESCE(jsonb_typeof(v_step -> 'allowed_actions'), 'null') NOT IN ('array', 'null') THEN
      RAISE EXCEPTION 'Step %: allowed actions must be a list', v_pos USING ERRCODE = 'PT422';
    END IF;
    v_acts := ARRAY(SELECT DISTINCT jsonb_array_elements_text(COALESCE(v_step -> 'allowed_actions', '[]')) ORDER BY 1);
    IF NOT v_acts <@ p.actions THEN
      RAISE EXCEPTION 'Step %: % requests do not support %', v_pos, p.label,
        array_to_string(ARRAY(SELECT unnest(v_acts) EXCEPT SELECT unnest(p.actions)), ', ') USING ERRCODE = 'PT422';
    END IF;

    v_due := NULLIF(v_step ->> 'due_days', '')::smallint;
    v_unit := NULLIF(v_step ->> 'due_day_type', '');
    IF (v_due IS NULL) <> (v_unit IS NULL) OR v_due NOT BETWEEN 1 AND 365 OR v_unit NOT IN ('business', 'calendar') THEN
      RAISE EXCEPTION 'Step %: give the days to complete (1 to 365) and whether they are business or calendar days', v_pos
        USING ERRCODE = 'PT422';
    END IF;

    INSERT INTO public.approval_steps
      (chain_id, organization_id, position, name, approver_role, approver_user_id, applies_above, applies_up_to,
       allowed_actions, due_days, due_day_type)
    VALUES (v_chain.id, p_organization_id, v_pos, btrim(v_step ->> 'name'), v_role, v_user, v_above, v_up_to, v_acts,
            v_due, v_unit);
  END LOOP;

  RETURN NEXT v_chain;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_start_approval(
  p_organization_id UUID, p_process_key TEXT, p_subject_id UUID, p_project_id UUID,
  p_title TEXT, p_amount NUMERIC, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  p        public.approval_processes;
  v_chain  UUID;
  v_run    public.approval_runs;
  v_count  INTEGER;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.memberships
                  WHERE organization_id = p_organization_id AND user_id = p_actor AND is_active) THEN
    RAISE EXCEPTION 'Not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  SELECT * INTO p FROM public.approval_processes WHERE key = p_process_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown approval process: %', p_process_key USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('projects', p_project_id, p_organization_id);
  IF p_subject_id IS NULL OR btrim(COALESCE(p_title, '')) = '' THEN
    RAISE EXCEPTION 'A request needs its record and a title' USING ERRCODE = 'PT422';
  END IF;
  IF p.has_amount AND (p_amount IS NULL OR p_amount < 0) THEN
    RAISE EXCEPTION '% requests need an amount of zero or more', p.label USING ERRCODE = 'PT422';
  END IF;
  IF NOT p.has_amount AND p_amount IS NOT NULL THEN
    RAISE EXCEPTION '% requests have no amount', p.label USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.approval_runs
              WHERE process_key = p_process_key AND subject_id = p_subject_id AND status IN ('pending', 'on_hold')) THEN
    RAISE EXCEPTION 'This record already has a request under way' USING ERRCODE = 'PT409';
  END IF;

  SELECT id INTO v_chain FROM public.approval_chains
   WHERE organization_id = p_organization_id AND process_key = p_process_key
     AND (project_id = p_project_id OR project_id IS NULL)
   ORDER BY project_id NULLS LAST LIMIT 1;
  IF v_chain IS NULL THEN
    RAISE EXCEPTION 'No approval rules are set for %', p.label USING ERRCODE = 'PT409';
  END IF;

  INSERT INTO public.approval_runs
    (organization_id, process_key, subject_id, project_id, title, requested_amount, current_amount,
     current_position, submitted_by)
  VALUES (p_organization_id, p_process_key, p_subject_id, p_project_id, btrim(p_title), p_amount, p_amount, 1, p_actor)
  RETURNING * INTO v_run;

  INSERT INTO public.approval_run_steps
    (run_id, organization_id, position, name, approver_role, approver_user_id, allowed_actions, status,
     due_days, due_day_type, due_on)
  SELECT v_run.id, p_organization_id, row_number() OVER (ORDER BY s.position), s.name, s.approver_role,
         s.approver_user_id, s.allowed_actions, CASE WHEN row_number() OVER (ORDER BY s.position) = 1 THEN 'current' ELSE 'waiting' END,
         s.due_days, s.due_day_type,
         CASE WHEN row_number() OVER (ORDER BY s.position) = 1
              THEN public.fn_approval_due_on(p_organization_id, public.fn_org_today(p_organization_id), s.due_days, s.due_day_type) END
    FROM public.approval_steps s
   WHERE s.chain_id = v_chain
     AND (s.applies_above IS NULL OR p_amount > s.applies_above)
     AND (s.applies_up_to IS NULL OR p_amount <= s.applies_up_to);
  GET DIAGNOSTICS v_count = ROW_COUNT;

  INSERT INTO public.approval_decisions (organization_id, run_id, action, amount, actor)
  VALUES (p_organization_id, v_run.id, 'submitted', p_amount, p_actor);

  -- No step applies at this amount: approved as submitted.
  IF v_count = 0 THEN
    UPDATE public.approval_runs SET status = 'approved', current_position = NULL, finished_at = clock_timestamp()
     WHERE id = v_run.id RETURNING * INTO v_run;
    INSERT INTO public.approval_decisions (organization_id, run_id, action, amount, notes)
    VALUES (p_organization_id, v_run.id, 'auto_approved', p_amount, 'No approval step applies at this amount.');
    PERFORM public.fn_approval_finished(v_run.id);
  END IF;

  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_decide_approval(
  p_organization_id UUID, p_run_id UUID, p_action TEXT, p_amount NUMERIC, p_notes TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run    public.approval_runs;
  v_step   public.approval_run_steps;
  p        public.approval_processes;
  v_amount NUMERIC;
  v_max    NUMERIC;
  v_next   SMALLINT;
  v_sod    BOOLEAN;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  SELECT * INTO p FROM public.approval_processes WHERE key = v_run.process_key;

  IF p_action IS NULL OR p_action NOT IN ('approved', 'partial_approved', 'amount_adjusted', 'rejected',
       'revision_requested', 'clarification_requested', 'on_hold', 'hold_released') THEN
    RAISE EXCEPTION 'Unknown decision: %', COALESCE(p_action, 'none') USING ERRCODE = 'PT422';
  END IF;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;

  SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = p_run_id AND position = v_run.current_position;
  IF NOT public.fn_is_step_approver(p_organization_id, v_step.approver_role, v_step.approver_user_id, p_actor) THEN
    RAISE EXCEPTION 'You are not an approver for the current step' USING ERRCODE = 'PT403';
  END IF;
  v_sod := COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  IF v_sod AND p_actor = v_run.submitted_by THEN
    RAISE EXCEPTION 'You submitted this request, so someone else must decide it' USING ERRCODE = 'PT403';
  END IF;
  -- While a question to the submitter is open, the step cannot approve or ask again.
  IF v_run.awaiting_clarification
     AND p_action IN ('approved', 'partial_approved', 'amount_adjusted', 'clarification_requested') THEN
    RAISE EXCEPTION 'Waiting for the submitter to answer the question' USING ERRCODE = 'PT409';
  END IF;
  IF p_action IN ('approved', 'partial_approved', 'amount_adjusted')
     AND public.fn_approved_earlier_step(v_run, p_actor) THEN
    RAISE EXCEPTION 'You approved an earlier step of this request, so someone else must approve this one'
      USING ERRCODE = 'PT403';
  END IF;

  IF p_action IN ('partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold', 'hold_released')
     AND NOT (CASE p_action WHEN 'hold_released' THEN 'on_hold' ELSE p_action END) = ANY (v_step.allowed_actions) THEN
    RAISE EXCEPTION 'That action is not allowed at this step' USING ERRCODE = 'PT422';
  END IF;
  IF p_action = 'hold_released' AND v_run.status <> 'on_hold' THEN
    RAISE EXCEPTION 'The request is not on hold' USING ERRCODE = 'PT409';
  END IF;
  IF v_run.status = 'on_hold'
     AND p_action NOT IN ('hold_released', 'rejected', 'revision_requested', 'clarification_requested') THEN
    RAISE EXCEPTION 'Release the hold first' USING ERRCODE = 'PT409';
  END IF;
  IF p_action IN ('rejected', 'revision_requested', 'clarification_requested') AND btrim(COALESCE(p_notes, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason; it is sent to the submitter' USING ERRCODE = 'PT422';
  END IF;

  IF p_action IN ('partial_approved', 'amount_adjusted') THEN
    IF p_amount IS NULL OR p_amount <= 0 THEN
      RAISE EXCEPTION 'Enter an amount above zero' USING ERRCODE = 'PT422';
    END IF;
    IF p_action = 'partial_approved' AND p_amount >= v_run.current_amount THEN
      RAISE EXCEPTION 'A partial approval must be less than %', v_run.current_amount USING ERRCODE = 'PT422';
    END IF;
    v_max := public.fn_approval_max_amount(v_run);
    IF p_amount > v_max THEN
      RAISE EXCEPTION '%', CASE WHEN v_max < v_run.requested_amount
                                THEN format('An earlier step approved %s; a later step cannot raise it', v_max)
                                ELSE format('The amount cannot exceed the requested %s', v_max) END
        USING ERRCODE = 'PT422';
    END IF;
  ELSIF p_amount IS NOT NULL THEN
    RAISE EXCEPTION 'Only a partial or adjusted approval takes an amount' USING ERRCODE = 'PT422';
  END IF;

  IF p_action IN ('approved', 'partial_approved', 'amount_adjusted') THEN
    v_amount := COALESCE(p_amount, v_run.current_amount);
    UPDATE public.approval_run_steps
       SET status = 'approved', approved_amount = v_amount, decided_by = p_actor, decided_at = clock_timestamp()
     WHERE run_id = p_run_id AND position = v_run.current_position;
    SELECT min(position) INTO v_next FROM public.approval_run_steps
     WHERE run_id = p_run_id AND position > v_run.current_position;
    IF v_next IS NULL THEN
      UPDATE public.approval_runs
         SET status = 'approved', current_amount = v_amount, current_position = NULL,
             awaiting_clarification = FALSE, finished_at = clock_timestamp()
       WHERE id = p_run_id RETURNING * INTO v_run;
    ELSE
      UPDATE public.approval_run_steps
         SET status = 'current',
             due_on = public.fn_approval_due_on(p_organization_id, public.fn_org_today(p_organization_id), due_days, due_day_type)
       WHERE run_id = p_run_id AND position = v_next;
      UPDATE public.approval_runs
         SET current_amount = v_amount, current_position = v_next, awaiting_clarification = FALSE
       WHERE id = p_run_id RETURNING * INTO v_run;
    END IF;
  ELSIF p_action IN ('rejected', 'revision_requested') THEN
    UPDATE public.approval_runs
       SET status = p_action, current_position = NULL, awaiting_clarification = FALSE, finished_at = clock_timestamp()
     WHERE id = p_run_id RETURNING * INTO v_run;
  ELSIF p_action = 'clarification_requested' THEN
    UPDATE public.approval_runs SET awaiting_clarification = TRUE WHERE id = p_run_id RETURNING * INTO v_run;
  ELSE
    UPDATE public.approval_runs SET status = CASE p_action WHEN 'on_hold' THEN 'on_hold' ELSE 'pending' END
     WHERE id = p_run_id RETURNING * INTO v_run;
  END IF;

  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, amount, notes, actor)
  VALUES (p_organization_id, p_run_id, v_step.position, p_action, v_amount, NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor);

  IF v_run.finished_at IS NOT NULL THEN
    PERFORM public.fn_approval_finished(p_run_id);
  END IF;
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_approval_due_on(UUID, DATE, SMALLINT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_approval_due_on(UUID, DATE, SMALLINT, TEXT) TO service_role;

COMMIT;
