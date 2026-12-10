-- The Get started list ticks "Check your cost codes" and "Set who approves what" once someone who
-- manages the organization opens the page: a company happy with the defaults changes nothing there.
BEGIN;

ALTER TABLE public.organizations ADD COLUMN setup_seen TEXT[] NOT NULL DEFAULT '{}';
COMMENT ON COLUMN public.organizations.setup_seen IS 'Setup pages someone has opened: cost_codes, approvals.';

CREATE OR REPLACE FUNCTION public.fn_mark_setup_seen(p_organization_id UUID, p_step TEXT, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'organization.manage');
  IF p_step IS NULL OR p_step NOT IN ('cost_codes', 'approvals') THEN
    RAISE EXCEPTION 'Unknown setup step' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.organizations SET setup_seen = setup_seen || p_step
   WHERE id = p_organization_id AND NOT p_step = ANY (setup_seen);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_setup_progress(p_organization_id UUID)
RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'hidden', o.setup_hidden_at IS NOT NULL,
    'profile', btrim(COALESCE(o.legal_name, '')) <> '',
    'cost_codes', 'cost_codes' = ANY (o.setup_seen) OR NOT public.fn_cost_codes_are_starter(o.id),
    'approvals', 'approvals' = ANY (o.setup_seen)
                 OR EXISTS (SELECT 1 FROM public.approval_chains WHERE organization_id = o.id AND updated_by IS NOT NULL),
    'vendors', EXISTS (SELECT 1 FROM public.vendors WHERE organization_id = o.id AND deleted_at IS NULL),
    'team', (SELECT count(*) FROM public.memberships WHERE organization_id = o.id AND is_active) > 1
            OR EXISTS (SELECT 1 FROM public.organization_invitations WHERE organization_id = o.id AND status = 'pending'),
    'project', EXISTS (SELECT 1 FROM public.projects WHERE organization_id = o.id AND deleted_at IS NULL))
    FROM public.organizations o WHERE o.id = p_organization_id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_mark_setup_seen(UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_mark_setup_seen(UUID, TEXT, UUID) TO service_role;

COMMIT;
