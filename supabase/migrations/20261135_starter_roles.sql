-- The flow's company roles (Phase Decisions, "Default roles and permissions"),
-- agreed with the user on 2026-11-23. Admin and Project Manager already exist; these
-- seven are added for new and existing companies, editable like any other role.
-- Permissions are what exists today; modules add theirs as they are built.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_seed_starter_roles(p_organization_id UUID)
RETURNS VOID AS $$
  WITH starter(key, name, description, sort_order) AS (
    VALUES ('executive', 'Executive', 'Oversees every project; read-only by default.', 1),
           ('development_manager', 'Development Manager', 'Starts and develops projects.', 2),
           ('procurement_manager', 'Procurement Manager', 'Runs bidding and vendor selection.', 3),
           ('cost_controller', 'Cost Controller/QS', 'Owns the cost structure and cost control.', 4),
           ('finance_manager', 'Finance Manager', 'Reviews invoices and payments.', 5),
           ('site_engineer', 'Site Engineer', 'Works on the projects they are assigned to.', 6),
           ('auditor', 'Auditor', 'Read-only access, including audit history.', 7)
  ), grants(role_key, permission_key) AS (
    VALUES ('executive', 'members.view'), ('executive', 'projects.view_all'), ('executive', 'audit.view'),
           ('development_manager', 'members.view'), ('development_manager', 'projects.view_all'),
           ('development_manager', 'projects.create'),
           ('procurement_manager', 'members.view'), ('procurement_manager', 'projects.view_all'),
           ('cost_controller', 'members.view'), ('cost_controller', 'projects.view_all'),
           ('cost_controller', 'cost_codes.manage'),
           ('finance_manager', 'members.view'), ('finance_manager', 'projects.view_all'),
           ('finance_manager', 'cost_codes.manage'),
           ('site_engineer', 'members.view'),
           ('auditor', 'members.view'), ('auditor', 'projects.view_all'), ('auditor', 'audit.view')
  ), added AS (
    -- A company that already has a role with this key or name keeps its own.
    INSERT INTO public.roles (organization_id, key, name, description, is_system)
    SELECT p_organization_id, s.key, s.name, s.description, FALSE
      FROM starter s
     WHERE NOT EXISTS (SELECT 1 FROM public.roles r
                        WHERE r.organization_id = p_organization_id
                          AND (r.key = s.key OR lower(r.name) = lower(s.name)))
     ORDER BY s.sort_order
    RETURNING id, organization_id, key
  )
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT a.id, a.organization_id, g.permission_key
    FROM added a JOIN grants g ON g.role_key = a.key
    JOIN public.permissions p ON p.key = g.permission_key
  ON CONFLICT DO NOTHING;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

-- New companies: Admin and Project Manager as before, then the starter roles.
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
     AND (r.key = 'admin' OR (r.key = 'project_manager' AND p.key IN ('members.view', 'projects.create')))
  ON CONFLICT DO NOTHING;

  PERFORM public.fn_seed_starter_roles(p_organization_id);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Existing companies get the seven new roles only; their Admin and Project Manager
-- roles are left as each company set them.
SELECT public.fn_seed_starter_roles(id) FROM public.organizations;

REVOKE ALL ON FUNCTION public.fn_seed_starter_roles(UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_seed_starter_roles(UUID) TO service_role;

COMMIT;
