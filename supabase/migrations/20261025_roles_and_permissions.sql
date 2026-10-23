BEGIN;

-- Phase 2 (Tasks 2.1, 2.2): organization-defined roles and a permission matrix.
--
--   permissions        platform catalog; a module adds its permissions when it is built
--   roles              per organization; key is stable, name is editable
--   role_permissions   the matrix
--
-- memberships.role and organization_invitations.role keep holding a role key, now
-- validated against the organization's roles instead of a fixed list. The built-in
-- 'admin' role cannot be deleted, renamed or lose a permission, so the last-admin
-- guard and the amount-tier approval checks (replaced by the Phase 3 approval
-- engine) keep working unchanged.

CREATE TABLE public.permissions (
  key          VARCHAR(60)  PRIMARY KEY CHECK (key ~ '^[a-z][a-z_]*\.[a-z][a-z_]*$'),
  module       VARCHAR(40)  NOT NULL,
  label        VARCHAR(80)  NOT NULL,
  description  VARCHAR(200) NOT NULL,
  sort_order   SMALLINT     NOT NULL DEFAULT 0
);
COMMENT ON TABLE public.permissions IS 'Platform catalog of permissions. Only permissions that are enforced are listed; each module adds its own when it is built.';

INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('organization.manage', 'Organization', 'Manage organization',   'Edit the organization profile and regional defaults.', 10),
  ('security.manage',     'Organization', 'Manage security',       'Set the organization''s sign-in and MFA policy.', 20),
  ('billing.manage',      'Organization', 'Manage billing',        'See the subscription, plan usage and billing invoices.', 30),
  ('audit.view',          'Organization', 'View audit history',    'See the audit log, sign-in events and settings history.', 40),
  ('members.view',        'People',       'View members',          'See who belongs to the organization and their roles.', 50),
  ('members.invite',      'People',       'Invite members',        'Create, list and revoke invitations.', 60),
  ('members.manage',      'People',       'Manage members',        'Change members'' roles and deactivate members.', 70),
  ('roles.manage',        'People',       'Manage roles',          'Create, edit and delete roles and their permissions.', 80);

CREATE TABLE public.roles (
  id               UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  -- 20 characters: memberships.role and organization_invitations.role are VARCHAR(20).
  key              VARCHAR(20)  NOT NULL CHECK (key ~ '^[a-z][a-z0-9_]*$'),
  name             VARCHAR(80)  NOT NULL CHECK (btrim(name) <> ''),
  description      VARCHAR(300),
  is_system        BOOLEAN      NOT NULL DEFAULT FALSE,
  created_by       UUID         REFERENCES public.users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_roles_org_key UNIQUE (organization_id, key),
  CONSTRAINT uq_roles_id_org UNIQUE (id, organization_id)
);
CREATE UNIQUE INDEX uq_roles_org_name ON public.roles (organization_id, lower(name));
COMMENT ON TABLE public.roles IS 'Roles defined per organization. key is stable and referenced by memberships and invitations; name is what people see. is_system marks the built-in admin role.';

CREATE TABLE public.role_permissions (
  role_id          UUID         NOT NULL,
  organization_id  UUID         NOT NULL,
  permission_key   VARCHAR(60)  NOT NULL REFERENCES public.permissions(key) ON DELETE CASCADE,
  created_at       TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  PRIMARY KEY (role_id, permission_key),
  CONSTRAINT fk_role_permissions_role FOREIGN KEY (role_id, organization_id)
    REFERENCES public.roles (id, organization_id) ON DELETE CASCADE
);
CREATE INDEX idx_role_permissions_org ON public.role_permissions (organization_id);
COMMENT ON TABLE public.role_permissions IS 'The role-permission matrix. organization_id must match the role''s organization (composite foreign key).';

CREATE TRIGGER trg_roles_updated_at
  BEFORE UPDATE ON public.roles FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();

