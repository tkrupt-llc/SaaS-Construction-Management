BEGIN;

-- Faster requests. The backend now verifies access tokens locally (ES256 public
-- keys) instead of asking Supabase Auth on every request, and resolves the
-- caller's organization context in one call instead of five. Signing out must
-- still end access at once, so both functions check that the token's session
-- still exists in auth.sessions (sign-out deletes it).

-- The session behind a token is still active.
CREATE OR REPLACE FUNCTION public.fn_session_alive(p_user_id UUID, p_session_id UUID)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (
    SELECT 1 FROM auth.sessions s
     WHERE s.id = p_session_id AND s.user_id = p_user_id
       AND (s.not_after IS NULL OR s.not_after > now()));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Everything an organization-scoped request needs, in one round trip.
-- status: 'ok', 'session_revoked', 'user_inactive', 'no_membership',
-- 'choose_organization', or a sign-in policy status from fn_session_status
-- ('mfa_required', 'session_expired'). organization_id is set once one is chosen;
-- role and permissions only when status is 'ok'.
CREATE OR REPLACE FUNCTION public.fn_request_context(
  p_user_id UUID, p_session_id UUID, p_aal TEXT, p_signed_in_at TIMESTAMPTZ
)
RETURNS TABLE (status TEXT, organization_id UUID, role TEXT, permissions TEXT[]) AS $$
#variable_conflict use_column
DECLARE
  v_orgs   UUID[];
  v_active UUID;
  v_org    UUID;
  v_status TEXT;
BEGIN
  IF NOT public.fn_session_alive(p_user_id, p_session_id) THEN
    RETURN QUERY SELECT 'session_revoked'::text, NULL::uuid, NULL::text, NULL::text[];
    RETURN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.users u
                  WHERE u.id = p_user_id AND u.is_active AND u.deleted_at IS NULL) THEN
    RETURN QUERY SELECT 'user_inactive'::text, NULL::uuid, NULL::text, NULL::text[];
    RETURN;
  END IF;

  SELECT array_agg(m.organization_id ORDER BY m.organization_id) INTO v_orgs
    FROM public.memberships m
    JOIN public.organizations o ON o.id = m.organization_id AND o.status = 'active' AND o.deleted_at IS NULL
   WHERE m.user_id = p_user_id AND m.is_active;
  IF v_orgs IS NULL THEN
    RETURN QUERY SELECT 'no_membership'::text, NULL::uuid, NULL::text, NULL::text[];
    RETURN;
  END IF;

  SELECT c.active_organization_id INTO v_active
    FROM public.user_organization_context c WHERE c.user_id = p_user_id;
  IF v_active = ANY (v_orgs) THEN
    v_org := v_active;
  ELSIF cardinality(v_orgs) > 1 THEN
    RETURN QUERY SELECT 'choose_organization'::text, NULL::uuid, NULL::text, NULL::text[];
    RETURN;
  ELSE
    v_org := v_orgs[1];
  END IF;

  v_status := public.fn_session_status(v_org, p_aal, p_signed_in_at);
  IF v_status <> 'ok' THEN
    RETURN QUERY SELECT v_status, v_org, NULL::text, NULL::text[];
    RETURN;
  END IF;

  RETURN QUERY
  SELECT 'ok'::text, v_org, m.role::text, public.fn_member_permissions(v_org, p_user_id)
    FROM public.memberships m
   WHERE m.organization_id = v_org AND m.user_id = p_user_id AND m.is_active;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_session_alive(UUID, UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.fn_request_context(UUID, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_session_alive(UUID, UUID),
  public.fn_request_context(UUID, UUID, TEXT, TIMESTAMPTZ) TO service_role;

COMMIT;
