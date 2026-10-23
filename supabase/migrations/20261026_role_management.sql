BEGIN;

-- Phase 2 (Task 2.3): managing roles and members.
--
-- Every function takes the acting user and checks, in the database:
--   * the actor holds the needed permission (roles.manage / members.manage)
--   * no escalation: the actor holds every permission they grant, and every
--     permission of a member or role they change
--   * the built-in admin role is read-only; nobody changes their own role or
--     removes themselves; the last-admin guard still applies

-- Invitations validate their role when created (fn_create_invitation) and when
-- accepted (the membership foreign key). Without this foreign key, a role can be
-- deleted once no pending invitation uses it, even if old invitations named it.
ALTER TABLE public.organization_invitations DROP CONSTRAINT fk_invitations_role;

-- Raises unless every key exists and the actor holds it.
CREATE OR REPLACE FUNCTION public.fn_assert_grantable(p_organization_id UUID, p_actor UUID, p_permissions TEXT[])
RETURNS VOID AS $$
DECLARE
  v_unknown TEXT[];
BEGIN
  SELECT array_agg(k) INTO v_unknown
    FROM unnest(COALESCE(p_permissions, ARRAY[]::TEXT[])) k
   WHERE NOT EXISTS (SELECT 1 FROM public.permissions p WHERE p.key = k);
  IF v_unknown IS NOT NULL THEN
    RAISE EXCEPTION 'Unknown permission: %', array_to_string(v_unknown, ', ') USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(COALESCE(p_permissions, ARRAY[]::TEXT[])) k
              WHERE NOT (k = ANY (public.fn_member_permissions(p_organization_id, p_actor)))) THEN
    RAISE EXCEPTION 'You cannot grant or change permissions you do not have' USING ERRCODE = 'PT403';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_role_permission_keys(p_role_id UUID)
RETURNS TEXT[] AS $$
  SELECT COALESCE(array_agg(permission_key::text), ARRAY[]::TEXT[])
    FROM public.role_permissions WHERE role_id = p_role_id;
$$ LANGUAGE sql STABLE SET search_path = public, pg_temp;

-- A stable key from the name: lowercase, underscores, at most 20 characters, unique.
CREATE OR REPLACE FUNCTION public.fn_new_role_key(p_organization_id UUID, p_name TEXT)
RETURNS TEXT AS $$
DECLARE
  v_base TEXT := trim(BOTH '_' FROM regexp_replace(lower(p_name), '[^a-z0-9]+', '_', 'g'));
  v_key  TEXT;
  v_n    INTEGER := 1;
BEGIN
  IF v_base = '' OR v_base !~ '^[a-z]' THEN
    v_base := 'role_' || v_base;
  END IF;
  v_base := trim(BOTH '_' FROM left(v_base, 17));
  v_key := v_base;
  WHILE EXISTS (SELECT 1 FROM public.roles WHERE organization_id = p_organization_id AND key = v_key) LOOP
    v_n := v_n + 1;
    v_key := v_base || '_' || v_n;
  END LOOP;
  RETURN v_key;
END;
$$ LANGUAGE plpgsql STABLE SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_create_role(
  p_organization_id UUID, p_name TEXT, p_description TEXT, p_permissions TEXT[], p_actor UUID
)
RETURNS SETOF public.roles AS $$
DECLARE
  v_role public.roles;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'roles.manage');
  PERFORM public.fn_assert_grantable(p_organization_id, p_actor, p_permissions);
  IF btrim(COALESCE(p_name, '')) = '' THEN
    RAISE EXCEPTION 'A role name is required' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.roles WHERE organization_id = p_organization_id AND lower(name) = lower(btrim(p_name))) THEN
    RAISE EXCEPTION 'A role with this name already exists' USING ERRCODE = 'PT409';
  END IF;

  INSERT INTO public.roles (organization_id, key, name, description, created_by)
  VALUES (p_organization_id, public.fn_new_role_key(p_organization_id, p_name), btrim(p_name),
          NULLIF(btrim(COALESCE(p_description, '')), ''), p_actor)
  RETURNING * INTO v_role;
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT v_role.id, p_organization_id, k FROM unnest(COALESCE(p_permissions, ARRAY[]::TEXT[])) k
  ON CONFLICT DO NOTHING;
  RETURN NEXT v_role;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- p_name / p_description / p_permissions: NULL leaves the value unchanged.