-- Role keys and ownership never change; the built-in role cannot be removed or renamed.
CREATE OR REPLACE FUNCTION public.fn_roles_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.is_system THEN
      RAISE EXCEPTION 'The built-in % role cannot be deleted', OLD.name USING ERRCODE = 'PT409';
    END IF;
    RETURN OLD;
  END IF;
  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.key IS DISTINCT FROM OLD.key
     OR NEW.is_system IS DISTINCT FROM OLD.is_system THEN
    RAISE EXCEPTION 'A role''s key and organization cannot change' USING ERRCODE = 'PT409';
  END IF;
  IF OLD.is_system AND NEW.name IS DISTINCT FROM OLD.name THEN
    RAISE EXCEPTION 'The built-in % role cannot be renamed', OLD.name USING ERRCODE = 'PT409';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
CREATE TRIGGER trg_01_roles_guard
  BEFORE UPDATE OR DELETE ON public.roles FOR EACH ROW EXECUTE FUNCTION public.fn_roles_guard();

-- The built-in role always holds every permission, so someone can always manage the organization.
CREATE OR REPLACE FUNCTION public.fn_role_permissions_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.roles WHERE id = OLD.role_id AND is_system)
     AND EXISTS (SELECT 1 FROM public.permissions WHERE key = OLD.permission_key) THEN
    RAISE EXCEPTION 'Permissions of the built-in role cannot be removed' USING ERRCODE = 'PT409';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_01_role_permissions_guard
  BEFORE DELETE ON public.role_permissions FOR EACH ROW EXECUTE FUNCTION public.fn_role_permissions_guard();

-- A permission added to the catalog is granted to every built-in admin role at once.
CREATE OR REPLACE FUNCTION public.fn_grant_new_permission_to_admins()
RETURNS TRIGGER AS $$
BEGIN
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT r.id, r.organization_id, NEW.key FROM public.roles r WHERE r.is_system
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_permissions_grant_admins
  AFTER INSERT ON public.permissions FOR EACH ROW EXECUTE FUNCTION public.fn_grant_new_permission_to_admins();

-- Starter roles for an organization: Admin (everything), Project Manager and Viewer.
CREATE OR REPLACE FUNCTION public.fn_seed_default_roles(p_organization_id UUID)
RETURNS VOID AS $$
BEGIN
  INSERT INTO public.roles (organization_id, key, name, description, is_system) VALUES
    (p_organization_id, 'admin', 'Admin', 'Full access to the organization. Built in; cannot be removed.', TRUE),
    (p_organization_id, 'project_manager', 'Project Manager', 'Runs projects; sees the team.', FALSE),
    (p_organization_id, 'viewer', 'Viewer', 'Read-only access.', FALSE)
  ON CONFLICT (organization_id, key) DO NOTHING;

  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT r.id, r.organization_id, p.key
    FROM public.roles r CROSS JOIN public.permissions p
   WHERE r.organization_id = p_organization_id
     AND (r.key = 'admin'
          OR (r.key IN ('project_manager', 'viewer') AND p.key IN ('members.view')))
  ON CONFLICT DO NOTHING;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_organizations_seed_roles()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_default_roles(NEW.id);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
-- Fires at the end of the INSERT statement, before fn_create_organization adds the
-- first admin membership that references the 'admin' role.
CREATE TRIGGER trg_organizations_seed_roles
  AFTER INSERT ON public.organizations FOR EACH ROW EXECUTE FUNCTION public.fn_organizations_seed_roles();

SELECT public.fn_seed_default_roles(id) FROM public.organizations;

-- memberships and invitations now reference the organization's roles.
ALTER TABLE public.memberships DROP CONSTRAINT memberships_role_check;
ALTER TABLE public.memberships
  ADD CONSTRAINT fk_memberships_role FOREIGN KEY (organization_id, role)
  REFERENCES public.roles (organization_id, key) ON UPDATE RESTRICT ON DELETE RESTRICT;

ALTER TABLE public.organization_invitations DROP CONSTRAINT organization_invitations_role_check;
ALTER TABLE public.organization_invitations
  ADD CONSTRAINT fk_invitations_role FOREIGN KEY (organization_id, role)
  REFERENCES public.roles (organization_id, key) ON UPDATE RESTRICT ON DELETE RESTRICT;

