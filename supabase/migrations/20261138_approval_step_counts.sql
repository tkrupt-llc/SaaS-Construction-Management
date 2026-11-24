-- Task 7.11, option A (agreed 2026-11-23): an approval step can need more than one
-- approval. It keeps one approver (a company role, a project role or a person) and
-- adds approvals_needed: 1 (as before), a number up to 10, or 0 for everyone who holds
-- the role. The number is capped at the people able to approve at that moment (not
-- the submitter under separation of duties, not those who approved an earlier step
-- when one step per person applies), so a step can always finish. One rejection ends
-- the request, as before. Functions below are rebuilt from their latest versions.
BEGIN;

ALTER TABLE public.approval_steps
  ADD COLUMN approvals_needed SMALLINT NOT NULL DEFAULT 1 CHECK (approvals_needed BETWEEN 0 AND 10),
  ADD CONSTRAINT chk_approval_steps_one_person CHECK (approver_user_id IS NULL OR approvals_needed = 1);
COMMENT ON COLUMN public.approval_steps.approvals_needed IS 'Approvals the step needs: 1 to 10, or 0 for everyone who holds the role.';

ALTER TABLE public.approval_run_steps
  ADD COLUMN approvals_wanted SMALLINT NOT NULL DEFAULT 1 CHECK (approvals_wanted BETWEEN 0 AND 10),
  ADD COLUMN approvals_given  SMALLINT NOT NULL DEFAULT 0 CHECK (approvals_given >= 0);
COMMENT ON COLUMN public.approval_run_steps.approvals_wanted IS 'The step''s approvals_needed when the request started (0 = everyone).';
COMMENT ON COLUMN public.approval_run_steps.approvals_given IS 'Approvals given so far at this step.';

