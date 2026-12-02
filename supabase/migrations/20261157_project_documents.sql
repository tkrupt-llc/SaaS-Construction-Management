-- A Documents area in each project (option B, agreed 2026-12-02): folders one level deep,
-- files with versions. Everyone who sees the project reads; project editors change.
-- Procore's Documents tool has folders, permissions and versions; Buildertrend has
-- folders with viewing permissions per job. Private folders and subfolders wait for pilots.
BEGIN;

CREATE TABLE public.project_folders (
  id              UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID        NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id      UUID        NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  name            TEXT        NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 100),
  sort_order      INTEGER     NOT NULL DEFAULT 0,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE UNIQUE INDEX idx_project_folders_name ON public.project_folders (project_id, lower(btrim(name)));

CREATE TABLE public.project_files (
  id              UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID        NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  project_id      UUID        NOT NULL REFERENCES public.projects(id) ON DELETE RESTRICT,
  folder_id       UUID        NOT NULL REFERENCES public.project_folders(id) ON DELETE RESTRICT,
  name            TEXT        NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200),
  created_by      UUID        NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_project_files_folder ON public.project_files (folder_id);
CREATE INDEX idx_project_files_project ON public.project_files (project_id);

CREATE TABLE public.project_file_versions (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  document_id     UUID         NOT NULL REFERENCES public.project_files(id) ON DELETE CASCADE,
  version         INTEGER      NOT NULL CHECK (version > 0),
  file_name       VARCHAR(255) NOT NULL,
  file_path       TEXT         NOT NULL,
  file_size       BIGINT       NOT NULL CHECK (file_size > 0),
  note            TEXT         CHECK (length(note) <= 500),
  uploaded_by     UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_document_version UNIQUE (document_id, version)
);

ALTER TABLE public.project_folders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_files ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.project_file_versions ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_folders
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_files
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.project_file_versions
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_01_org_same_project_id BEFORE INSERT OR UPDATE OF organization_id, project_id ON public.project_folders
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');
CREATE TRIGGER trg_01_org_same_folder_id BEFORE INSERT OR UPDATE OF organization_id, folder_id ON public.project_files
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('project_folders', 'folder_id');
CREATE TRIGGER trg_01_org_same_document_id BEFORE INSERT OR UPDATE OF organization_id, document_id ON public.project_file_versions
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('project_documents', 'document_id');

DO $$
BEGIN
  IF to_regclass('storage.buckets') IS NOT NULL THEN
    INSERT INTO storage.buckets (id, name, public, file_size_limit) VALUES ('project-documents', 'project-documents', FALSE, 52428800)
    ON CONFLICT (id) DO UPDATE SET public = FALSE, file_size_limit = EXCLUDED.file_size_limit;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- Checks
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_documents_project(p_organization_id UUID, p_project_id UUID, p_actor UUID, p_edit BOOLEAN)
RETURNS VOID AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.projects WHERE id = p_project_id AND organization_id = p_organization_id AND deleted_at IS NULL)
     OR NOT public.fn_user_can_see_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Project not found' USING ERRCODE = 'PT404';
  END IF;
  IF p_edit AND NOT public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor) THEN
    RAISE EXCEPTION 'Only those who manage the project change its documents' USING ERRCODE = 'PT403';
  END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_project_folder_of(p_organization_id UUID, p_project_id UUID, p_folder_id UUID)
RETURNS UUID AS $$
DECLARE
  v_id UUID;
BEGIN
  SELECT id INTO v_id FROM public.project_folders
   WHERE id = p_folder_id AND project_id = p_project_id AND organization_id = p_organization_id;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'Folder not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_project_document_for_edit(
  p_organization_id UUID, p_project_id UUID, p_document_id UUID, p_actor UUID)
RETURNS public.project_files AS $$
DECLARE
  d public.project_files;
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, TRUE);
  SELECT * INTO d FROM public.project_files
   WHERE id = p_document_id AND project_id = p_project_id AND organization_id = p_organization_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Document not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN d;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Reading
