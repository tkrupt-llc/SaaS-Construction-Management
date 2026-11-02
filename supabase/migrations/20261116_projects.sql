BEGIN;

-- Projects, Task 7.1 (2/6 migrations): each project's type, its own work
-- phases, its team and the project roles each member holds, and the
-- visibility rule: a member sees a project when on its team, or with the
-- View all projects or Manage all projects permission.

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'public.projects'::regclass AND conname = 'uq_projects_id_org') THEN
    ALTER TABLE public.projects ADD CONSTRAINT uq_projects_id_org UNIQUE (id, organization_id);
  END IF;
END $$;

CREATE TABLE public.project_phases (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL,
  project_id       UUID          NOT NULL,
  name             VARCHAR(100)  NOT NULL CHECK (btrim(name) <> ''),
  position         SMALLINT      NOT NULL CHECK (position >= 1),
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT fk_project_phases_project FOREIGN KEY (project_id, organization_id)
    REFERENCES public.projects (id, organization_id) ON DELETE CASCADE,
  CONSTRAINT uq_project_phases_id_project UNIQUE (id, project_id),
  CONSTRAINT uq_project_phases_position UNIQUE (project_id, position) DEFERRABLE INITIALLY DEFERRED
);
CREATE UNIQUE INDEX uq_project_phases_name ON public.project_phases (project_id, lower(name));
COMMENT ON TABLE public.project_phases IS 'A project''s own work phases (the End-to-End Flow''s Project > Phase level): budgets, bid packages, milestones and tasks are grouped under them in later phases.';

ALTER TABLE public.projects
  ADD COLUMN project_type_id           UUID,
  ADD COLUMN current_phase_id          UUID,
  ADD COLUMN client_name               VARCHAR(255),
  ADD COLUMN developer_name            VARCHAR(255),
  ADD COLUMN general_contractor_name   VARCHAR(255),
  ADD COLUMN construction_manager_name VARCHAR(255),
  ADD CONSTRAINT fk_projects_type FOREIGN KEY (project_type_id, organization_id)
    REFERENCES public.project_types (id, organization_id),
  ADD CONSTRAINT fk_projects_current_phase FOREIGN KEY (current_phase_id, id)
    REFERENCES public.project_phases (id, project_id) DEFERRABLE INITIALLY DEFERRED;
COMMENT ON COLUMN public.projects.current_phase_id IS 'Marker: the work phase the project is mainly in now. Progress itself is the status.';

CREATE TABLE public.project_members (
  project_id       UUID          NOT NULL,
  organization_id  UUID          NOT NULL,
  user_id          UUID          NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  added_by         UUID          REFERENCES public.users(id) ON DELETE SET NULL,
  added_at         TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  PRIMARY KEY (project_id, user_id),
  CONSTRAINT fk_project_members_project FOREIGN KEY (project_id, organization_id)
    REFERENCES public.projects (id, organization_id) ON DELETE CASCADE
);
CREATE INDEX idx_project_members_user ON public.project_members (organization_id, user_id);
COMMENT ON TABLE public.project_members IS 'A project''s team. Being on it is what lets a member see the project.';

CREATE TABLE public.project_member_roles (
  project_id       UUID          NOT NULL,
  organization_id  UUID          NOT NULL,
  user_id          UUID          NOT NULL,
  project_role_id  UUID          NOT NULL,
  PRIMARY KEY (project_id, user_id, project_role_id),
  CONSTRAINT fk_project_member_roles_member FOREIGN KEY (project_id, user_id)
    REFERENCES public.project_members (project_id, user_id) ON DELETE CASCADE,
  CONSTRAINT fk_project_member_roles_role FOREIGN KEY (project_role_id, organization_id)
    REFERENCES public.project_roles (id, organization_id) ON DELETE RESTRICT,
  CONSTRAINT fk_project_member_roles_project FOREIGN KEY (project_id, organization_id)
    REFERENCES public.projects (id, organization_id) ON DELETE CASCADE
);
CREATE INDEX idx_project_member_roles_role ON public.project_member_roles (project_role_id);
COMMENT ON TABLE public.project_member_roles IS 'The project roles each team member holds; one person may hold several, and several people may share one.';

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_phases
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_members
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_member_roles
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_03_org_member_user_id BEFORE INSERT OR UPDATE OF user_id ON public.project_members
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('user_id');
CREATE TRIGGER trg_03_org_member_added_by BEFORE INSERT OR UPDATE OF added_by ON public.project_members
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('added_by');

-- Whoever creates a project joins its team (fn_create_project then adds their role).
CREATE OR REPLACE FUNCTION public.fn_projects_add_creator()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.project_members (project_id, organization_id, user_id, added_by)
  VALUES (NEW.id, NEW.organization_id, NEW.created_by, NEW.created_by)
  ON CONFLICT DO NOTHING;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_projects_add_creator
  AFTER INSERT ON public.projects FOR EACH ROW EXECUTE FUNCTION public.fn_projects_add_creator();

-- Existing projects: their creator joins the team, so nobody loses sight of them.
INSERT INTO public.project_members (project_id, organization_id, user_id, added_by)
SELECT p.id, p.organization_id, p.created_by, p.created_by
  FROM public.projects p
 WHERE EXISTS (SELECT 1 FROM public.memberships m
                WHERE m.organization_id = p.organization_id AND m.user_id = p.created_by AND m.is_active)
ON CONFLICT DO NOTHING;

-- An active member of an active account.
CREATE OR REPLACE FUNCTION public.fn_is_active_member(p_organization_id UUID, p_user UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (SELECT 1 FROM public.memberships m JOIN public.users u ON u.id = m.user_id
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

-- Reads: projects and their phases and team follow the visibility rule.
DROP POLICY org_read ON public.projects;
CREATE POLICY team_read ON public.projects FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids())
         AND public.fn_user_can_see_project(organization_id, id, auth.uid()));

ALTER TABLE public.project_phases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_member_roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY team_read ON public.project_phases FOR SELECT TO authenticated
  USING (public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
CREATE POLICY team_read ON public.project_members FOR SELECT TO authenticated
  USING (public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
CREATE POLICY team_read ON public.project_member_roles FOR SELECT TO authenticated
  USING (public.fn_user_can_see_project(organization_id, project_id, auth.uid()));
REVOKE ALL ON public.project_phases, public.project_members, public.project_member_roles FROM anon, authenticated;
GRANT SELECT ON public.project_phases, public.project_members, public.project_member_roles TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.project_phases, public.project_members, public.project_member_roles TO service_role;

REVOKE ALL ON FUNCTION public.fn_projects_add_creator() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_is_active_member(UUID, UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fn_user_can_see_project(UUID, UUID, UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.fn_user_can_edit_project(UUID, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fn_is_active_member(UUID, UUID) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_user_can_see_project(UUID, UUID, UUID) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.fn_user_can_edit_project(UUID, UUID, UUID) TO authenticated, service_role;

COMMIT;
