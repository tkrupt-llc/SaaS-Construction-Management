-- Home, My open items: what is waiting on this person besides approvals and payments (those have their
-- own lists). Bids closing within 7 days on projects they are on, vendor documents expiring within 30
-- days for those who manage vendors, and their own late tasks. Also the names of the projects they can
-- see, so every item on Home can show its project.
BEGIN;

CREATE OR REPLACE FUNCTION public.fn_my_open_items(p_organization_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_today DATE := public.fn_org_today(p_organization_id);
  v_perms TEXT[];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.memberships WHERE organization_id = p_organization_id AND user_id = p_actor AND is_active) THEN
    RAISE EXCEPTION 'Not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  v_perms := public.fn_member_permissions(p_organization_id, p_actor);

  RETURN jsonb_build_object(
    'projects', (SELECT COALESCE(jsonb_object_agg(p.id, p.name), '{}'::jsonb) FROM public.projects p
                  WHERE p.organization_id = p_organization_id AND p.deleted_at IS NULL
                    AND public.fn_user_can_see_project(p_organization_id, p.id, p_actor)),
    'items', (SELECT COALESCE(jsonb_agg(r ORDER BY r ->> 'due'), '[]'::jsonb) FROM (
      -- Bids closing: open packages on projects this person is on, deadline within 7 days or passed.
      SELECT jsonb_build_object('kind', 'bid', 'id', b.id, 'title', b.name, 'project_id', p.id, 'project_name', p.name,
               'due', b.deadline::date,
               'sub', (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = b.id AND i.status = 'submitted')
                      || ' of ' || (SELECT count(*) FROM public.bid_invitations i WHERE i.bid_package_id = b.id)
                      || ' bids in') AS r
        FROM public.bid_packages b JOIN public.projects p ON p.id = b.project_id
       WHERE b.organization_id = p_organization_id AND b.status = 'open' AND p.deleted_at IS NULL
         AND b.deadline::date <= v_today + 7
         AND (b.created_by = p_actor OR EXISTS (SELECT 1 FROM public.project_members m WHERE m.project_id = p.id AND m.user_id = p_actor))
      UNION ALL
      -- Vendor documents expired or expiring within 30 days, for those who manage vendors.
      SELECT jsonb_build_object('kind', 'document', 'id', d.id, 'title', v.company_name, 'vendor_id', v.id,
               'project_id', NULL, 'project_name', NULL, 'due', d.expiration_date,
               'sub', initcap(replace(d.document_type, '_', ' ')) || ' · ' || d.file_name)
        FROM public.vendor_documents d JOIN public.vendors v ON v.id = d.vendor_id
       WHERE d.organization_id = p_organization_id AND 'vendors.manage' = ANY (v_perms)
         AND d.expiration_date IS NOT NULL AND d.expiration_date <= v_today + 30
         AND v.deleted_at IS NULL
         -- Only the newest document of each type: a renewed one replaces the old.
         AND NOT EXISTS (SELECT 1 FROM public.vendor_documents n WHERE n.vendor_id = d.vendor_id
                           AND n.document_type = d.document_type AND n.uploaded_at > d.uploaded_at)
      UNION ALL
      -- This person's own tasks past their end date.
      SELECT jsonb_build_object('kind', 'task', 'id', t.id, 'title', t.name, 'project_id', p.id, 'project_name', p.name,
               'due', t.end_date, 'sub', 'Task past its end date') AS r
        FROM public.tasks t JOIN public.projects p ON p.id = t.project_id
       WHERE t.organization_id = p_organization_id AND t.responsible_user_id = p_actor AND t.deleted_at IS NULL
         AND p.deleted_at IS NULL AND t.end_date < v_today AND t.status NOT IN ('completed', 'cancelled')) q),
    'today', v_today);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_my_open_items(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_my_open_items(UUID, UUID) TO service_role;

COMMIT;