-- The people able to approve a step now, and so how many approvals it needs.
CREATE OR REPLACE FUNCTION public.fn_step_approvals_needed(p_run_id UUID, p_position SMALLINT)
RETURNS INTEGER AS $$
DECLARE
  v_run    public.approval_runs;
  v_step   public.approval_run_steps;
  v_sod    BOOLEAN;
  v_once   BOOLEAN;
  v_people INTEGER;
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id;
  SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = p_run_id AND position = p_position;
  IF v_step.approvals_wanted = 1 THEN
    RETURN 1;
  END IF;
  v_sod := COALESCE((public.fn_setting(v_run.organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  v_once := COALESCE((public.fn_setting(v_run.organization_id, 'approvals.one_step_per_person', v_run.project_id) #>> '{}')::boolean, FALSE);
  SELECT count(*) INTO v_people
    FROM public.memberships m
   WHERE m.organization_id = v_run.organization_id AND m.is_active
     AND public.fn_step_holder(v_run.organization_id, v_step.approver_role, v_step.approver_user_id,
                               v_step.approver_project_role_id, v_run.project_id, m.user_id)
     AND NOT (v_sod AND m.user_id = v_run.submitted_by)
     AND NOT (v_once AND EXISTS (SELECT 1 FROM public.approval_decisions d
                                  WHERE d.run_id = p_run_id AND d.position < p_position AND d.actor = m.user_id
                                    AND d.action IN ('approved', 'partial_approved', 'amount_adjusted')));
  RETURN GREATEST(1, CASE WHEN v_step.approvals_wanted = 0 THEN v_people ELSE LEAST(v_step.approvals_wanted, v_people) END);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- With one step per person, someone who approved an earlier step (as one of several
-- approvers or alone) may not approve a later one.
CREATE OR REPLACE FUNCTION public.fn_approved_earlier_step(p_run public.approval_runs, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT COALESCE((public.fn_setting(p_run.organization_id, 'approvals.one_step_per_person', p_run.project_id) #>> '{}')::boolean, FALSE)
     AND EXISTS (SELECT 1 FROM public.approval_decisions d
                  WHERE d.run_id = p_run.id AND d.actor = p_user AND d.position < p_run.current_position
                    AND d.action IN ('approved', 'partial_approved', 'amount_adjusted'));
$$ LANGUAGE sql STABLE SET search_path = public, pg_temp;

-- The user already approved the request's current step.
CREATE OR REPLACE FUNCTION public.fn_approved_this_step(p_run public.approval_runs, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.approval_decisions d
                  WHERE d.run_id = p_run.id AND d.position = p_run.current_position AND d.actor = p_user
                    AND d.action IN ('approved', 'partial_approved', 'amount_adjusted')
                    AND d.created_at > COALESCE((SELECT max(x.created_at) FROM public.approval_decisions x
                                                  WHERE x.run_id = p_run.id AND x.position = p_run.current_position
                                                    AND x.action = 'reassigned'), '-infinity'));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_save_approval_chain(p_organization_id uuid, p_process_key text, p_project_id uuid, p_steps jsonb, p_actor uuid)
 RETURNS SETOF approval_chains
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  p        public.approval_processes;
  v_chain  public.approval_chains;
  v_step   JSONB;
  v_pos    INTEGER := 0;
  v_role   TEXT;
  v_user   UUID;
  v_prole  UUID;
  v_above  NUMERIC;
  v_up_to  NUMERIC;
  v_acts   TEXT[];
  v_due    SMALLINT;
  v_unit   TEXT;
  v_needed SMALLINT;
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
    v_prole := NULLIF(v_step ->> 'approver_project_role_id', '')::uuid;
    IF num_nonnulls(v_role, v_user, v_prole) <> 1 THEN
      RAISE EXCEPTION 'Step %: choose one role, project role or person to approve', v_pos USING ERRCODE = 'PT422';
    END IF;
    IF v_prole IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.project_roles WHERE organization_id = p_organization_id AND id = v_prole AND is_active) THEN
      RAISE EXCEPTION 'Step %: choose an active project role', v_pos USING ERRCODE = 'PT422';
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

    v_needed := COALESCE(NULLIF(v_step ->> 'approvals_needed', '')::smallint, 1);
    IF v_needed NOT BETWEEN 0 AND 10 THEN
      RAISE EXCEPTION 'Step %: approvals needed must be 1 to 10, or 0 for everyone', v_pos USING ERRCODE = 'PT422';
    END IF;
    IF v_user IS NOT NULL AND v_needed <> 1 THEN
      RAISE EXCEPTION 'Step %: a step for one person needs one approval', v_pos USING ERRCODE = 'PT422';
    END IF;

    INSERT INTO public.approval_steps
      (chain_id, organization_id, position, name, approver_role, approver_user_id, approver_project_role_id,
       applies_above, applies_up_to,
       allowed_actions, due_days, due_day_type, approvals_needed)
    VALUES (v_chain.id, p_organization_id, v_pos, btrim(v_step ->> 'name'), v_role, v_user, v_prole, v_above, v_up_to, v_acts,
            v_due, v_unit, v_needed);
  END LOOP;

  RETURN NEXT v_chain;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_start_approval(p_organization_id uuid, p_process_key text, p_subject_id uuid, p_project_id uuid, p_title text, p_amount numeric, p_actor uuid)
 RETURNS SETOF approval_runs
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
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

  -- A step for a project role ("this project's PM") needs the project to find its approvers.
  IF p_project_id IS NULL AND EXISTS (
       SELECT 1 FROM public.approval_steps s
        WHERE s.chain_id = v_chain AND s.approver_project_role_id IS NOT NULL
          AND (s.applies_above IS NULL OR p_amount > s.applies_above)
          AND (s.applies_up_to IS NULL OR p_amount <= s.applies_up_to)) THEN
    RAISE EXCEPTION 'This approval needs a project' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.approval_runs
    (organization_id, process_key, subject_id, project_id, title, requested_amount, current_amount,
     current_position, submitted_by)
  VALUES (p_organization_id, p_process_key, p_subject_id, p_project_id, btrim(p_title), p_amount, p_amount, 1, p_actor)
  RETURNING * INTO v_run;

  INSERT INTO public.approval_run_steps
    (run_id, organization_id, position, name, approver_role, approver_user_id, approver_project_role_id,
     allowed_actions, status,
     due_days, due_day_type, due_on, approvals_wanted)
  SELECT v_run.id, p_organization_id, row_number() OVER (ORDER BY s.position), s.name, s.approver_role,
         s.approver_user_id, s.approver_project_role_id, s.allowed_actions, CASE WHEN row_number() OVER (ORDER BY s.position) = 1 THEN 'current' ELSE 'waiting' END,
         s.due_days, s.due_day_type,
         CASE WHEN row_number() OVER (ORDER BY s.position) = 1
              THEN public.fn_approval_due_on(p_organization_id, public.fn_org_today(p_organization_id), s.due_days, s.due_day_type) END,
         s.approvals_needed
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
$function$;

CREATE OR REPLACE FUNCTION public.fn_decide_approval(p_organization_id uuid, p_run_id uuid, p_action text, p_amount numeric, p_notes text, p_actor uuid)
 RETURNS SETOF approval_runs
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_run    public.approval_runs;
  v_step   public.approval_run_steps;
  p        public.approval_processes;
  v_amount NUMERIC;
  v_max    NUMERIC;
  v_next   SMALLINT;
  v_sod    BOOLEAN;
  v_for    UUID;
  v_needed INTEGER;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  SELECT * INTO p FROM public.approval_processes WHERE key = v_run.process_key;

  IF p_action IS NULL OR p_action NOT IN ('approved', 'partial_approved', 'amount_adjusted', 'rejected',
       'clarification_requested', 'on_hold', 'hold_released') THEN
    RAISE EXCEPTION 'Unknown decision: %', COALESCE(p_action, 'none') USING ERRCODE = 'PT422';
  END IF;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;

  SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = p_run_id AND position = v_run.current_position;
  IF NOT public.fn_is_step_approver(p_organization_id, v_step.approver_role, v_step.approver_user_id,
                                    v_step.approver_project_role_id, v_run.project_id, p_actor) THEN
    RAISE EXCEPTION 'You are not an approver for the current step' USING ERRCODE = 'PT403';
  END IF;
  v_for := public.fn_step_acting_for(p_organization_id, v_step.approver_role, v_step.approver_user_id,
                                     v_step.approver_project_role_id, v_run.project_id, p_actor);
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
  -- Each person counts once at a step, whether they act themselves or stand in for someone.
  IF p_action IN ('approved', 'partial_approved', 'amount_adjusted') AND EXISTS (
       SELECT 1 FROM public.approval_decisions d
        WHERE d.run_id = p_run_id AND d.position = v_step.position AND d.action IN ('approved', 'partial_approved', 'amount_adjusted')
          AND d.created_at > COALESCE((SELECT max(x.created_at) FROM public.approval_decisions x
                                        WHERE x.run_id = p_run_id AND x.position = v_step.position
                                          AND x.action = 'reassigned'), '-infinity')
          AND (d.actor = p_actor OR COALESCE(d.on_behalf_of, d.actor) = COALESCE(v_for, p_actor))) THEN
    RAISE EXCEPTION 'You have already approved this step' USING ERRCODE = 'PT409';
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
    v_needed := public.fn_step_approvals_needed(p_run_id, v_step.position);
    IF v_step.approvals_given + 1 < v_needed THEN
      -- More approvals are needed at this step; an adjusted amount applies from now on.
      UPDATE public.approval_run_steps
         SET approvals_given = approvals_given + 1, decided_by = p_actor, decided_at = clock_timestamp()
       WHERE run_id = p_run_id AND position = v_run.current_position;
      UPDATE public.approval_runs SET current_amount = v_amount, awaiting_clarification = FALSE
       WHERE id = p_run_id RETURNING * INTO v_run;
    ELSE
    UPDATE public.approval_run_steps
       SET status = 'approved', approvals_given = approvals_given + 1, approved_amount = v_amount,
           decided_by = p_actor, decided_at = clock_timestamp()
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

  -- The step's clock stops on hold or while a clarification is awaited, and
  -- runs again once neither applies.
  IF p_action IN ('on_hold', 'clarification_requested') THEN
    UPDATE public.approval_run_steps SET paused_on = COALESCE(paused_on, public.fn_org_today(p_organization_id))
     WHERE run_id = p_run_id AND position = v_step.position;
  ELSIF p_action = 'hold_released' THEN
    PERFORM public.fn_approval_resume_clock(p_run_id);
  END IF;

  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, amount, notes, actor, on_behalf_of)
  VALUES (p_organization_id, p_run_id, v_step.position, p_action, v_amount, NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor,
          v_for);

  IF v_run.finished_at IS NOT NULL THEN
    PERFORM public.fn_approval_finished(p_run_id);
  END IF;
  RETURN NEXT v_run;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_reassign_approval(p_organization_id uuid, p_run_id uuid, p_to_user uuid, p_reason text, p_actor uuid)
 RETURNS SETOF approval_runs
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_run   public.approval_runs;
  v_sod   BOOLEAN;
  v_today DATE;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;
  IF p_to_user IS NULL OR NOT EXISTS (SELECT 1 FROM public.memberships
                                       WHERE organization_id = p_organization_id AND user_id = p_to_user AND is_active) THEN
    RAISE EXCEPTION 'Choose an active member to approve this step' USING ERRCODE = 'PT422';
  END IF;
  IF btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason for moving the request' USING ERRCODE = 'PT422';
  END IF;
  v_sod := COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  IF v_sod AND p_to_user = v_run.submitted_by THEN
    RAISE EXCEPTION 'The submitter cannot approve their own request' USING ERRCODE = 'PT403';
  END IF;

  -- A fresh clock for the new approver; it stays stopped while the request is
  -- on hold or waiting for a clarification answer.
  v_today := public.fn_org_today(p_organization_id);
  UPDATE public.approval_run_steps
     SET approver_role = NULL, approver_user_id = p_to_user, approver_project_role_id = NULL,
         approvals_wanted = 1, approvals_given = 0,
         due_on = public.fn_approval_due_on(p_organization_id, v_today, due_days, due_day_type),
         paused_on = CASE WHEN v_run.status = 'on_hold' OR v_run.awaiting_clarification THEN v_today END
   WHERE run_id = p_run_id AND position = v_run.current_position;
  PERFORM public.fn_cancel_approval_reminders(p_run_id);
  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, notes, actor, assigned_to)
  VALUES (p_organization_id, p_run_id, v_run.current_position, 'reassigned', btrim(p_reason), p_actor, p_to_user);
  RETURN NEXT v_run;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_approval_inbox(p_organization_id uuid, p_user uuid)
 RETURNS SETOF approval_runs
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT r.*
    FROM public.approval_runs r
    JOIN public.approval_run_steps s ON s.run_id = r.id AND s.position = r.current_position
   WHERE r.organization_id = p_organization_id
     AND r.status IN ('pending', 'on_hold')
     AND public.fn_is_step_approver(p_organization_id, s.approver_role, s.approver_user_id, s.approver_project_role_id,
                                    r.project_id, p_user)
     AND (r.submitted_by <> p_user
          OR NOT COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', r.project_id) #>> '{}')::boolean, TRUE))
     AND NOT public.fn_approved_earlier_step(r, p_user)
     AND NOT public.fn_approved_this_step(r, p_user)
   ORDER BY r.submitted_at;
$function$;

CREATE OR REPLACE FUNCTION public.fn_approval_decision_emails()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_run     public.approval_runs;
  v_step    public.approval_run_steps;
  v_payload JSONB;
  v_to      TEXT;
BEGIN
  SELECT * INTO v_run FROM public.approval_runs WHERE id = NEW.run_id;
  SELECT jsonb_build_object(
           'organization_name', o.name,
           'currency', (SELECT s.currency FROM public.organization_settings s WHERE s.organization_id = o.id), 'title', v_run.title, 'process_label', p.label,
           'amount', v_run.current_amount, 'run_id', v_run.id,
           'submitter_name', (SELECT COALESCE(NULLIF(u.full_name, ''), u.email) FROM public.users u WHERE u.id = v_run.submitted_by))
    INTO v_payload
    FROM public.organizations o, public.approval_processes p
   WHERE o.id = NEW.organization_id AND p.key = v_run.process_key;

  IF NEW.action IN ('submitted', 'approved', 'partial_approved', 'amount_adjusted', 'reassigned')
     AND v_run.status = 'pending' AND v_run.current_position IS NOT NULL
     AND (NEW.action IN ('submitted', 'reassigned') OR NEW.position IS DISTINCT FROM v_run.current_position) THEN
    SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = v_run.id AND position = v_run.current_position;
    IF FOUND THEN
      PERFORM public.fn_queue_email(NEW.organization_id, u.email, 'user', 'approval_waiting', 'approval_waiting',
                                    v_payload || jsonb_build_object('step_name', v_step.name), 'approval_runs', v_run.id)
         FROM public.memberships m JOIN public.users u ON u.id = m.user_id
        WHERE m.organization_id = NEW.organization_id AND m.is_active AND m.user_id <> v_run.submitted_by
          AND public.fn_is_step_approver(NEW.organization_id, v_step.approver_role, v_step.approver_user_id,
                                                    v_step.approver_project_role_id, v_run.project_id, m.user_id);
    END IF;
  ELSIF NEW.action IN ('approved', 'partial_approved', 'amount_adjusted', 'auto_approved', 'rejected')
        AND v_run.status IN ('approved', 'rejected') THEN
    SELECT email INTO v_to FROM public.users WHERE id = v_run.submitted_by;
    PERFORM public.fn_queue_email(NEW.organization_id, v_to, 'user', 'approval_finished', 'approval_finished',
                                  v_payload || jsonb_build_object('outcome', v_run.status, 'notes', NEW.notes),
                                  'approval_runs', v_run.id);
  ELSIF NEW.action = 'clarification_requested' THEN
    SELECT email INTO v_to FROM public.users WHERE id = v_run.submitted_by;
    PERFORM public.fn_queue_email(NEW.organization_id, v_to, 'user', 'approval_clarification', 'approval_clarification',
                                  v_payload || jsonb_build_object('notes', NEW.notes), 'approval_runs', v_run.id);
  END IF;
  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION public.fn_enqueue_approval_reminders()
RETURNS INTEGER AS $$
  WITH due AS (
    SELECT r.id AS run_id, r.organization_id, r.title, r.submitted_by, s.position, s.approver_role,
           s.approver_user_id, s.approver_project_role_id, r.project_id, s.due_on, s.due_day_type,
           public.fn_org_today(r.organization_id) AS today
      FROM public.approval_runs r
      JOIN public.approval_run_steps s ON s.run_id = r.id AND s.position = r.current_position
     WHERE r.status = 'pending' AND NOT r.awaiting_clarification
       AND s.due_on IS NOT NULL AND s.paused_on IS NULL
  ), kinds AS (
    SELECT d.*,
           CASE WHEN d.today > d.due_on THEN 'approval_overdue'
                WHEN d.due_day_type = 'calendar' AND d.today = d.due_on - 1 THEN 'approval_due'
                WHEN d.due_day_type = 'business' AND d.today < d.due_on
                     AND public.fn_add_business_days(d.organization_id, d.today, 1) = d.due_on THEN 'approval_due'
           END AS kind
      FROM due d
  ), recipients AS (
    SELECT k.*, m.user_id, public.fn_notification_channel(k.organization_id, m.user_id, 'approval_reminder') AS channel
      FROM kinds k
      JOIN public.memberships m ON m.organization_id = k.organization_id AND m.is_active
     WHERE k.kind IS NOT NULL AND m.user_id <> k.submitted_by
       AND public.fn_is_step_approver(k.organization_id, k.approver_role, k.approver_user_id, k.approver_project_role_id,
                                      k.project_id, m.user_id)
       AND NOT EXISTS (SELECT 1 FROM public.approval_decisions d
                        WHERE d.run_id = k.run_id AND d.position = k.position AND d.actor = m.user_id
                          AND d.action IN ('approved', 'partial_approved', 'amount_adjusted'))
  ), queued AS (
    INSERT INTO public.reminders (organization_id, kind, recipient_type, recipient_user_id, entity_type, entity_id,
                                  due_at, channel, dedupe_key, payload)
    SELECT organization_id, kind, 'user', user_id, 'approval_run', run_id, NOW(), channel,
           CASE kind WHEN 'approval_due' THEN 'approval_due:' || run_id || ':' || position || ':' || due_on || ':' || user_id
                     ELSE 'approval_overdue:' || run_id || ':' || position || ':' || today || ':' || user_id END,
           jsonb_build_object('position', position, 'title', title, 'due_on', due_on,
                              'overdue_days', GREATEST(today - due_on, 0))
      FROM recipients
    ON CONFLICT (organization_id, dedupe_key) DO NOTHING
    RETURNING organization_id, kind, recipient_user_id, entity_id, payload, channel
  ), shown AS (
    INSERT INTO public.notifications (organization_id, user_id, title, notification_type, reference_type, reference_id)
    SELECT organization_id, recipient_user_id,
           left(CASE kind WHEN 'approval_due' THEN 'Approval due tomorrow: '
                          ELSE 'Approval overdue ' || (payload ->> 'overdue_days')
                               || CASE WHEN payload ->> 'overdue_days' = '1' THEN ' day: ' ELSE ' days: ' END END
                || (payload ->> 'title'), 255),
           'approval_reminder', 'approval_run', entity_id
      FROM queued
     WHERE channel IN ('in_app', 'both')
    RETURNING 1
  )
  SELECT count(*)::integer FROM queued;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_step_approvals_needed(UUID, SMALLINT), public.fn_approved_this_step(public.approval_runs, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_step_approvals_needed(UUID, SMALLINT), public.fn_approved_this_step(public.approval_runs, UUID)
  TO service_role;

COMMIT;