COMMENT ON COLUMN public.memberships.role IS 'Key of one of the organization''s roles (roles.key).';
COMMENT ON COLUMN public.organization_invitations.role IS 'Key of the role the invitee will get (roles.key).';

-- Permission checks. A permission counts only for an active member of an active
-- organization whose user account is active.
CREATE OR REPLACE FUNCTION public.fn_member_permissions(p_organization_id UUID, p_user_id UUID)
RETURNS TEXT[] AS $$
  SELECT COALESCE(array_agg(rp.permission_key::text ORDER BY rp.permission_key), ARRAY[]::TEXT[])
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
    JOIN public.users u ON u.id = m.user_id AND u.is_active AND u.deleted_at IS NULL
    JOIN public.roles r ON r.organization_id = m.organization_id AND r.key = m.role
    JOIN public.role_permissions rp ON rp.role_id = r.id
   WHERE m.organization_id = p_organization_id AND m.user_id = p_user_id AND m.is_active;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_require_permission(p_organization_id UUID, p_user_id UUID, p_permission TEXT)
RETURNS VOID AS $$
BEGIN
  IF p_user_id IS NULL OR NOT (p_permission = ANY (public.fn_member_permissions(p_organization_id, p_user_id))) THEN
    RAISE EXCEPTION 'This action needs the % permission', p_permission USING ERRCODE = 'PT403';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- For RLS policies: organizations where the signed-in user holds a permission.
CREATE OR REPLACE FUNCTION public.fn_user_org_ids_with(p_permission TEXT)
RETURNS SETOF UUID AS $$
  SELECT m.organization_id
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
    JOIN public.users u ON u.id = m.user_id AND u.is_active AND u.deleted_at IS NULL
    JOIN public.roles r ON r.organization_id = m.organization_id AND r.key = m.role
    JOIN public.role_permissions rp ON rp.role_id = r.id AND rp.permission_key = p_permission
   WHERE m.user_id = auth.uid() AND m.is_active;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Policies that were "admins only" now name the permission they need.
DROP POLICY invitations_admin_read ON public.organization_invitations;
CREATE POLICY invitations_read ON public.organization_invitations FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('members.invite')));

DROP POLICY membership_read ON public.memberships;
CREATE POLICY membership_read ON public.memberships FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR organization_id IN (SELECT public.fn_user_org_ids_with('members.view')));

DROP POLICY subscriptions_admin_read ON public.subscriptions;
CREATE POLICY subscriptions_read ON public.subscriptions FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('billing.manage')));

DROP POLICY admin_read ON public.billing_invoices;
CREATE POLICY billing_read ON public.billing_invoices FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('billing.manage')));

DROP POLICY admin_read ON public.organization_settings_history;
CREATE POLICY audit_read ON public.organization_settings_history FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('audit.view')));

DROP POLICY admin_read ON public.audit_log;
CREATE POLICY audit_read ON public.audit_log FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('audit.view')));

DROP POLICY own_or_admin_read ON public.auth_events;
CREATE POLICY own_or_audit_read ON public.auth_events FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR organization_id IN (SELECT public.fn_user_org_ids_with('audit.view')));

DROP POLICY admin_read ON public.reminders;
CREATE POLICY manage_read ON public.reminders FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('organization.manage')));

DROP FUNCTION public.fn_user_admin_org_ids();

-- The new tables: members read their own organization's roles; only the backend writes.
ALTER TABLE public.permissions ENABLE ROW LEVEL SECURITY;
CREATE POLICY catalog_read ON public.permissions FOR SELECT TO authenticated USING (TRUE);
ALTER TABLE public.roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.roles FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
ALTER TABLE public.role_permissions ENABLE ROW LEVEL SECURITY;
CREATE POLICY org_read ON public.role_permissions FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));

