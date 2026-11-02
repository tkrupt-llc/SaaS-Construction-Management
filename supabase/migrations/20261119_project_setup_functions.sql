BEGIN;

-- Projects, Task 7.1 (5/6 migrations): editing the company's project setup —
-- project types with their starter phases, and project roles. All need the
-- Manage project setup permission. A type's phases are copied into each new
-- project, so editing them leaves existing projects alone.

-- p_phases is a JSON array of phase names, in order.
CREATE OR REPLACE FUNCTION public.fn_save_project_type(
  p_organization_id UUID, p_type_id UUID, p_name TEXT, p_is_active BOOLEAN, p_phases JSONB, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id    UUID := p_type_id;
  v_name  TEXT := btrim(COALESCE(p_name, ''));
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'projects.setup');
  IF v_name = '' THEN
    RAISE EXCEPTION 'Give the project type a name' USING ERRCODE = 'PT422';
  END IF;
  IF jsonb_typeof(p_phases) IS DISTINCT FROM 'array' OR jsonb_array_length(p_phases) = 0
     OR EXISTS (SELECT 1 FROM jsonb_array_elements_text(p_phases) n WHERE btrim(n) = '') THEN
    RAISE EXCEPTION 'Give the type at least one named phase' USING ERRCODE = 'PT422';
  END IF;
  IF (SELECT count(DISTINCT lower(btrim(n))) FROM jsonb_array_elements_text(p_phases) n) <> jsonb_array_length(p_phases) THEN
    RAISE EXCEPTION 'Two phases have the same name' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.project_types
              WHERE organization_id = p_organization_id AND lower(name) = lower(v_name)
                AND id IS DISTINCT FROM p_type_id) THEN
    RAISE EXCEPTION 'A project type with that name already exists' USING ERRCODE = 'PT409';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.project_types (organization_id, name, is_active, sort_order)
    VALUES (p_organization_id, v_name, COALESCE(p_is_active, TRUE),
            (SELECT COALESCE(max(sort_order), 0) + 1 FROM public.project_types WHERE organization_id = p_organization_id))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.project_types SET name = v_name, is_active = COALESCE(p_is_active, is_active)
     WHERE id = v_id AND organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Project type not found' USING ERRCODE = 'PT404';
    END IF;
    DELETE FROM public.project_type_phases WHERE project_type_id = v_id;
  END IF;

  INSERT INTO public.project_type_phases (organization_id, project_type_id, name, position)
  SELECT p_organization_id, v_id, btrim(n), ord FROM jsonb_array_elements_text(p_phases) WITH ORDINALITY AS u(n, ord);
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_project_type(p_organization_id UUID, p_type_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'projects.setup');
  IF EXISTS (SELECT 1 FROM public.projects WHERE project_type_id = p_type_id AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Projects use this type: turn it off instead' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.project_types WHERE id = p_type_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Project type not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- On create the key is made from the name ("Design architect" -> design_architect)
-- and never changes afterwards.
CREATE OR REPLACE FUNCTION public.fn_save_project_role(
  p_organization_id UUID, p_role_id UUID, p_name TEXT, p_manages_project BOOLEAN, p_is_active BOOLEAN, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id    UUID := p_role_id;
  v_name  TEXT := btrim(COALESCE(p_name, ''));
  v_key   TEXT;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'projects.setup');
  IF v_name = '' THEN
    RAISE EXCEPTION 'Give the project role a name' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.project_roles
              WHERE organization_id = p_organization_id AND lower(name) = lower(v_name)
                AND id IS DISTINCT FROM p_role_id) THEN
    RAISE EXCEPTION 'A project role with that name already exists' USING ERRCODE = 'PT409';
  END IF;

  IF v_id IS NULL THEN
    v_key := left(btrim(regexp_replace(lower(v_name), '[^a-z0-9]+', '_', 'g'), '_'), 40);
    IF v_key !~ '^[a-z]' THEN
      v_key := left('role_' || v_key, 40);
    END IF;
    v_key := rtrim(v_key, '_');
    IF EXISTS (SELECT 1 FROM public.project_roles WHERE organization_id = p_organization_id AND key = v_key) THEN
      RAISE EXCEPTION 'A project role with that name already exists' USING ERRCODE = 'PT409';
    END IF;
    INSERT INTO public.project_roles (organization_id, key, name, manages_project, is_active, sort_order)
    VALUES (p_organization_id, v_key, v_name, COALESCE(p_manages_project, FALSE), COALESCE(p_is_active, TRUE),
            (SELECT COALESCE(max(sort_order), 0) + 1 FROM public.project_roles WHERE organization_id = p_organization_id))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.project_roles
       SET name = v_name, manages_project = COALESCE(p_manages_project, manages_project),
           is_active = COALESCE(p_is_active, is_active)
     WHERE id = v_id AND organization_id = p_organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Project role not found' USING ERRCODE = 'PT404';
    END IF;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Task 6 re-creates this to also refuse roles that approval steps go to.
CREATE OR REPLACE FUNCTION public.fn_delete_project_role(p_organization_id UUID, p_role_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'projects.setup');
  IF EXISTS (SELECT 1 FROM public.project_member_roles WHERE project_role_id = p_role_id AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Project team members hold this role: turn it off instead' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.project_roles WHERE id = p_role_id AND organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Project role not found' USING ERRCODE = 'PT404';
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Sets the display order; ids left out keep their place after the listed ones.
CREATE OR REPLACE FUNCTION public.fn_reorder_project_setup(
  p_organization_id UUID, p_types UUID[], p_roles UUID[], p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'projects.setup');
  UPDATE public.project_types t SET sort_order = u.ord
    FROM unnest(COALESCE(p_types, '{}'::uuid[])) WITH ORDINALITY AS u(id, ord)
   WHERE t.id = u.id AND t.organization_id = p_organization_id;
  UPDATE public.project_roles r SET sort_order = u.ord
    FROM unnest(COALESCE(p_roles, '{}'::uuid[])) WITH ORDINALITY AS u(id, ord)
   WHERE r.id = u.id AND r.organization_id = p_organization_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_save_project_type(UUID, UUID, TEXT, BOOLEAN, JSONB, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_delete_project_type(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_save_project_role(UUID, UUID, TEXT, BOOLEAN, BOOLEAN, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_delete_project_role(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_reorder_project_setup(UUID, UUID[], UUID[], UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_save_project_type(UUID, UUID, TEXT, BOOLEAN, JSONB, UUID),
  public.fn_delete_project_type(UUID, UUID, UUID),
  public.fn_save_project_role(UUID, UUID, TEXT, BOOLEAN, BOOLEAN, UUID),
  public.fn_delete_project_role(UUID, UUID, UUID),
  public.fn_reorder_project_setup(UUID, UUID[], UUID[], UUID) TO service_role;

COMMIT;
