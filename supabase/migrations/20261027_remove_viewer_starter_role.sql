BEGIN;

-- Viewer is no longer a starter role. Until modules add view-only and edit
-- permissions it held the same permissions as Project Manager, so it gave a
-- member nothing different. An organization that wants a read-only role can
-- create one.

CREATE OR REPLACE FUNCTION public.fn_seed_default_roles(p_organization_id UUID)
RETURNS VOID AS $$
BEGIN
  INSERT INTO public.roles (organization_id, key, name, description, is_system) VALUES
    (p_organization_id, 'admin', 'Admin', 'Full access to the organization. Built in; cannot be removed.', TRUE),
    (p_organization_id, 'project_manager', 'Project Manager', 'Runs projects; sees the team.', FALSE)
  ON CONFLICT (organization_id, key) DO NOTHING;

  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT r.id, r.organization_id, p.key
    FROM public.roles r CROSS JOIN public.permissions p
   WHERE r.organization_id = p_organization_id
     AND (r.key = 'admin' OR (r.key = 'project_manager' AND p.key IN ('members.view')))
  ON CONFLICT DO NOTHING;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Existing organizations: remove the seeded Viewer role where nobody uses it, by
-- the same rule as fn_delete_role (no active member, no pending invitation;
-- inactive memberships that name it go with it). Where it is in use it stays,
-- and an admin can move those members and delete it.
CREATE TEMP TABLE unused_viewer_roles ON COMMIT DROP AS
SELECT r.id, r.organization_id, r.key
  FROM public.roles r
 WHERE r.key = 'viewer' AND NOT r.is_system
   AND NOT EXISTS (SELECT 1 FROM public.memberships m
                    WHERE m.organization_id = r.organization_id AND m.role = r.key AND m.is_active)
   AND NOT EXISTS (SELECT 1 FROM public.organization_invitations i
                    WHERE i.organization_id = r.organization_id AND i.role = r.key AND i.status = 'pending');

DELETE FROM public.memberships m
 USING unused_viewer_roles u
 WHERE m.organization_id = u.organization_id AND m.role = u.key AND NOT m.is_active;

DELETE FROM public.roles r USING unused_viewer_roles u WHERE r.id = u.id;

COMMIT;