REVOKE ALL ON public.permissions, public.roles, public.role_permissions FROM anon, authenticated;
GRANT SELECT ON public.permissions, public.roles, public.role_permissions TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.roles, public.role_permissions TO service_role;
GRANT SELECT ON public.permissions TO service_role;

-- Invitations: permission-based, and nobody can grant more than they hold.
CREATE OR REPLACE FUNCTION public.fn_create_invitation(
  p_organization_id UUID, p_email TEXT, p_role TEXT, p_token_hash TEXT, p_invited_by UUID,
  p_valid_days INTEGER DEFAULT 7
)
RETURNS SETOF public.organization_invitations AS $$
DECLARE
  v_row   public.organization_invitations;
  v_email TEXT := lower(btrim(COALESCE(p_email, '')));
  v_mine  TEXT[];
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_invited_by, 'members.invite');
  IF NOT EXISTS (SELECT 1 FROM public.roles WHERE organization_id = p_organization_id AND key = p_role) THEN
    RAISE EXCEPTION 'Unknown role: %', p_role USING ERRCODE = 'PT422';
  END IF;
  v_mine := public.fn_member_permissions(p_organization_id, p_invited_by);
  IF EXISTS (SELECT 1 FROM public.role_permissions rp JOIN public.roles r ON r.id = rp.role_id
              WHERE r.organization_id = p_organization_id AND r.key = p_role
                AND NOT (rp.permission_key = ANY (v_mine))) THEN
    RAISE EXCEPTION 'You cannot invite someone to a role with permissions you do not have' USING ERRCODE = 'PT403';
  END IF;
  IF v_email = '' OR v_email !~ '^[^@\s]+@[^@\s]+$' THEN
    RAISE EXCEPTION 'A valid email address is required' USING ERRCODE = 'PT422';
  END IF;
  IF p_valid_days IS NULL OR p_valid_days NOT BETWEEN 1 AND 30 THEN
    RAISE EXCEPTION 'An invitation is valid for 1 to 30 days' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.memberships m JOIN public.users u ON u.id = m.user_id
              WHERE m.organization_id = p_organization_id AND m.is_active AND lower(u.email) = v_email) THEN
    RAISE EXCEPTION 'That person is already a member' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO public.organization_invitations (organization_id, email, role, token_hash, status, invited_by, expires_at)
  VALUES (p_organization_id, v_email, p_role, p_token_hash, 'pending', p_invited_by,
          NOW() + make_interval(days => p_valid_days))
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_revoke_invitation(p_organization_id UUID, p_invitation_id UUID, p_revoked_by UUID)
RETURNS SETOF public.organization_invitations AS $$
DECLARE
  v_row public.organization_invitations;
BEGIN
  PERFORM public.fn_assert_in_org('organization_invitations', p_invitation_id, p_organization_id);
  PERFORM public.fn_require_permission(p_organization_id, p_revoked_by, 'members.invite');
  UPDATE public.organization_invitations SET status = 'revoked'
   WHERE id = p_invitation_id AND status = 'pending' RETURNING * INTO v_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Only a pending invitation can be revoked' USING ERRCODE = 'PT409';
  END IF;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Function access: only fn_user_org_ids_with is needed by signed-in users (RLS policies).
REVOKE EXECUTE ON FUNCTION public.fn_member_permissions(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_require_permission(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_seed_default_roles(UUID) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_user_org_ids_with(TEXT) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.fn_roles_guard() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_role_permissions_guard() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_grant_new_permission_to_admins() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_organizations_seed_roles() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_member_permissions(UUID, UUID), public.fn_require_permission(UUID, UUID, TEXT),
  public.fn_seed_default_roles(UUID), public.fn_user_org_ids_with(TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.fn_user_org_ids_with(TEXT) TO authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_create_invitation(UUID, TEXT, TEXT, TEXT, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fn_revoke_invitation(UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_create_invitation(UUID, TEXT, TEXT, TEXT, UUID, INTEGER),
  public.fn_revoke_invitation(UUID, UUID, UUID) TO service_role;

COMMIT;
