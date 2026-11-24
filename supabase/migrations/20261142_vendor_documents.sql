-- Task 8.3, simplified: files on a vendor. A W-9 can hold a Social Security number, so
-- only Manage vendors reads them: the table policy is narrowed, and the files sit in a
-- private bucket with no client policy (the API hands out short-lived links).
BEGIN;

ALTER TABLE public.vendor_documents DROP CONSTRAINT vendor_documents_document_type_check;
ALTER TABLE public.vendor_documents ADD CONSTRAINT vendor_documents_document_type_check
  CHECK (document_type IN ('w9', 'insurance_certificate', 'license', 'other'));
COMMENT ON TABLE public.vendor_documents IS 'Files on a vendor. Read only by Manage vendors. License and insurance dates are on the vendor.';

DROP POLICY org_read ON public.vendor_documents;
CREATE POLICY manage_read ON public.vendor_documents FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('vendors.manage')));

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    VALUES ('vendor-documents', 'vendor-documents', FALSE, 10485760, ARRAY['application/pdf', 'image/png', 'image/jpeg'])
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit,
                                   allowed_mime_types = EXCLUDED.allowed_mime_types;
  END IF;
END $$;

CREATE OR REPLACE FUNCTION public.fn_add_vendor_document(
  p_organization_id UUID, p_vendor_id UUID, p_type TEXT, p_file_name TEXT, p_file_path TEXT, p_file_size BIGINT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id UUID;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'vendors.manage');
  IF NOT EXISTS (SELECT 1 FROM public.vendors WHERE id = p_vendor_id AND organization_id = p_organization_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Vendor not found' USING ERRCODE = 'PT404';
  END IF;
  INSERT INTO public.vendor_documents (organization_id, vendor_id, document_type, file_name, file_path, file_size, uploaded_by)
  VALUES (p_organization_id, p_vendor_id, p_type, p_file_name, p_file_path, p_file_size, p_actor)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Returns the path of the file to remove from storage.
CREATE OR REPLACE FUNCTION public.fn_delete_vendor_document(
  p_organization_id UUID, p_vendor_id UUID, p_document_id UUID, p_actor UUID)
RETURNS TEXT AS $$
DECLARE
  v_path TEXT;
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'vendors.manage');
  DELETE FROM public.vendor_documents
   WHERE id = p_document_id AND vendor_id = p_vendor_id AND organization_id = p_organization_id
  RETURNING file_path INTO v_path;
  IF v_path IS NULL THEN
    RAISE EXCEPTION 'Document not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_path;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_add_vendor_document(UUID, UUID, TEXT, TEXT, TEXT, BIGINT, UUID),
                       public.fn_delete_vendor_document(UUID, UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_add_vendor_document(UUID, UUID, TEXT, TEXT, TEXT, BIGINT, UUID),
                          public.fn_delete_vendor_document(UUID, UUID, UUID, UUID) TO service_role;

COMMIT;