-- ---------------------------------------------------------------------------
-- Folders with their documents (latest version). A project with nothing yet gets the starter folders.
CREATE OR REPLACE FUNCTION public.fn_project_documents(p_organization_id UUID, p_project_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, FALSE);
  IF NOT EXISTS (SELECT 1 FROM public.project_folders WHERE project_id = p_project_id) THEN
    INSERT INTO public.project_folders (organization_id, project_id, name, sort_order)
    SELECT p_organization_id, p_project_id, f.name, f.n
      FROM (VALUES ('Drawings', 1), ('Permits', 2), ('Reports', 3), ('Contracts', 4), ('Photos', 5), ('Other', 6)) f(name, n)
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN jsonb_build_object(
    'can_edit', public.fn_user_can_edit_project(p_organization_id, p_project_id, p_actor),
    'folders', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name, 'documents', COALESCE((
               SELECT jsonb_agg(jsonb_build_object(
                        'id', d.id, 'name', d.name, 'version', v.version, 'version_id', v.id, 'file_name', v.file_name,
                        'file_size', v.file_size, 'note', v.note, 'updated_at', v.created_at,
                        'updated_by', COALESCE(NULLIF(u.full_name, ''), u.email))
                        ORDER BY lower(d.name))
                 FROM public.project_files d
                 JOIN LATERAL (SELECT * FROM public.project_file_versions x WHERE x.document_id = d.id
                                ORDER BY x.version DESC LIMIT 1) v ON TRUE
                 LEFT JOIN public.users u ON u.id = v.uploaded_by
                WHERE d.folder_id = f.id), '[]'::jsonb))
             ORDER BY f.sort_order, lower(f.name))
        FROM public.project_folders f WHERE f.project_id = p_project_id), '[]'::jsonb));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_project_document_versions(
  p_organization_id UUID, p_project_id UUID, p_document_id UUID, p_actor UUID)
RETURNS JSONB AS $$
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, FALSE);
  IF NOT EXISTS (SELECT 1 FROM public.project_files WHERE id = p_document_id AND project_id = p_project_id
                    AND organization_id = p_organization_id) THEN
    RAISE EXCEPTION 'Document not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object('id', v.id, 'version', v.version, 'file_name', v.file_name,
                                        'file_size', v.file_size, 'note', v.note, 'created_at', v.created_at,
                                        'uploaded_by', COALESCE(NULLIF(u.full_name, ''), u.email)) ORDER BY v.version DESC)
      FROM public.project_file_versions v LEFT JOIN public.users u ON u.id = v.uploaded_by
     WHERE v.document_id = p_document_id), '[]'::jsonb);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The stored file of a version, for a download link.
CREATE OR REPLACE FUNCTION public.fn_project_document_file(
  p_organization_id UUID, p_project_id UUID, p_document_id UUID, p_version_id UUID, p_actor UUID)
RETURNS JSONB AS $$
DECLARE
  v_file JSONB;
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, FALSE);
  SELECT jsonb_build_object('file_path', v.file_path, 'file_name', v.file_name) INTO v_file
    FROM public.project_file_versions v JOIN public.project_files d ON d.id = v.document_id
   WHERE v.id = p_version_id AND d.id = p_document_id AND d.project_id = p_project_id AND d.organization_id = p_organization_id;
  IF v_file IS NULL THEN
    RAISE EXCEPTION 'File not found' USING ERRCODE = 'PT404';
  END IF;
  RETURN v_file;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- Changing
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_save_project_folder(
  p_organization_id UUID, p_project_id UUID, p_folder_id UUID, p_name TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id   UUID := p_folder_id;
  v_name TEXT := NULLIF(btrim(p_name), '');
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, TRUE);
  IF v_name IS NULL OR length(v_name) > 100 THEN
    RAISE EXCEPTION 'Give the folder a name (up to 100 characters)' USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.project_folders WHERE project_id = p_project_id AND lower(btrim(name)) = lower(v_name)
                AND id IS DISTINCT FROM p_folder_id) THEN
    RAISE EXCEPTION 'A folder already has that name' USING ERRCODE = 'PT409';
  END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.project_folders (organization_id, project_id, name, sort_order)
    VALUES (p_organization_id, p_project_id, v_name,
            COALESCE((SELECT max(sort_order) FROM public.project_folders WHERE project_id = p_project_id), 0) + 1)
    RETURNING id INTO v_id;
  ELSE
    PERFORM public.fn_project_folder_of(p_organization_id, p_project_id, p_folder_id);
    UPDATE public.project_folders SET name = v_name WHERE id = v_id;
  END IF;
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_delete_project_folder(
  p_organization_id UUID, p_project_id UUID, p_folder_id UUID, p_actor UUID)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, TRUE);
  PERFORM public.fn_project_folder_of(p_organization_id, p_project_id, p_folder_id);
  IF EXISTS (SELECT 1 FROM public.project_files WHERE folder_id = p_folder_id) THEN
    RAISE EXCEPTION 'Move or delete the folder''s documents first' USING ERRCODE = 'PT409';
  END IF;
  DELETE FROM public.project_folders WHERE id = p_folder_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- A new document with its first version.
