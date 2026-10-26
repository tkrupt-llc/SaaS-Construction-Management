BEGIN;

-- Phase 2 (Task 2.4): each organization's sign-in policy.
--
--   require_mfa         members must have passed an authenticator-app check (AAL2)
--   session_max_hours   a sign-in lasts at most this many hours; NULL = no limit
--
-- Kept in organization_settings until the Phase 3 settings registry, so changes
-- are recorded in organization_settings_history by the existing trigger.
--
-- One function, fn_session_status, decides; it is enforced in two places:
--   * the backend, on every organization-scoped request, with the assurance level
--     and sign-in time taken from the verified access token
--   * RLS: the membership helpers behind every tenant read policy (and the
--     storage policy) only count an organization whose policy the caller's
--     current token satisfies, so direct reads are refused as well

ALTER TABLE public.organization_settings
  ADD COLUMN require_mfa       BOOLEAN NOT NULL DEFAULT FALSE,
  ADD COLUMN session_max_hours INTEGER CHECK (session_max_hours BETWEEN 1 AND 720);

COMMENT ON COLUMN public.organization_settings.require_mfa IS 'TRUE = members must sign in with an authenticator app (session at AAL2) to use this organization.';
COMMENT ON COLUMN public.organization_settings.session_max_hours IS 'Hours a sign-in lasts before the member must sign in again (1 to 720). NULL = no organization limit.';

