BEGIN;

-- Projects, Task 7.1 (4/6 migrations): the team (who is on a project, with
-- which project roles) and the project's own work phases. Both need edit
-- rights on the project. A project always keeps someone who manages it,
-- unless the change is made with Manage all projects.

CREATE OR REPLACE FUNCTION public.fn_assert_project_has_manager(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  IF 'projects.manage_all' = ANY (public.fn_member_permissions(p_organization_id, p_actor)) THEN
    RETURN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.project_member_roles mr
                   JOIN public.project_roles r ON r.id = mr.project_role_id
                  WHERE mr.organization_id = p_organization_id AND mr.project_id = p_project_id
                    AND r.manages_project AND r.is_active
                    AND public.fn_is_active_member(p_organization_id, mr.user_id)) THEN
    RAISE EXCEPTION 'A project needs someone who manages it' USING ERRCODE = 'PT409';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Adds the user to the team, or changes their roles; p_project_role_ids replaces the set.
CREATE OR REPLACE FUNCTION public.fn_set_project_member(
  p_organization_id UUID, p_project_id UUID, p_user_id UUID, p_project_role_ids UUID[], p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_roles UUID[] := ARRAY(SELECT DISTINCT unnest(COALESCE(p_project_role_ids, '{}'::uuid[])));
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF NOT public.fn_is_active_member(p_organization_id, p_user_id) THEN
    RAISE EXCEPTION 'Only active members of the organization can join a project' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(*) FROM public.project_roles
       WHERE organization_id = p_organization_id AND is_active AND id = ANY (v_roles)) <> cardinality(v_roles) THEN
    RAISE EXCEPTION 'Choose active project roles' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.project_members (project_id, organization_id, user_id, added_by)
  VALUES (p_project_id, p_organization_id, p_user_id, p_actor)
  ON CONFLICT (project_id, user_id) DO NOTHING;
  DELETE FROM public.project_member_roles
   WHERE project_id = p_project_id AND user_id = p_user_id AND NOT (project_role_id = ANY (v_roles));
  INSERT INTO public.project_member_roles (project_id, organization_id, user_id, project_role_id)
  SELECT p_project_id, p_organization_id, p_user_id, r FROM unnest(v_roles) AS r
  ON CONFLICT DO NOTHING;

  PERFORM public.fn_assert_project_has_manager(p_organization_id, p_project_id, p_actor);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_remove_project_member(
  p_organization_id UUID, p_project_id UUID, p_user_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  DELETE FROM public.project_members WHERE project_id = p_project_id AND user_id = p_user_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'That person is not on the project' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_project_has_manager(p_organization_id, p_project_id, p_actor);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- p_phases is [{id?, name}] in order: phases with an id are renamed and
-- moved, those without are created, and the project's phases left out are
-- deleted. The current phase cannot be deleted.
CREATE OR REPLACE FUNCTION public.fn_save_project_phases(
  p_organization_id UUID, p_project_id UUID, p_phases JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  ph       RECORD;
  v_keep   UUID[];
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF jsonb_typeof(p_phases) <> 'array' OR jsonb_array_length(p_phases) = 0 THEN
    RAISE EXCEPTION 'A project needs at least one phase' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_phases) e WHERE COALESCE(btrim(e->>'name'), '') = '') THEN
    RAISE EXCEPTION 'Give every phase a name' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(DISTINCT lower(btrim(e->>'name'))) FROM jsonb_array_elements(p_phases) e) <> jsonb_array_length(p_phases) THEN
    RAISE EXCEPTION 'Two phases have the same name' USING ERRCODE = 'PT422';
  END IF;

  v_keep := ARRAY(SELECT (e->>'id')::uuid FROM jsonb_array_elements(p_phases) e WHERE e->>'id' IS NOT NULL);
  IF cardinality(v_keep) <> (SELECT count(DISTINCT x) FROM unnest(v_keep) x)
     OR (SELECT count(*) FROM public.project_phases WHERE project_id = p_project_id AND id = ANY (v_keep)) <> cardinality(v_keep) THEN
    RAISE EXCEPTION 'A phase is not part of this project' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.projects
              WHERE id = p_project_id AND current_phase_id IS NOT NULL AND NOT (current_phase_id = ANY (v_keep))) THEN
    RAISE EXCEPTION 'The current phase cannot be removed: choose another current phase first' USING ERRCODE = 'PT409';
  END IF;

  DELETE FROM public.project_phases WHERE project_id = p_project_id AND NOT (id = ANY (v_keep));
  -- Names are unique per project: park the kept ones on their ids first, so swaps work.
  UPDATE public.project_phases SET name = id::text WHERE project_id = p_project_id;
  FOR ph IN SELECT e, ord FROM jsonb_array_elements(p_phases) WITH ORDINALITY AS u(e, ord) LOOP
    IF ph.e->>'id' IS NULL THEN
      INSERT INTO public.project_phases (organization_id, project_id, name, position)
      VALUES (p_organization_id, p_project_id, btrim(ph.e->>'name'), ph.ord);
    ELSE
      UPDATE public.project_phases SET name = btrim(ph.e->>'name'), position = ph.ord
       WHERE id = (ph.e->>'id')::uuid;
    END IF;
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_assert_project_has_manager(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_set_project_member(UUID, UUID, UUID, UUID[], UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_remove_project_member(UUID, UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_save_project_phases(UUID, UUID, JSONB, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_assert_project_has_manager(UUID, UUID, UUID),
  public.fn_set_project_member(UUID, UUID, UUID, UUID[], UUID),
  public.fn_remove_project_member(UUID, UUID, UUID, UUID),
  public.fn_save_project_phases(UUID, UUID, JSONB, UUID) TO service_role;

COMMIT;
