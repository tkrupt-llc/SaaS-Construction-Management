BEGIN;

-- Projects, Task 7.1 review fix: the project visibility helpers stay callable by
-- signed-in members (the projects, phases and team read policies use them), but
-- a member may only ask about themselves. Asked about someone else they answer
-- false. The backend calls them as the service role, with no signed-in user, and
-- may ask about anyone.

CREATE OR REPLACE FUNCTION public.fn_is_active_member(p_organization_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT (auth.uid() IS NULL OR p_user = auth.uid())
     AND EXISTS (SELECT 1 FROM public.memberships m JOIN public.users u ON u.id = m.user_id
                  WHERE m.organization_id = p_organization_id AND m.user_id = p_user AND m.is_active
                    AND u.is_active AND u.deleted_at IS NULL);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_user_can_see_project(p_organization_id UUID, p_project_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_is_active_member(p_organization_id, p_user)
     AND (EXISTS (SELECT 1 FROM public.project_members pm
                   WHERE pm.organization_id = p_organization_id AND pm.project_id = p_project_id AND pm.user_id = p_user)
          OR public.fn_member_permissions(p_organization_id, p_user) && ARRAY['projects.view_all', 'projects.manage_all']);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_user_can_edit_project(p_organization_id UUID, p_project_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_is_active_member(p_organization_id, p_user)
     AND ('projects.manage_all' = ANY (public.fn_member_permissions(p_organization_id, p_user))
          OR EXISTS (SELECT 1 FROM public.project_member_roles mr
                       JOIN public.project_roles r ON r.id = mr.project_role_id
                      WHERE mr.organization_id = p_organization_id AND mr.project_id = p_project_id
                        AND mr.user_id = p_user AND r.manages_project AND r.is_active));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
