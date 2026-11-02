BEGIN;

-- Projects, Task 7.1 (1/6 migrations): each company's project types (with the
-- work phases a new project of that type starts with) and project roles, plus
-- the project permissions. Starter data follows the End-to-End Flow: its
-- opportunity types, work phases named by the work they cover, and a short
-- list of project roles that companies extend.

CREATE TABLE public.project_types (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  name             VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  sort_order       INTEGER       NOT NULL DEFAULT 0,
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_project_types_id_org UNIQUE (id, organization_id)
);
CREATE UNIQUE INDEX uq_project_types_name ON public.project_types (organization_id, lower(name));
COMMENT ON TABLE public.project_types IS 'A company''s project types. In use: deactivate rather than delete.';

CREATE TABLE public.project_type_phases (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL,
  project_type_id  UUID          NOT NULL,
  name             VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  position         SMALLINT      NOT NULL CHECK (position >= 1),
  CONSTRAINT fk_project_type_phases_type FOREIGN KEY (project_type_id, organization_id)
    REFERENCES public.project_types (id, organization_id) ON DELETE CASCADE,
  CONSTRAINT uq_project_type_phases_position UNIQUE (project_type_id, position)
);
COMMENT ON TABLE public.project_type_phases IS 'The work phases a new project of this type starts with (copied; later edits to the type do not change existing projects).';

CREATE TABLE public.project_roles (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  key              VARCHAR(40)   NOT NULL CHECK (key ~ '^[a-z][a-z0-9_]{0,39}$'),
  name             VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  manages_project  BOOLEAN       NOT NULL DEFAULT FALSE,
  sort_order       INTEGER       NOT NULL DEFAULT 0,
  is_active        BOOLEAN       NOT NULL DEFAULT TRUE,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_project_roles_key UNIQUE (organization_id, key),
  CONSTRAINT uq_project_roles_id_org UNIQUE (id, organization_id)
);
CREATE UNIQUE INDEX uq_project_roles_name ON public.project_roles (organization_id, lower(name));
COMMENT ON TABLE public.project_roles IS 'Who does what on a project (the project''s PM, its cost controller...). They grant no permissions: they set who is on the team, who approval steps for the role go to, and, with manages_project, who may edit the project.';

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_types
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_type_phases
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_roles
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();

ALTER TABLE public.project_types ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_type_phases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.project_types FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
CREATE POLICY org_read ON public.project_type_phases FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
CREATE POLICY org_read ON public.project_roles FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
REVOKE ALL ON public.project_types, public.project_type_phases, public.project_roles FROM anon, authenticated;
GRANT SELECT ON public.project_types, public.project_type_phases, public.project_roles TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.project_types, public.project_type_phases, public.project_roles TO service_role;

-- Starter types, phases and roles; safe to run again (adds only what is missing).
CREATE OR REPLACE FUNCTION public.fn_seed_project_setup(p_organization_id UUID)
RETURNS VOID AS $$
DECLARE
  t       RECORD;
  v_type  UUID;
BEGIN
  FOR t IN SELECT * FROM (VALUES
      (1, 'Raw land acquisition', ARRAY['Acquisition and due diligence', 'Entitlements']),
      (2, 'Horizontal land development', ARRAY['Site preparation', 'Infrastructure', 'Plot handover']),
      (3, 'Vertical residential development', ARRAY['Site and infrastructure works', 'Building construction']),
      (4, 'Commercial development', ARRAY['Site and infrastructure works', 'Building construction', 'Fit-out']),
      (5, 'Infrastructure development', ARRAY['Enabling works', 'Main works']),
      (6, 'Renovation or redevelopment', ARRAY['Strip-out and demolition', 'Renovation works']),
      (7, 'General contracting', ARRAY['Construction'])
    ) AS s(sort_order, name, phases) LOOP
    IF NOT EXISTS (SELECT 1 FROM public.project_types
                    WHERE organization_id = p_organization_id AND lower(name) = lower(t.name)) THEN
      INSERT INTO public.project_types (organization_id, name, sort_order)
      VALUES (p_organization_id, t.name, t.sort_order) RETURNING id INTO v_type;
      INSERT INTO public.project_type_phases (organization_id, project_type_id, name, position)
      SELECT p_organization_id, v_type, phase, ord FROM unnest(t.phases) WITH ORDINALITY AS u(phase, ord);
    END IF;
  END LOOP;

  INSERT INTO public.project_roles (organization_id, key, name, manages_project, sort_order)
  SELECT p_organization_id, r.key, r.name, r.manages, r.sort_order
    FROM (VALUES ('project_manager', 'Project manager', TRUE, 1), ('construction_manager', 'Construction manager', FALSE, 2),
                 ('procurement_manager', 'Procurement manager', FALSE, 3), ('cost_controller', 'Cost controller', FALSE, 4),
                 ('site_engineer', 'Site engineer', FALSE, 5), ('consultant', 'Consultant', FALSE, 6))
         AS r(key, name, manages, sort_order)
   WHERE NOT EXISTS (SELECT 1 FROM public.project_roles x
                      WHERE x.organization_id = p_organization_id AND (x.key = r.key OR lower(x.name) = lower(r.name)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_organizations_seed_project_setup()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_project_setup(NEW.id);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_organizations_seed_project_setup
  AFTER INSERT ON public.organizations FOR EACH ROW EXECUTE FUNCTION public.fn_organizations_seed_project_setup();

SELECT public.fn_seed_project_setup(id) FROM public.organizations;

-- Project permissions.
INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('projects.view_all', 'Projects', 'View all projects', 'See every project, not only those whose team you are on.', 100),
  ('projects.manage_all', 'Projects', 'Manage all projects', 'See and edit every project and its team.', 101),
  ('projects.create', 'Projects', 'Create projects', 'Create new projects; you join the team of each one you create.', 102),
  ('projects.setup', 'Projects', 'Manage project setup', 'Edit project types, their starter phases and the project roles.', 103);

-- Starter defaults for new organizations (copy of 20261027 plus projects.create
-- for Project Manager; Admin already gets every permission).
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
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Existing organizations: Admin gets all four, the starter Project Manager role
-- gets Create projects.
INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
SELECT r.id, r.organization_id, p.key
  FROM public.roles r JOIN public.permissions p ON p.key LIKE 'projects.%'
 WHERE r.key = 'admin' OR (r.key = 'project_manager' AND p.key = 'projects.create')
ON CONFLICT DO NOTHING;

REVOKE ALL ON FUNCTION public.fn_seed_project_setup(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_organizations_seed_project_setup() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_seed_project_setup(UUID) TO service_role;

COMMIT;
