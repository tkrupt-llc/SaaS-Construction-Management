BEGIN;

-- Approval engine options (Phase 3), chosen by each company:
--   * A step can have an upper amount as well as a lower one, so a chain can be
--     bands ("PM up to 10,000; admin above 10,000") or cumulative ("PM always;
--     admin above 10,000"). above is exclusive, up_to inclusive, so
--     "up to X" and "above X" meet without a gap or an overlap.
--   * approvals.later_steps_can_increase: whether a later step may raise an
--     amount an earlier step cut (never above the requested amount). Off by
--     default: a later step can only keep or lower it.

ALTER TABLE public.approval_steps
  ADD COLUMN applies_up_to DECIMAL(15,2) CHECK (applies_up_to >= 0),
  ADD CONSTRAINT chk_approval_steps_band
    CHECK (applies_above IS NULL OR applies_up_to IS NULL OR applies_up_to > applies_above);
COMMENT ON TABLE public.approval_steps IS 'A chain''s steps in order. The approver is a role (any active member holding it) or one named member. The step is needed only when the amount is above applies_above and at most applies_up_to (NULL = no limit on that side). allowed_actions: the optional actions this step offers.';
COMMENT ON TABLE public.approval_run_steps IS 'The steps of one request, copied from its chain when it started; steps whose amount range does not include the amount are left out. Positions are renumbered from 1.';

INSERT INTO public.setting_definitions
  (key, module, label, description, value_type, default_value, allowed_levels, edit_permission, sort_order)
VALUES
  ('approvals.later_steps_can_increase', 'Approvals', 'Later steps can raise the amount',
   'When an approver lowers an amount, whether a later approver may raise it again, up to the amount requested. Off: later steps can only keep or lower it.',
   'boolean', 'false', ARRAY['organization'], 'approvals.manage', 20);

-- One step's amount limit from the saved JSON: NULL when absent or null.
CREATE OR REPLACE FUNCTION public.fn_approval_step_amount(
  p_step JSONB, p_key TEXT, p_position INTEGER, p_process public.approval_processes
)
RETURNS NUMERIC AS $$
DECLARE
  v_amount NUMERIC;
BEGIN
  IF COALESCE(jsonb_typeof(p_step -> p_key), 'null') = 'null' THEN
    RETURN NULL;
  END IF;
  IF jsonb_typeof(p_step -> p_key) <> 'number' THEN
    RAISE EXCEPTION 'Step %: the amount must be a number', p_position USING ERRCODE = 'PT422';
  END IF;
  IF NOT p_process.has_amount THEN
    RAISE EXCEPTION 'Step %: % requests have no amount, so a step cannot depend on one', p_position, p_process.label
      USING ERRCODE = 'PT422';
  END IF;
  v_amount := (p_step ->> p_key)::numeric;
  IF v_amount < 0 THEN
    RAISE EXCEPTION 'Step %: the amount cannot be negative', p_position USING ERRCODE = 'PT422';
  END IF;
  RETURN v_amount;
END;
$$ LANGUAGE plpgsql IMMUTABLE SET search_path = public, pg_temp;

-- Replaces a chain's steps. p_steps: [{name, approver_role | approver_user_id,
-- applies_above, applies_up_to, allowed_actions}], in order. A project_id saves
-- that project's override.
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

    INSERT INTO public.approval_steps
      (chain_id, organization_id, position, name, approver_role, approver_user_id, applies_above, applies_up_to,
       allowed_actions)
    VALUES (v_chain.id, p_organization_id, v_pos, btrim(v_step ->> 'name'), v_role, v_user, v_above, v_up_to, v_acts);
  END LOOP;

  RETURN NEXT v_chain;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- The plug-in point: a module calls this when one of its records needs approval.
-- The chain is the project's override if there is one, else the organization's.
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
    (run_id, organization_id, position, name, approver_role, approver_user_id, allowed_actions, status)
  SELECT v_run.id, p_organization_id, row_number() OVER (ORDER BY s.position), s.name, s.approver_role,
         s.approver_user_id, s.allowed_actions, CASE WHEN row_number() OVER (ORDER BY s.position) = 1 THEN 'current' ELSE 'waiting' END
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

-- The most a step may approve on a request: the requested amount when later
-- steps may raise it, else the amount the previous step left.
CREATE OR REPLACE FUNCTION public.fn_approval_max_amount(p_run public.approval_runs)
RETURNS NUMERIC AS $$
  SELECT CASE WHEN COALESCE((public.fn_setting(p_run.organization_id, 'approvals.later_steps_can_increase',
                                                p_run.project_id) #>> '{}')::boolean, FALSE)
              THEN p_run.requested_amount ELSE p_run.current_amount END;
$$ LANGUAGE sql STABLE SET search_path = public, pg_temp;

-- A decision at the request's current step.
--   approved            the step approves the amount in front of it
--   partial_approved    approves less than that amount; the rest of the chain sees the new amount
--   amount_adjusted     sets the recommended amount and approves: up to the amount in front of
--                       it, or up to the requested amount when later steps may raise it
--   rejected            ends the request (reason required)
--   revision_requested  returns it to the submitter to change and submit again (reason required)
--   clarification_requested  asks the submitter a question; the request stays at this step
--   on_hold / hold_released  pauses and resumes the request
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
      UPDATE public.approval_run_steps SET status = 'current' WHERE run_id = p_run_id AND position = v_next;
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

REVOKE ALL ON FUNCTION public.fn_approval_step_amount(JSONB, TEXT, INTEGER, public.approval_processes)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_approval_max_amount(public.approval_runs) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_approval_step_amount(JSONB, TEXT, INTEGER, public.approval_processes),
                          public.fn_approval_max_amount(public.approval_runs) TO service_role;

COMMIT;
