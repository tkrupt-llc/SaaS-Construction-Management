-- What an approver is deciding on, and the project's budget ledger. Both only read what
-- is already recorded.
BEGIN;

-- The subject of a request, for whoever may open that request (checked by the API).
-- Before and after amounts, and the schedule's tasks, only while the request is open:
-- later the budget and schedule have moved on. {} for processes without details yet.
CREATE OR REPLACE FUNCTION public.fn_approval_subject(p_organization_id UUID, p_run_id UUID)
RETURNS JSONB AS $$
DECLARE
  r      public.approval_runs;
  v_open BOOLEAN;
  v      JSONB := '{}';
  c      public.budget_changes;
  b      public.budgets;
BEGIN
  SELECT * INTO r FROM public.approval_runs WHERE id = p_run_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RETURN v;
  END IF;
  v_open := r.status IN ('pending', 'on_hold');
  SELECT jsonb_build_object('project_name', p.name) INTO v FROM public.projects p WHERE p.id = r.project_id;
  v := COALESCE(v, '{}');

  IF r.process_key = 'budget_change' THEN
    SELECT * INTO c FROM public.budget_changes WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND THEN
      RETURN v || jsonb_build_object('budget_change', jsonb_build_object(
        'reason', c.reason, 'source', c.source, 'funding', c.funding, 'amount', c.amount, 'schedule_days', c.schedule_days,
        'to', public.fn_budget_line_label(c.to_line_id)
              || CASE WHEN v_open THEN (SELECT jsonb_build_object('before', s.revised_amount, 'after', s.revised_amount + c.amount)
                                          FROM public.v_budget_line_status s WHERE s.budget_line_id = c.to_line_id)
                      ELSE '{}'::jsonb END,
        'from', CASE WHEN c.from_line_id IS NULL THEN NULL ELSE
                  public.fn_budget_line_label(c.from_line_id)
                  || CASE WHEN v_open THEN (SELECT jsonb_build_object('before', s.revised_amount, 'after', s.revised_amount - c.amount)
                                              FROM public.v_budget_line_status s WHERE s.budget_line_id = c.from_line_id)
                          ELSE '{}'::jsonb END END,
        'total', CASE WHEN v_open THEN
                   (SELECT jsonb_build_object('before', sum(s.revised_amount),
                             'after', sum(s.revised_amount) + CASE WHEN c.funding = 'additional' THEN c.amount ELSE 0 END)
                      FROM public.v_budget_line_status s WHERE s.budget_id = c.budget_id) END));
    END IF;

  ELSIF r.process_key = 'budget' THEN
    SELECT * INTO b FROM public.budgets WHERE id = r.subject_id AND organization_id = p_organization_id;
    IF FOUND AND (v_open OR (r.status = 'approved' AND b.status = 'approved')) THEN
      RETURN v || jsonb_build_object('budget', (
        SELECT jsonb_build_object(
                 'total', COALESCE(sum(l.original_amount), 0),
                 'lines', COALESCE(jsonb_agg(public.fn_budget_line_label(l.id)
                                             || jsonb_build_object('amount', l.original_amount, 'is_contingency', l.is_contingency)
                                             ORDER BY k.code, l.created_at, l.id), '[]'::jsonb))
          FROM public.budget_lines l JOIN public.cost_codes k ON k.id = l.cost_code_id
         WHERE l.budget_id = b.id AND (b.approved_at IS NULL OR l.created_at <= b.approved_at)));
    END IF;

  ELSIF r.process_key = 'schedule_baseline' AND v_open THEN
    RETURN v || jsonb_build_object('schedule', (
      SELECT jsonb_build_object(
               'start', min(t.start_date), 'end', max(t.end_date),
               'tasks', COALESCE(jsonb_agg(jsonb_build_object(
                          'id', t.id, 'name', t.name, 'phase_name', ph.name, 'start_date', t.start_date, 'end_date', t.end_date,
                          'baseline_end', t.baseline_end)
                          ORDER BY ph.position NULLS LAST, t.start_date, t.name), '[]'::jsonb))
        FROM public.tasks t LEFT JOIN public.project_phases ph ON ph.id = t.project_phase_id
       WHERE t.project_id = r.project_id AND t.organization_id = p_organization_id AND t.deleted_at IS NULL));
  END IF;
  RETURN v;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Every movement of an approved budget, oldest first, with the project total after it.
-- The two sides of a transfer share one total. [] until the budget is approved.
CREATE OR REPLACE FUNCTION public.fn_budget_ledger(p_organization_id UUID, p_project_id UUID)
RETURNS JSONB AS $$
  WITH b AS (
    SELECT * FROM public.budgets
     WHERE project_id = p_project_id AND organization_id = p_organization_id AND status = 'approved'
  ), entries AS (
    SELECT l.id, l.id AS line_id, l.original_amount AS amount,
           CASE WHEN l.created_at > b.approved_at THEN l.created_at ELSE b.approved_at END AS at,
           CASE WHEN l.created_at > b.approved_at THEN 'added' ELSE 'original' END AS kind,
           CASE WHEN l.created_at > b.approved_at THEN l.id ELSE b.id END AS grp,
           CASE WHEN l.created_at > b.approved_at THEN 'Line added' ELSE 'Budget approved' END AS note,
           NULL::uuid AS by_id,
           CASE WHEN l.created_at > b.approved_at THEN NULL ELSE b.approved_by END AS approved_by
      FROM b JOIN public.budget_lines l ON l.budget_id = b.id
    UNION ALL
    SELECT a.id, a.budget_line_id, a.amount, min(a.created_at) OVER (PARTITION BY COALESCE(a.transfer_id, a.id)),
           a.kind, COALESCE(a.transfer_id, a.id), a.reason, a.created_by,
           (SELECT s.decided_by FROM public.budget_changes c
              JOIN public.approval_run_steps s ON s.run_id = c.run_id AND s.decided_by IS NOT NULL
             WHERE c.budget_id = b.id AND c.status = 'approved'
               AND a.reason = 'Budget change ' || c.change_number || ': ' || c.title
             ORDER BY s.position DESC LIMIT 1)
      FROM b JOIN public.budget_lines l ON l.budget_id = b.id
      JOIN public.budget_adjustments a ON a.budget_line_id = l.id
  ), numbered AS (
    SELECT e.*, sum(e.amount) OVER (ORDER BY e.at, e.grp) AS total,
           row_number() OVER (ORDER BY e.at, e.grp, e.amount, e.id) AS n
      FROM entries e
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', e.id, 'n', e.n, 'at', e.at, 'kind', e.kind, 'note', e.note, 'amount', e.amount, 'total', e.total,
           'line_id', e.line_id, 'line', public.fn_budget_line_label(e.line_id) ->> 'label',
           'by', COALESCE(NULLIF(u.full_name, ''), u.email),
           'approved_by', COALESCE(NULLIF(au.full_name, ''), au.email)) ORDER BY e.n), '[]'::jsonb)
    FROM numbered e
    LEFT JOIN public.users u ON u.id = e.by_id
    LEFT JOIN public.users au ON au.id = e.approved_by;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_approval_subject(UUID, UUID), public.fn_budget_ledger(UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_approval_subject(UUID, UUID), public.fn_budget_ledger(UUID, UUID) TO service_role;

COMMIT;