CREATE OR REPLACE FUNCTION public.fn_add_project_document(
  p_organization_id UUID, p_project_id UUID, p_folder_id UUID, p_name TEXT, p_file_name TEXT, p_file_path TEXT,
  p_file_size BIGINT, p_note TEXT, p_actor UUID)
RETURNS UUID AS $$
DECLARE
  v_id   UUID;
  v_name TEXT := NULLIF(btrim(p_name), '');
BEGIN
  PERFORM public.fn_documents_project(p_organization_id, p_project_id, p_actor, TRUE);
  PERFORM public.fn_project_folder_of(p_organization_id, p_project_id, p_folder_id);
  IF v_name IS NULL OR length(v_name) > 200 THEN
    RAISE EXCEPTION 'Give the document a name (up to 200 characters)' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.project_files (organization_id, project_id, folder_id, name, created_by)
  VALUES (p_organization_id, p_project_id, p_folder_id, v_name, p_actor) RETURNING id INTO v_id;
  INSERT INTO public.project_file_versions (organization_id, document_id, version, file_name, file_path, file_size, note, uploaded_by)
  VALUES (p_organization_id, v_id, 1, p_file_name, p_file_path, p_file_size, NULLIF(btrim(p_note), ''), p_actor);
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'document.added', 'project_document', v_id,
          jsonb_build_object('project_id', p_project_id, 'name', v_name, 'file_name', p_file_name));
  RETURN v_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_add_project_document_version(
  p_organization_id UUID, p_project_id UUID, p_document_id UUID, p_file_name TEXT, p_file_path TEXT,
  p_file_size BIGINT, p_note TEXT, p_actor UUID)
RETURNS INTEGER AS $$
DECLARE
  d     public.project_files := public.fn_project_document_for_edit(p_organization_id, p_project_id, p_document_id, p_actor);
  v_ver INTEGER;
BEGIN
  SELECT COALESCE(max(version), 0) + 1 INTO v_ver FROM public.project_file_versions WHERE document_id = d.id;
  IF v_ver > 200 THEN
    RAISE EXCEPTION 'A document can have 200 versions' USING ERRCODE = 'PT422';
  END IF;
  INSERT INTO public.project_file_versions (organization_id, document_id, version, file_name, file_path, file_size, note, uploaded_by)
  VALUES (p_organization_id, d.id, v_ver, p_file_name, p_file_path, p_file_size, NULLIF(btrim(p_note), ''), p_actor);
  UPDATE public.project_files SET updated_at = now() WHERE id = d.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'document.version_added', 'project_document', d.id,
          jsonb_build_object('project_id', p_project_id, 'version', v_ver, 'file_name', p_file_name));
  RETURN v_ver;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Rename and/or move. Only the fields sent change.
CREATE OR REPLACE FUNCTION public.fn_update_project_document(
  p_organization_id UUID, p_project_id UUID, p_document_id UUID, p_data JSONB, p_actor UUID)
