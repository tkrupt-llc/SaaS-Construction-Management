-- Task 7.8, snapshots (added at the user's request on 2026-11-23): a named, read-only
-- copy of an approved budget's lines and totals, to compare with the budget later,
-- for example what was sent to a lender. Snapshots are never changed.
BEGIN;

CREATE TABLE public.budget_snapshots (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id      UUID         NOT NULL REFERENCES public.projects(id)      ON DELETE RESTRICT,
  budget_id       UUID         NOT NULL REFERENCES public.budgets(id)       ON DELETE RESTRICT,
  name            VARCHAR(120) NOT NULL CHECK (btrim(name) <> ''),
  lines           JSONB        NOT NULL CHECK (jsonb_typeof(lines) = 'array'),
  totals          JSONB        NOT NULL CHECK (jsonb_typeof(totals) = 'object'),
  created_by      UUID         NOT NULL REFERENCES public.users(id)         ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
COMMENT ON TABLE public.budget_snapshots IS 'A named copy of an approved budget''s lines and totals at one moment, as fn_budget_detail returned them. Append-only.';
CREATE INDEX idx_budget_snapshots_project ON public.budget_snapshots (project_id, created_at DESC);

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.budget_snapshots
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_budget_snapshots_append_only BEFORE UPDATE OR DELETE ON public.budget_snapshots
  FOR EACH ROW EXECUTE FUNCTION public.fn_append_only();

ALTER TABLE public.budget_snapshots ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_read ON public.budget_snapshots FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
REVOKE ALL ON public.budget_snapshots FROM anon, authenticated;
GRANT SELECT ON public.budget_snapshots TO authenticated;
GRANT SELECT, INSERT ON public.budget_snapshots TO service_role;

CREATE OR REPLACE FUNCTION public.fn_take_budget_snapshot(
  p_organization_id UUID, p_project_id UUID, p_name TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_budget public.budgets;
  v_detail JSONB;
  v_id     UUID;
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  SELECT * INTO v_budget FROM public.budgets WHERE project_id = p_project_id AND organization_id = p_organization_id;
  IF NOT FOUND OR v_budget.status <> 'approved' THEN
    RAISE EXCEPTION 'Snapshots are of an approved budget' USING ERRCODE = 'PT409';
  END IF;
  IF btrim(COALESCE(p_name, '')) = '' THEN
    RAISE EXCEPTION 'Give the snapshot a name' USING ERRCODE = 'PT422';
  END IF;
  v_detail := public.fn_budget_detail(p_organization_id, p_project_id, p_actor);
  INSERT INTO public.budget_snapshots (organization_id, project_id, budget_id, name, lines, totals, created_by)
  VALUES (p_organization_id, p_project_id, v_budget.id, left(btrim(p_name), 120), v_detail -> 'lines',
          v_detail -> 'totals', p_actor)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_snapshot_id NULL lists them all (without lines); otherwise one snapshot in full.
CREATE OR REPLACE FUNCTION public.fn_budget_snapshots(p_organization_id UUID, p_project_id UUID, p_snapshot_id UUID)
RETURNS JSONB AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id', s.id, 'name', s.name, 'created_at', s.created_at, 'totals', s.totals,
           'created_by_name', COALESCE(NULLIF(u.full_name, ''), u.email))
           || CASE WHEN p_snapshot_id IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('lines', s.lines) END
           ORDER BY s.created_at DESC), '[]'::jsonb)
    FROM public.budget_snapshots s
    JOIN public.users u ON u.id = s.created_by
   WHERE s.organization_id = p_organization_id AND s.project_id = p_project_id
     AND (p_snapshot_id IS NULL OR s.id = p_snapshot_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_take_budget_snapshot(UUID, UUID, TEXT, UUID),
                       public.fn_budget_snapshots(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_take_budget_snapshot(UUID, UUID, TEXT, UUID),
                          public.fn_budget_snapshots(UUID, UUID, UUID) TO service_role;

COMMIT;