-- 'ok', 'mfa_required' or 'session_expired'. p_signed_in_at is when the session
-- began (the earliest authentication in the token's amr claim).
CREATE OR REPLACE FUNCTION public.fn_session_status(p_organization_id UUID, p_aal TEXT, p_signed_in_at TIMESTAMPTZ)
RETURNS TEXT AS $$
  SELECT COALESCE((
    SELECT CASE
             WHEN s.session_max_hours IS NOT NULL
                  AND (p_signed_in_at IS NULL OR p_signed_in_at + make_interval(hours => s.session_max_hours) <= now())
               THEN 'session_expired'
             WHEN s.require_mfa AND p_aal IS DISTINCT FROM 'aal2'
               THEN 'mfa_required'
             ELSE 'ok'
           END
      FROM public.organization_settings s
     WHERE s.organization_id = p_organization_id), 'ok');
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- When the caller's session began, from the access token's amr claim
-- ([{"method":"password","timestamp":...}, {"method":"totp",...}]).
CREATE OR REPLACE FUNCTION public.fn_jwt_signed_in_at()
RETURNS TIMESTAMPTZ AS $$
  SELECT to_timestamp(min((a ->> 'timestamp')::double precision))
    FROM jsonb_array_elements(
           CASE WHEN jsonb_typeof(auth.jwt() -> 'amr') = 'array' THEN auth.jwt() -> 'amr' ELSE '[]'::jsonb END) a
   WHERE jsonb_typeof(a) = 'object' AND jsonb_typeof(a -> 'timestamp') = 'number';
$$ LANGUAGE sql STABLE SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_session_allows(p_organization_id UUID)
RETURNS BOOLEAN AS $$
  SELECT public.fn_session_status(p_organization_id, auth.jwt() ->> 'aal', public.fn_jwt_signed_in_at()) = 'ok';
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The RLS membership helpers, unchanged except for the sign-in policy check.
CREATE OR REPLACE FUNCTION public.fn_user_org_ids()
RETURNS SETOF UUID AS $$
  SELECT m.organization_id
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id
    JOIN public.users u         ON u.id = m.user_id
   WHERE m.user_id = auth.uid()
     AND u.is_active = TRUE
     AND u.deleted_at IS NULL
     AND m.is_active = TRUE
     AND o.deleted_at IS NULL
     AND o.status = 'active'
     AND public.fn_session_allows(m.organization_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_user_org_ids_with(p_permission TEXT)
RETURNS SETOF UUID AS $$
  SELECT m.organization_id
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
    JOIN public.users u ON u.id = m.user_id AND u.is_active AND u.deleted_at IS NULL
    JOIN public.roles r ON r.organization_id = m.organization_id AND r.key = m.role
    JOIN public.role_permissions rp ON rp.role_id = r.id AND rp.permission_key = p_permission
   WHERE m.user_id = auth.uid() AND m.is_active
     AND public.fn_session_allows(m.organization_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_coworker_user_ids()
RETURNS SETOF UUID AS $$
  SELECT DISTINCT m2.user_id
    FROM public.memberships m1
    JOIN public.users u1       ON u1.id = m1.user_id
    JOIN public.memberships m2 ON m2.organization_id = m1.organization_id
   WHERE m1.user_id = auth.uid()
     AND u1.is_active = TRUE
     AND u1.deleted_at IS NULL
     AND m1.is_active = TRUE
     AND public.fn_session_allows(m1.organization_id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Setting the policy. Requiring MFA needs the actor's own session at AAL2, so an
-- administrator cannot lock everyone out, themselves included, by mistake.
CREATE OR REPLACE FUNCTION public.fn_set_security_policy(
  p_organization_id UUID, p_require_mfa BOOLEAN, p_session_max_hours INTEGER, p_actor UUID, p_actor_aal TEXT
)
RETURNS SETOF public.organization_settings AS $$
DECLARE
  v_row public.organization_settings;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'security.manage');
  IF p_require_mfa IS NULL THEN
    RAISE EXCEPTION 'Say whether two-factor authentication is required' USING ERRCODE = 'PT422';
  END IF;
  IF p_session_max_hours IS NOT NULL AND p_session_max_hours NOT BETWEEN 1 AND 720 THEN
    RAISE EXCEPTION 'A session can last 1 to 720 hours (30 days)' USING ERRCODE = 'PT422';
  END IF;
  IF p_require_mfa AND p_actor_aal IS DISTINCT FROM 'aal2' THEN
    RAISE EXCEPTION 'Set up two-factor authentication on your own account and sign in with it before requiring it for everyone'
      USING ERRCODE = 'PT409';
  END IF;

  UPDATE public.organization_settings
     SET require_mfa = p_require_mfa, session_max_hours = p_session_max_hours, updated_by = p_actor
   WHERE organization_id = p_organization_id
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Which active members have a verified authenticator. Reads auth.mfa_factors,
-- hence SECURITY DEFINER.
CREATE OR REPLACE FUNCTION public.fn_member_mfa_status(p_organization_id UUID, p_actor UUID)
RETURNS TABLE (member_user_id UUID, mfa_enabled BOOLEAN) AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'security.manage');
  RETURN QUERY
  SELECT m.user_id,
         EXISTS (SELECT 1 FROM auth.mfa_factors f WHERE f.user_id = m.user_id AND f.status = 'verified')
    FROM public.memberships m
   WHERE m.organization_id = p_organization_id AND m.is_active;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Checks before the backend removes a member's authenticators (a lost phone).
-- Factors belong to the account, not the organization, so an organization may
-- only reset someone who belongs to no other organization.
CREATE OR REPLACE FUNCTION public.fn_assert_can_reset_mfa(p_organization_id UUID, p_user_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'security.manage');
  IF NOT EXISTS (SELECT 1 FROM public.memberships
                  WHERE organization_id = p_organization_id AND user_id = p_user_id AND is_active) THEN
    RAISE EXCEPTION 'Member not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_user_id = p_actor THEN
    RAISE EXCEPTION 'Manage your own two-factor authentication from your security settings' USING ERRCODE = 'PT409';
  END IF;
  PERFORM public.fn_assert_grantable(p_organization_id, p_actor, public.fn_member_permissions(p_organization_id, p_user_id));
  IF EXISTS (SELECT 1 FROM public.memberships
              WHERE user_id = p_user_id AND organization_id <> p_organization_id AND is_active) THEN
    RAISE EXCEPTION 'This person also belongs to another organization, so only platform support can reset their two-factor authentication'
      USING ERRCODE = 'PT409';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SET search_path = public, pg_temp;

-- fn_user_org_ids, fn_user_org_ids_with and fn_coworker_user_ids keep their grants
-- (CREATE OR REPLACE does not change privileges). The rest are backend only: the
-- helpers are SECURITY DEFINER, so they call fn_session_allows as its owner, and
-- auth.jwt() still reads the signed-in caller's token.
DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.fn_session_status(UUID, TEXT, TIMESTAMPTZ)',
    'public.fn_jwt_signed_in_at()',
    'public.fn_session_allows(UUID)',
    'public.fn_set_security_policy(UUID, BOOLEAN, INTEGER, UUID, TEXT)',
    'public.fn_member_mfa_status(UUID, UUID)',
    'public.fn_assert_can_reset_mfa(UUID, UUID, UUID)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

COMMIT;
