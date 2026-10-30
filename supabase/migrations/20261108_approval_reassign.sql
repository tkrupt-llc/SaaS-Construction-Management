BEGIN;

-- Reassignment (Phase 4): someone who manages approvals moves a request's
-- current step to another member, with a reason. Only this request changes;
-- the chain rules stay as they are. The new approver gets the step's full time
-- limit from today.

ALTER TABLE public.approval_decisions ADD COLUMN assigned_to UUID REFERENCES public.users(id) ON DELETE RESTRICT;
COMMENT ON COLUMN public.approval_decisions.assigned_to IS 'For a reassigned action: the member the current step was moved to.';

DO $$
DECLARE
  v_name TEXT;
BEGIN
  SELECT conname INTO v_name FROM pg_constraint
   WHERE conrelid = 'public.approval_decisions'::regclass AND contype = 'c'
     AND pg_get_constraintdef(oid) LIKE '%clarification_answered%' AND pg_get_constraintdef(oid) LIKE '%auto_approved%';
  EXECUTE format('ALTER TABLE public.approval_decisions DROP CONSTRAINT %I', v_name);
END $$;
ALTER TABLE public.approval_decisions
  ADD CONSTRAINT chk_approval_decisions_action
    CHECK (action IN ('submitted', 'auto_approved', 'approved', 'partial_approved', 'amount_adjusted', 'rejected',
                      'revision_requested', 'clarification_requested', 'clarification_answered',
                      'on_hold', 'hold_released', 'cancelled', 'reassigned')),
  DROP CONSTRAINT chk_approval_decisions_reason,
  ADD CONSTRAINT chk_approval_decisions_reason
    CHECK (action NOT IN ('rejected', 'revision_requested', 'clarification_requested', 'clarification_answered',
                          'reassigned')
           OR btrim(COALESCE(notes, '')) <> ''),
  ADD CONSTRAINT chk_approval_decisions_assigned CHECK ((action = 'reassigned') = (assigned_to IS NOT NULL));

CREATE OR REPLACE FUNCTION public.fn_reassign_approval(
  p_organization_id UUID, p_run_id UUID, p_to_user UUID, p_reason TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run   public.approval_runs;
  v_sod   BOOLEAN;
  v_today DATE;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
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
     SET approver_role = NULL, approver_user_id = p_to_user,
         due_on = public.fn_approval_due_on(p_organization_id, v_today, due_days, due_day_type),
         paused_on = CASE WHEN v_run.status = 'on_hold' OR v_run.awaiting_clarification THEN v_today END
   WHERE run_id = p_run_id AND position = v_run.current_position;
  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, notes, actor, assigned_to)
  VALUES (p_organization_id, p_run_id, v_run.current_position, 'reassigned', btrim(p_reason), p_actor, p_to_user);
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_reassign_approval(UUID, UUID, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_reassign_approval(UUID, UUID, UUID, TEXT, UUID) TO service_role;

COMMIT;