RETURNS VOID AS $$
DECLARE
  d public.project_files := public.fn_project_document_for_edit(p_organization_id, p_project_id, p_document_id, p_actor);
BEGIN
  IF p_data ? 'name' AND (NULLIF(btrim(p_data ->> 'name'), '') IS NULL OR length(btrim(p_data ->> 'name')) > 200) THEN
    RAISE EXCEPTION 'Give the document a name (up to 200 characters)' USING ERRCODE = 'PT422';
  END IF;
  IF p_data ? 'folder_id' THEN
    PERFORM public.fn_project_folder_of(p_organization_id, p_project_id, (p_data ->> 'folder_id')::uuid);
  END IF;
  UPDATE public.project_files
     SET name = CASE WHEN p_data ? 'name' THEN btrim(p_data ->> 'name') ELSE name END,
         folder_id = CASE WHEN p_data ? 'folder_id' THEN (p_data ->> 'folder_id')::uuid ELSE folder_id END,
         updated_at = now()
   WHERE id = d.id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

-- Deletes the document and all its versions; returns the stored files to remove.
CREATE OR REPLACE FUNCTION public.fn_delete_project_document(
  p_organization_id UUID, p_project_id UUID, p_document_id UUID, p_actor UUID)
RETURNS TEXT[] AS $$
DECLARE
  d       public.project_files := public.fn_project_document_for_edit(p_organization_id, p_project_id, p_document_id, p_actor);
  v_paths TEXT[];
BEGIN
  SELECT array_agg(file_path) INTO v_paths FROM public.project_file_versions WHERE document_id = d.id;
  DELETE FROM public.project_files WHERE id = d.id;
  INSERT INTO public.audit_log (organization_id, actor_user_id, action, entity_type, entity_id, details)
  VALUES (p_organization_id, p_actor, 'document.deleted', 'project_document', d.id,
          jsonb_build_object('project_id', p_project_id, 'name', d.name, 'versions', COALESCE(array_length(v_paths, 1), 0)));
  RETURN COALESCE(v_paths, ARRAY[]::TEXT[]);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION public.fn_documents_project(UUID, UUID, UUID, BOOLEAN), public.fn_project_folder_of(UUID, UUID, UUID),
  public.fn_project_document_for_edit(UUID, UUID, UUID, UUID), public.fn_project_documents(UUID, UUID, UUID),
  public.fn_project_document_versions(UUID, UUID, UUID, UUID), public.fn_project_document_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_save_project_folder(UUID, UUID, UUID, TEXT, UUID), public.fn_delete_project_folder(UUID, UUID, UUID, UUID),
  public.fn_add_project_document(UUID, UUID, UUID, TEXT, TEXT, TEXT, BIGINT, TEXT, UUID),
  public.fn_add_project_document_version(UUID, UUID, UUID, TEXT, TEXT, BIGINT, TEXT, UUID),
  public.fn_update_project_document(UUID, UUID, UUID, JSONB, UUID), public.fn_delete_project_document(UUID, UUID, UUID, UUID)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.fn_documents_project(UUID, UUID, UUID, BOOLEAN),
  public.fn_project_documents(UUID, UUID, UUID),
  public.fn_project_document_versions(UUID, UUID, UUID, UUID), public.fn_project_document_file(UUID, UUID, UUID, UUID, UUID),
  public.fn_save_project_folder(UUID, UUID, UUID, TEXT, UUID), public.fn_delete_project_folder(UUID, UUID, UUID, UUID),
  public.fn_add_project_document(UUID, UUID, UUID, TEXT, TEXT, TEXT, BIGINT, TEXT, UUID),
  public.fn_add_project_document_version(UUID, UUID, UUID, TEXT, TEXT, BIGINT, TEXT, UUID),
  public.fn_update_project_document(UUID, UUID, UUID, JSONB, UUID), public.fn_delete_project_document(UUID, UUID, UUID, UUID)
  TO service_role;

COMMIT;
