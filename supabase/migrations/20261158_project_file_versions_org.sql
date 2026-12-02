-- 20261157 checked a version's organization against the old, unused project_documents
-- table; versions belong to project_files.
BEGIN;
DROP TRIGGER trg_01_org_same_document_id ON public.project_file_versions;
CREATE TRIGGER trg_01_org_same_document_id BEFORE INSERT OR UPDATE OF organization_id, document_id ON public.project_file_versions
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('project_files', 'document_id');
COMMIT;
