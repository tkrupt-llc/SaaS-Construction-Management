BEGIN;

-- Projects, Task 7.1 (3/6 migrations): create, update, archive and restore a
-- project. Creating needs Create projects; changing a project needs edit
-- rights on it (fn_user_can_edit_project). The plan's active-project limit is
-- enforced by the existing trigger on projects.

-- A visible, not deleted project of this organization that the actor may edit.
CREATE OR REPLACE FUNCTION public.fn_require_project_edit(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  IF p_actor IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.projects
                     WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  IF NOT public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Only the project''s manager can change it' USING ERRCODE = 'PT403';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_create_project(
  p_organization_id UUID, p_actor UUID, p_name TEXT, p_project_type_id UUID, p_status TEXT,
  p_details JSONB, p_my_project_role_id UUID)
RETURNS SETOF public.projects AS $$
DECLARE
  v_project  public.projects;
  v_first    UUID;
  d          JSONB := COALESCE(p_details, '{}'::jsonb);
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'projects.create');
  IF NOT EXISTS (SELECT 1 FROM public.project_types
                  WHERE id = p_project_type_id AND organization_id = p_organization_id AND is_active) THEN
    RAISE EXCEPTION 'Choose an active project type' USING ERRCODE = 'PT422';
  END IF;
  IF p_my_project_role_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.project_roles
        WHERE id = p_my_project_role_id AND organization_id = p_organization_id AND is_active) THEN
    RAISE EXCEPTION 'Choose an active project role' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.projects (organization_id, name, project_type_id, status, created_by,
                               description, address, city, state, zip_code, client_name, developer_name,
                               general_contractor_name, construction_manager_name, start_date, estimated_end_date)
  VALUES (p_organization_id, btrim(p_name), p_project_type_id, COALESCE(p_status, 'planning'), p_actor,
          d->>'description', d->>'address', d->>'city', d->>'state', d->>'zip_code', d->>'client_name',
          d->>'developer_name', d->>'general_contractor_name', d->>'construction_manager_name',
          (d->>'start_date')::date, (d->>'estimated_end_date')::date)
  RETURNING * INTO v_project;   -- the creator joins the team (trg_projects_add_creator)

  INSERT INTO public.project_phases (organization_id, project_id, name, position)
  SELECT p_organization_id, v_project.id, tp.name, tp.position
    FROM public.project_type_phases tp
   WHERE tp.project_type_id = p_project_type_id
   ORDER BY tp.position;
  SELECT id INTO v_first FROM public.project_phases WHERE project_id = v_project.id ORDER BY position LIMIT 1;

  IF p_my_project_role_id IS NOT NULL THEN
    INSERT INTO public.project_member_roles (project_id, organization_id, user_id, project_role_id)
    VALUES (v_project.id, p_organization_id, p_actor, p_my_project_role_id);
  END IF;

  RETURN QUERY UPDATE public.projects SET current_phase_id = v_first WHERE id = v_project.id RETURNING *;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Only the keys present in p_changes change; a key with null clears the field
-- (except name and status, which are required).
CREATE OR REPLACE FUNCTION public.fn_update_project(
  p_organization_id UUID, p_project_id UUID, p_actor UUID, p_changes JSONB)
RETURNS SETOF public.projects AS $$
DECLARE
  c JSONB := COALESCE(p_changes, '{}'::jsonb);
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  IF (c ? 'name' AND COALESCE(btrim(c->>'name'), '') = '') OR (c ? 'status' AND c->>'status' IS NULL) THEN
    RAISE EXCEPTION 'A project needs a name and a status' USING ERRCODE = 'PT422';
  END IF;
  IF c ? 'current_phase_id' AND c->>'current_phase_id' IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.project_phases WHERE id = (c->>'current_phase_id')::uuid AND project_id = p_project_id) THEN
    RAISE EXCEPTION 'That phase is not part of this project' USING ERRCODE = 'PT422';
  END IF;

  RETURN QUERY
  UPDATE public.projects p SET
    name                      = CASE WHEN c ? 'name' THEN btrim(c->>'name') ELSE p.name END,
    status                    = CASE WHEN c ? 'status' THEN c->>'status' ELSE p.status END,
    current_phase_id          = CASE WHEN c ? 'current_phase_id' THEN (c->>'current_phase_id')::uuid ELSE p.current_phase_id END,
    description               = CASE WHEN c ? 'description' THEN c->>'description' ELSE p.description END,
    address                   = CASE WHEN c ? 'address' THEN c->>'address' ELSE p.address END,
    city                      = CASE WHEN c ? 'city' THEN c->>'city' ELSE p.city END,
    state                     = CASE WHEN c ? 'state' THEN c->>'state' ELSE p.state END,
    zip_code                  = CASE WHEN c ? 'zip_code' THEN c->>'zip_code' ELSE p.zip_code END,
    client_name               = CASE WHEN c ? 'client_name' THEN c->>'client_name' ELSE p.client_name END,
    developer_name            = CASE WHEN c ? 'developer_name' THEN c->>'developer_name' ELSE p.developer_name END,
    general_contractor_name   = CASE WHEN c ? 'general_contractor_name' THEN c->>'general_contractor_name'
                                     ELSE p.general_contractor_name END,
    construction_manager_name = CASE WHEN c ? 'construction_manager_name' THEN c->>'construction_manager_name'
                                     ELSE p.construction_manager_name END,
    start_date                = CASE WHEN c ? 'start_date' THEN (c->>'start_date')::date ELSE p.start_date END,
    estimated_end_date        = CASE WHEN c ? 'estimated_end_date' THEN (c->>'estimated_end_date')::date
                                     ELSE p.estimated_end_date END
   WHERE p.id = p_project_id AND p.organization_id = p_organization_id
  RETURNING p.*;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_archive_project(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS SETOF public.projects AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  RETURN QUERY UPDATE public.projects SET archived_at = COALESCE(archived_at, NOW()), archived_by = COALESCE(archived_by, p_actor)
   WHERE id = p_project_id AND organization_id = p_organization_id RETURNING *;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Restoring counts toward the plan's active-project limit again (the trigger checks it).
CREATE OR REPLACE FUNCTION public.fn_restore_project(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS SETOF public.projects AS $$
BEGIN
  PERFORM public.fn_require_project_edit(p_organization_id, p_project_id, p_actor);
  RETURN QUERY UPDATE public.projects SET archived_at = NULL, archived_by = NULL
   WHERE id = p_project_id AND organization_id = p_organization_id RETURNING *;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_require_project_edit(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_create_project(UUID, UUID, TEXT, UUID, TEXT, JSONB, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_update_project(UUID, UUID, UUID, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_archive_project(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_restore_project(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_require_project_edit(UUID, UUID, UUID),
  public.fn_create_project(UUID, UUID, TEXT, UUID, TEXT, JSONB, UUID),
  public.fn_update_project(UUID, UUID, UUID, JSONB),
  public.fn_archive_project(UUID, UUID, UUID),
  public.fn_restore_project(UUID, UUID, UUID) TO service_role;

COMMIT;
