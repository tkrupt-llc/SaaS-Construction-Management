-- Task 8.10, option A: contract templates as files. The company keeps its own subcontract
-- and purchase order documents (Word or PDF) on the Templates page; a contract offers the
-- templates of its type to download, fill in and sign outside the app.
BEGIN;

INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('templates.manage', 'Templates', 'Manage templates', 'Add and remove the company''s templates, such as contract documents.', 130);
INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
SELECT r.id, r.organization_id, 'templates.manage' FROM public.roles r WHERE r.key IN ('admin', 'procurement_manager')
ON CONFLICT DO NOTHING;

CREATE TABLE public.contract_templates (
  id              UUID         PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id UUID         NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  contract_type   TEXT         NOT NULL CHECK (contract_type IN ('subcontract', 'purchase_order')),
  name            TEXT         NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200),
  file_name       VARCHAR(255) NOT NULL,
  file_path       TEXT         NOT NULL,
  file_size       BIGINT       NOT NULL CHECK (file_size > 0),
  uploaded_by     UUID         NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at      TIMESTAMPTZ  NOT NULL DEFAULT NOW()
);
CREATE INDEX idx_contract_templates_org ON public.contract_templates (organization_id, contract_type);
CREATE UNIQUE INDEX idx_contract_templates_name ON public.contract_templates (organization_id, contract_type, lower(btrim(name)));
ALTER TABLE public.contract_templates ENABLE ROW LEVEL SECURITY;
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.contract_templates
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
COMMENT ON TABLE public.contract_templates IS 'The company''s own contract documents by type (Word or PDF). Read and changed through the API.';

-- 20261140's function plus Manage templates for the Procurement Manager.
CREATE OR REPLACE FUNCTION public.fn_seed_starter_roles(p_organization_id UUID)
RETURNS VOID AS $$
  WITH starter(key, name, description, sort_order) AS (
    VALUES ('executive', 'Executive', 'Oversees every project; read-only by default.', 1),
           ('development_manager', 'Development Manager', 'Starts and develops projects.', 2),
           ('procurement_manager', 'Procurement Manager', 'Runs bidding and vendor selection.', 3),
           ('cost_controller', 'Cost Controller/QS', 'Owns the cost structure and cost control.', 4),
           ('finance_manager', 'Finance Manager', 'Reviews invoices and payments.', 5),
           ('site_engineer', 'Site Engineer', 'Works on the projects they are assigned to.', 6),
           ('auditor', 'Auditor', 'Read-only access, including audit history.', 7)
  ), grants(role_key, permission_key) AS (
    VALUES ('executive', 'members.view'), ('executive', 'projects.view_all'), ('executive', 'audit.view'),
           ('development_manager', 'members.view'), ('development_manager', 'projects.view_all'),
           ('development_manager', 'projects.create'),
           ('procurement_manager', 'members.view'), ('procurement_manager', 'projects.view_all'),
           ('procurement_manager', 'vendors.manage'), ('procurement_manager', 'templates.manage'),
           ('cost_controller', 'members.view'), ('cost_controller', 'projects.view_all'),
           ('cost_controller', 'cost_codes.manage'),
           ('finance_manager', 'members.view'), ('finance_manager', 'projects.view_all'),
           ('finance_manager', 'cost_codes.manage'),
           ('site_engineer', 'members.view'),
           ('auditor', 'members.view'), ('auditor', 'projects.view_all'), ('auditor', 'audit.view')
  ), added AS (
    INSERT INTO public.roles (organization_id, key, name, description, is_system)
    SELECT p_organization_id, s.key, s.name, s.description, FALSE
      FROM starter s
     WHERE NOT EXISTS (SELECT 1 FROM public.roles r
                        WHERE r.organization_id = p_organization_id
                          AND (r.key = s.key OR lower(r.name) = lower(s.name)))
     ORDER BY s.sort_order
    RETURNING id, organization_id, key
  )
  INSERT INTO public.role_permissions (role_id, organization_id, permission_key)
  SELECT a.id, a.organization_id, g.permission_key
    FROM added a JOIN grants g ON g.role_key = a.key
    JOIN public.permissions p ON p.key = g.permission_key
  ON CONFLICT DO NOTHING;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp;

COMMIT;