-- p_permissions replaces the role's whole permission set.
CREATE OR REPLACE FUNCTION public.fn_update_role(
  p_organization_id UUID, p_role_id UUID, p_name TEXT, p_description TEXT, p_permissions TEXT[], p_actor UUID
)
RETURNS SETOF public.roles AS $$
DECLARE
  v_role public.roles;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'roles.manage');
  PERFORM public.fn_assert_in_org('roles', p_role_id, p_organization_id);
  SELECT * INTO v_role FROM public.roles WHERE id = p_role_id FOR UPDATE;
  IF v_role.is_system THEN
    RAISE EXCEPTION 'The built-in % role cannot be edited', v_role.name USING ERRCODE = 'PT409';
  END IF;
  -- Covers both what the role has now and what it will have.
  PERFORM public.fn_assert_grantable(p_organization_id, p_actor,
    public.fn_role_permission_keys(p_role_id) || COALESCE(p_permissions, ARRAY[]::TEXT[]));
  IF p_name IS NOT NULL AND btrim(p_name) = '' THEN
    RAISE EXCEPTION 'A role name is required' USING ERRCODE = 'PT422';
  END IF;
  IF p_name IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.roles WHERE organization_id = p_organization_id AND id <> p_role_id
          AND lower(name) = lower(btrim(p_name))) THEN
    RAISE EXCEPTION 'A role with this name already exists' USING ERRCODE = 'PT409';
  END IF;

  UPDATE public.roles
     SET name = COALESCE(btrim(p_name), name),
         description = CASE WHEN p_description IS NULL THEN description ELSE NULLIF(btrim(p_description), '') END
   WHERE id = p_role_id
  RETURNING * INTO v_role;

  IF p_permissions IS NOT NULL THEN
    DELETE FROM public.role_permissions WHERE role_id = p_role_id AND NOT (permission_key = ANY (p_permissions));
    INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
    SELECT p_role_id, p_organization_id, k FROM unnest(p_permissions) k
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEXT v_role;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- A role can be deleted when no active member and no pending invitation uses it.
-- Removed members who still carry the role lose their (inactive) membership row;
-- an invitation creates a fresh one if they are invited back.
CREATE OR REPLACE FUNCTION public.fn_delete_role(p_organization_id UUID, p_role_id UUID, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  v_role public.roles;
  v_members INTEGER;
  v_invites INTEGER;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'roles.manage');
  PERFORM public.fn_assert_in_org('roles', p_role_id, p_organization_id);
  SELECT * INTO v_role FROM public.roles WHERE id = p_role_id FOR UPDATE;
  IF v_role.is_system THEN
    RAISE EXCEPTION 'The built-in % role cannot be deleted', v_role.name USING ERRCODE = 'PT409';
  END IF;
  PERFORM public.fn_assert_grantable(p_organization_id, p_actor, public.fn_role_permission_keys(p_role_id));

  SELECT count(*) INTO v_members FROM public.memberships
   WHERE organization_id = p_organization_id AND role = v_role.key AND is_active;
  SELECT count(*) INTO v_invites FROM public.organization_invitations
   WHERE organization_id = p_organization_id AND role = v_role.key AND status = 'pending';
  IF v_members > 0 OR v_invites > 0 THEN
    RAISE EXCEPTION 'This role is still assigned to % member(s) and % pending invitation(s); move them to another role first',
      v_members, v_invites USING ERRCODE = 'PT409';
  END IF;

  DELETE FROM public.memberships WHERE organization_id = p_organization_id AND role = v_role.key AND NOT is_active;
  DELETE FROM public.roles WHERE id = p_role_id;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_set_member_role(
  p_organization_id UUID, p_user_id UUID, p_role TEXT, p_actor UUID
)
RETURNS SETOF public.memberships AS $$
DECLARE
  v_m public.memberships;
  v_new_role public.roles;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'members.manage');
  SELECT * INTO v_m FROM public.memberships
   WHERE organization_id = p_organization_id AND user_id = p_user_id AND is_active FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Member not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_user_id = p_actor THEN
    RAISE EXCEPTION 'You cannot change your own role' USING ERRCODE = 'PT409';
  END IF;
  SELECT * INTO v_new_role FROM public.roles WHERE organization_id = p_organization_id AND key = p_role;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown role: %', p_role USING ERRCODE = 'PT422';
  END IF;
  -- The actor must outrank both the member's current role and the new one.
  PERFORM public.fn_assert_grantable(p_organization_id, p_actor,
    public.fn_member_permissions(p_organization_id, p_user_id) || public.fn_role_permission_keys(v_new_role.id));

  UPDATE public.memberships SET role = p_role WHERE id = v_m.id RETURNING * INTO v_m;
  RETURN NEXT v_m;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_deactivate_member(p_organization_id UUID, p_user_id UUID, p_actor UUID)
RETURNS SETOF public.memberships AS $$
DECLARE
  v_m public.memberships;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'members.manage');
  SELECT * INTO v_m FROM public.memberships
   WHERE organization_id = p_organization_id AND user_id = p_user_id AND is_active FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Member not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_user_id = p_actor THEN
    RAISE EXCEPTION 'You cannot remove yourself from the organization' USING ERRCODE = 'PT409';
  END IF;
  PERFORM public.fn_assert_grantable(p_organization_id, p_actor, public.fn_member_permissions(p_organization_id, p_user_id));

  UPDATE public.memberships SET is_active = FALSE WHERE id = v_m.id RETURNING * INTO v_m;
  UPDATE public.user_organization_context SET active_organization_id = NULL
   WHERE user_id = p_user_id AND active_organization_id = p_organization_id;
  RETURN NEXT v_m;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Backend only.
DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.fn_assert_grantable(UUID, UUID, TEXT[])',
    'public.fn_role_permission_keys(UUID)',
    'public.fn_new_role_key(UUID, TEXT)',
    'public.fn_create_role(UUID, TEXT, TEXT, TEXT[], UUID)',
    'public.fn_update_role(UUID, UUID, TEXT, TEXT, TEXT[], UUID)',
    'public.fn_delete_role(UUID, UUID, UUID)',
    'public.fn_set_member_role(UUID, UUID, TEXT, UUID)',
    'public.fn_deactivate_member(UUID, UUID, UUID)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

COMMIT;
