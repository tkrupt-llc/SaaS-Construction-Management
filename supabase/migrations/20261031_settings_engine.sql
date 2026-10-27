BEGIN;

-- Phase 3 (Tasks 3.1, 3.2): layered settings and the settings registry.
--
--   setting_definitions    the registry: every setting declared once, with its
--                          type, default (the platform layer), validation, the
--                          levels it may be set at and the permission to edit it
--   plan_setting_values    the plan layer (platform-managed)
--   setting_values         organization, project and contract values
--   setting_value_history  every change, append-only
--
-- fn_resolve_setting is the only place the layers are combined: the most
-- specific value wins (contract, project, organization, plan, platform). A
-- stored JSON null is a value ("no limit") and wins like any other.
--
-- Settings move here as their modules are built; older organization_settings
-- columns stay until their module is rebuilt. The sign-in policy moves now.

CREATE TABLE public.setting_definitions (
  key              VARCHAR(80)   PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$'),
  module           VARCHAR(40)   NOT NULL,
  label            VARCHAR(100)  NOT NULL,
  description      VARCHAR(300)  NOT NULL,
  value_type       VARCHAR(10)   NOT NULL CHECK (value_type IN ('boolean', 'integer', 'number', 'text', 'choice')),
  default_value    JSONB         NOT NULL,
  nullable         BOOLEAN       NOT NULL DEFAULT FALSE,
  min_value        NUMERIC,
  max_value        NUMERIC,
  -- 'choice': the allowed values. 'integer' / 'number': suggested values for a
  -- picker. Either way [{"value": ..., "label": "..."}].
  choices          JSONB         CHECK (choices IS NULL OR jsonb_typeof(choices) = 'array'),
  allowed_levels   TEXT[]        NOT NULL DEFAULT ARRAY['organization']
                                 CHECK (cardinality(allowed_levels) > 0
                                        AND allowed_levels <@ ARRAY['organization', 'project', 'contract']),
  edit_permission  VARCHAR(60)   NOT NULL REFERENCES public.permissions(key),
  -- Copied into the contract's snapshot when it is signed (Task 3.4).
  snapshot_at_signing BOOLEAN    NOT NULL DEFAULT FALSE,
  sort_order       SMALLINT      NOT NULL DEFAULT 0
);
COMMENT ON TABLE public.setting_definitions IS 'The settings registry. A module adds its settings here; screens and the resolver need no other change. default_value is the platform layer.';

-- NULL when the value fits the definition, else what is wrong with it.
CREATE OR REPLACE FUNCTION public.fn_setting_value_error(p_key TEXT, p_value JSONB)
RETURNS TEXT AS $$
DECLARE
  d public.setting_definitions;
  n NUMERIC;
BEGIN
  SELECT * INTO d FROM public.setting_definitions WHERE key = p_key;
  IF NOT FOUND THEN
    RETURN 'Unknown setting';
  END IF;
  IF p_value IS NULL OR p_value = 'null'::jsonb THEN
    RETURN CASE WHEN d.nullable THEN NULL ELSE d.label || ' needs a value' END;
  END IF;
  CASE d.value_type
    WHEN 'boolean' THEN
      IF jsonb_typeof(p_value) <> 'boolean' THEN RETURN d.label || ' must be on or off'; END IF;
    WHEN 'integer', 'number' THEN
      IF jsonb_typeof(p_value) <> 'number' THEN RETURN d.label || ' must be a number'; END IF;
      n := (p_value #>> '{}')::numeric;
      IF d.value_type = 'integer' AND n <> trunc(n) THEN RETURN d.label || ' must be a whole number'; END IF;
      IF d.min_value IS NOT NULL AND n < d.min_value THEN RETURN d.label || ' must be at least ' || d.min_value; END IF;
      IF d.max_value IS NOT NULL AND n > d.max_value THEN RETURN d.label || ' must be at most ' || d.max_value; END IF;
    WHEN 'text' THEN
      IF jsonb_typeof(p_value) <> 'string' THEN RETURN d.label || ' must be text'; END IF;
      IF length(p_value #>> '{}') > 500 THEN RETURN d.label || ' is too long'; END IF;
    WHEN 'choice' THEN
      IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d.choices) c WHERE c -> 'value' = p_value) THEN
        RETURN d.label || ' must be one of the listed options';
      END IF;
  END CASE;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE SET search_path = public, pg_temp;

-- Defaults must satisfy their own definition.
CREATE OR REPLACE FUNCTION public.fn_setting_definitions_check()
RETURNS TRIGGER AS $$
DECLARE
  v_error TEXT;
BEGIN
  IF NEW.value_type = 'choice' AND (NEW.choices IS NULL OR jsonb_array_length(NEW.choices) = 0) THEN
    RAISE EXCEPTION 'A choice setting needs choices' USING ERRCODE = 'PT422';
  END IF;
  IF NOT NEW.nullable AND NEW.default_value = 'null'::jsonb THEN
    RAISE EXCEPTION 'Setting % needs a default', NEW.key USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
CREATE TRIGGER trg_01_setting_definitions_check
  BEFORE INSERT OR UPDATE ON public.setting_definitions
  FOR EACH ROW EXECUTE FUNCTION public.fn_setting_definitions_check();

CREATE TABLE public.plan_setting_values (
  plan_id      UUID         NOT NULL REFERENCES public.plans(id) ON DELETE CASCADE,
  setting_key  VARCHAR(80)  NOT NULL REFERENCES public.setting_definitions(key) ON DELETE CASCADE,
  value        JSONB        NOT NULL,
  PRIMARY KEY (plan_id, setting_key)
);
COMMENT ON TABLE public.plan_setting_values IS 'The plan layer: a plan''s value for a setting, used when the organization sets none. Platform-managed.';

CREATE TABLE public.setting_values (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  setting_key      VARCHAR(80)   NOT NULL REFERENCES public.setting_definitions(key) ON DELETE CASCADE,
  level            VARCHAR(12)   NOT NULL CHECK (level IN ('organization', 'project', 'contract')),
  project_id       UUID          REFERENCES public.projects(id) ON DELETE CASCADE,
  contract_id      UUID          REFERENCES public.contracts(id) ON DELETE CASCADE,
  value            JSONB         NOT NULL,
  updated_by       UUID          REFERENCES public.users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT chk_setting_values_scope CHECK (
       (level = 'organization' AND project_id IS NULL AND contract_id IS NULL)
    OR (level = 'project'      AND project_id IS NOT NULL AND contract_id IS NULL)
    OR (level = 'contract'     AND contract_id IS NOT NULL AND project_id IS NULL))
);
CREATE UNIQUE INDEX uq_setting_values_scope ON public.setting_values
  (organization_id, setting_key, level, (COALESCE(project_id, contract_id, '00000000-0000-0000-0000-000000000000'::uuid)));
CREATE INDEX idx_setting_values_project ON public.setting_values (project_id) WHERE project_id IS NOT NULL;
CREATE INDEX idx_setting_values_contract ON public.setting_values (contract_id) WHERE contract_id IS NOT NULL;
COMMENT ON TABLE public.setting_values IS 'A setting set for an organization, a project or a contract. Written only through fn_set_setting / fn_reset_setting.';

-- A value fits its definition and is set only at a level the definition allows.
CREATE OR REPLACE FUNCTION public.fn_setting_values_check()
RETURNS TRIGGER AS $$
DECLARE
  v_error  TEXT := public.fn_setting_value_error(NEW.setting_key, NEW.value);
BEGIN
  IF v_error IS NOT NULL THEN
    RAISE EXCEPTION '%', v_error USING ERRCODE = 'PT422';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.setting_definitions
                  WHERE key = NEW.setting_key AND NEW.level = ANY (allowed_levels)) THEN
    RAISE EXCEPTION 'This setting cannot be set per %', NEW.level USING ERRCODE = 'PT422';
  END IF;
  NEW.updated_at := NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
CREATE TRIGGER trg_01_setting_values_check
  BEFORE INSERT OR UPDATE ON public.setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_setting_values_check();

CREATE OR REPLACE FUNCTION public.fn_plan_setting_values_check()
RETURNS TRIGGER AS $$
DECLARE
  v_error TEXT := public.fn_setting_value_error(NEW.setting_key, NEW.value);
BEGIN
  IF v_error IS NOT NULL THEN
    RAISE EXCEPTION '%', v_error USING ERRCODE = 'PT422';
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;
CREATE TRIGGER trg_01_plan_setting_values_check
  BEFORE INSERT OR UPDATE ON public.plan_setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_plan_setting_values_check();

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_02_same_org_project BEFORE INSERT OR UPDATE OF project_id ON public.setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');
CREATE TRIGGER trg_02_same_org_contract BEFORE INSERT OR UPDATE OF contract_id ON public.setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('contracts', 'contract_id');
CREATE TRIGGER trg_03_org_member_updated_by BEFORE INSERT OR UPDATE OF updated_by ON public.setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('updated_by');

CREATE TABLE public.setting_value_history (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  setting_key      VARCHAR(80)   NOT NULL,
  level            VARCHAR(12)   NOT NULL,
  project_id       UUID,
  contract_id      UUID,
  old_value        JSONB,
  new_value        JSONB,
  changed_by       UUID          REFERENCES public.users(id) ON DELETE SET NULL,
  changed_at       TIMESTAMPTZ   NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX idx_setting_value_history_org ON public.setting_value_history (organization_id, changed_at DESC);
COMMENT ON TABLE public.setting_value_history IS 'Every change to setting_values. old_value NULL = newly set; new_value NULL = override removed (inherits again). Append-only.';
CREATE TRIGGER trg_setting_value_history_append_only
  BEFORE UPDATE OR DELETE ON public.setting_value_history
  FOR EACH ROW EXECUTE FUNCTION public.fn_append_only();

-- fn_set_setting / fn_reset_setting put the acting user in app.actor.
CREATE OR REPLACE FUNCTION public.fn_setting_values_history()
RETURNS TRIGGER AS $$
DECLARE
  v_actor UUID := NULLIF(current_setting('app.actor', TRUE), '')::uuid;
BEGIN
  IF TG_OP = 'DELETE' THEN
    INSERT INTO public.setting_value_history
      (organization_id, setting_key, level, project_id, contract_id, old_value, new_value, changed_by)
    VALUES (OLD.organization_id, OLD.setting_key, OLD.level, OLD.project_id, OLD.contract_id, OLD.value, NULL,
            v_actor);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE' AND NEW.value IS NOT DISTINCT FROM OLD.value THEN
    RETURN NEW;
  END IF;
  INSERT INTO public.setting_value_history
    (organization_id, setting_key, level, project_id, contract_id, old_value, new_value, changed_by)
  VALUES (NEW.organization_id, NEW.setting_key, NEW.level, NEW.project_id, NEW.contract_id,
          CASE WHEN TG_OP = 'UPDATE' THEN OLD.value END, NEW.value, COALESCE(v_actor, NEW.updated_by));
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_04_setting_values_history
  AFTER INSERT OR UPDATE OR DELETE ON public.setting_values
  FOR EACH ROW EXECUTE FUNCTION public.fn_setting_values_history();

-- The resolver: a setting's effective value and the layer it comes from.
-- A contract's project is found through its task, so a contract inherits its
-- project's values. Levels the definition does not allow are skipped.
CREATE OR REPLACE FUNCTION public.fn_resolve_setting(
  p_organization_id UUID, p_key TEXT, p_project_id UUID DEFAULT NULL, p_contract_id UUID DEFAULT NULL
)
RETURNS TABLE (value JSONB, source TEXT) AS $$
DECLARE
  d          public.setting_definitions;
  v_project  UUID := p_project_id;
  v_value    JSONB;
BEGIN
  SELECT * INTO d FROM public.setting_definitions WHERE key = p_key;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  IF p_contract_id IS NOT NULL THEN
    SELECT t.project_id INTO v_project
      FROM public.contracts c JOIN public.tasks t ON t.id = c.task_id
     WHERE c.id = p_contract_id AND c.organization_id = p_organization_id;
    IF 'contract' = ANY (d.allowed_levels) THEN
      SELECT s.value INTO v_value FROM public.setting_values s
       WHERE s.organization_id = p_organization_id AND s.setting_key = p_key
         AND s.level = 'contract' AND s.contract_id = p_contract_id;
      IF FOUND THEN RETURN QUERY SELECT v_value, 'contract'::text; RETURN; END IF;
    END IF;
  END IF;
  IF v_project IS NOT NULL AND 'project' = ANY (d.allowed_levels) THEN
    SELECT s.value INTO v_value FROM public.setting_values s
     WHERE s.organization_id = p_organization_id AND s.setting_key = p_key
       AND s.level = 'project' AND s.project_id = v_project;
    IF FOUND THEN RETURN QUERY SELECT v_value, 'project'::text; RETURN; END IF;
  END IF;
  IF 'organization' = ANY (d.allowed_levels) THEN
    SELECT s.value INTO v_value FROM public.setting_values s
     WHERE s.organization_id = p_organization_id AND s.setting_key = p_key AND s.level = 'organization';
    IF FOUND THEN RETURN QUERY SELECT v_value, 'organization'::text; RETURN; END IF;
  END IF;
  SELECT pv.value INTO v_value FROM public.plan_setting_values pv
   WHERE pv.setting_key = p_key
     AND pv.plan_id = (SELECT sub.plan_id FROM public.subscriptions sub
                        WHERE sub.organization_id = p_organization_id
                        ORDER BY (sub.status IN ('active', 'trialing')) DESC, sub.created_at DESC LIMIT 1);
  IF FOUND THEN RETURN QUERY SELECT v_value, 'plan'::text; RETURN; END IF;
  RETURN QUERY SELECT d.default_value, 'platform'::text;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Shorthand for code that only needs the value.
CREATE OR REPLACE FUNCTION public.fn_setting(
  p_organization_id UUID, p_key TEXT, p_project_id UUID DEFAULT NULL, p_contract_id UUID DEFAULT NULL
)
RETURNS JSONB AS $$
  SELECT r.value FROM public.fn_resolve_setting(p_organization_id, p_key, p_project_id, p_contract_id) r;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Every registered setting with its effective value, the layer it comes from
-- and the value stored at the requested level itself (NULL when inherited).
CREATE OR REPLACE FUNCTION public.fn_effective_settings(
  p_organization_id UUID, p_project_id UUID DEFAULT NULL, p_contract_id UUID DEFAULT NULL
)
RETURNS TABLE (setting_key TEXT, value JSONB, source TEXT) AS $$
  SELECT d.key::text, r.value, r.source
    FROM public.setting_definitions d
    CROSS JOIN LATERAL public.fn_resolve_setting(p_organization_id, d.key, p_project_id, p_contract_id) r
   ORDER BY d.module, d.sort_order, d.key;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Checks shared by set and reset: the setting exists, the actor may edit it,
-- the level is allowed and the project or contract belongs to the organization.
CREATE OR REPLACE FUNCTION public.fn_setting_scope_check(
  p_organization_id UUID, p_key TEXT, p_level TEXT, p_project_id UUID, p_contract_id UUID, p_actor UUID
)
RETURNS public.setting_definitions AS $$
DECLARE
  d public.setting_definitions;
BEGIN
  SELECT * INTO d FROM public.setting_definitions WHERE key = p_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown setting: %', p_key USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_require_permission(p_organization_id, p_actor, d.edit_permission);
  IF p_level IS NULL OR NOT (p_level = ANY (d.allowed_levels)) THEN
    RAISE EXCEPTION '% cannot be set per %', d.label, COALESCE(p_level, 'unknown level') USING ERRCODE = 'PT422';
  END IF;
  IF (p_level = 'project') <> (p_project_id IS NOT NULL) OR (p_level = 'contract') <> (p_contract_id IS NOT NULL)
     OR (p_level = 'organization' AND (p_project_id IS NOT NULL OR p_contract_id IS NOT NULL)) THEN
    RAISE EXCEPTION 'A % setting needs exactly its own scope', p_level USING ERRCODE = 'PT422';
  END IF;
  PERFORM public.fn_assert_in_org('projects', p_project_id, p_organization_id);
  PERFORM public.fn_assert_in_org('contracts', p_contract_id, p_organization_id);
  RETURN d;
END;
$$ LANGUAGE plpgsql STABLE SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_set_setting(
  p_organization_id UUID, p_key TEXT, p_level TEXT, p_project_id UUID, p_contract_id UUID,
  p_value JSONB, p_actor UUID, p_actor_aal TEXT DEFAULT NULL
)
RETURNS SETOF public.setting_values AS $$
DECLARE
  v_row   public.setting_values;
  v_error TEXT;
BEGIN
  PERFORM public.fn_setting_scope_check(p_organization_id, p_key, p_level, p_project_id, p_contract_id, p_actor);
  v_error := public.fn_setting_value_error(p_key, COALESCE(p_value, 'null'::jsonb));
  IF v_error IS NOT NULL THEN
    RAISE EXCEPTION '%', v_error USING ERRCODE = 'PT422';
  END IF;
  -- Requiring MFA needs the actor's own session at AAL2, so an administrator
  -- cannot lock everyone out, themselves included, by mistake.
  IF p_key = 'security.require_mfa' AND p_value = 'true'::jsonb AND p_actor_aal IS DISTINCT FROM 'aal2' THEN
    RAISE EXCEPTION 'Set up two-factor authentication on your own account and sign in with it before requiring it for everyone'
      USING ERRCODE = 'PT409';
  END IF;

  PERFORM set_config('app.actor', p_actor::text, TRUE);
  INSERT INTO public.setting_values (organization_id, setting_key, level, project_id, contract_id, value, updated_by)
  VALUES (p_organization_id, p_key, p_level, p_project_id, p_contract_id, COALESCE(p_value, 'null'::jsonb), p_actor)
  ON CONFLICT (organization_id, setting_key, level, (COALESCE(project_id, contract_id, '00000000-0000-0000-0000-000000000000'::uuid)))
  DO UPDATE SET value = EXCLUDED.value, updated_by = EXCLUDED.updated_by
  RETURNING * INTO v_row;
  RETURN NEXT v_row;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Removes the value at one level, so the setting inherits from the next one up.
CREATE OR REPLACE FUNCTION public.fn_reset_setting(
  p_organization_id UUID, p_key TEXT, p_level TEXT, p_project_id UUID, p_contract_id UUID, p_actor UUID
)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_setting_scope_check(p_organization_id, p_key, p_level, p_project_id, p_contract_id, p_actor);
  PERFORM set_config('app.actor', p_actor::text, TRUE);
  DELETE FROM public.setting_values
   WHERE organization_id = p_organization_id AND setting_key = p_key AND level = p_level
     AND project_id IS NOT DISTINCT FROM p_project_id AND contract_id IS NOT DISTINCT FROM p_contract_id;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- The first registered settings: the sign-in policy (moved from
-- organization_settings) and the vendor link rules (moved from Phase 2 Task
-- 2.5; applied when the vendor portal is built in Task 8.4).
INSERT INTO public.setting_definitions
  (key, module, label, description, value_type, default_value, nullable, min_value, max_value, choices, edit_permission, sort_order)
VALUES
  ('security.require_mfa', 'Security', 'Require two-factor authentication',
   'Members must enter a code from an authenticator app to use this organization. Anyone without one sets it up at their next sign-in.',
   'boolean', 'false', FALSE, NULL, NULL, NULL, 'security.manage', 10),
  ('security.session_max_hours', 'Security', 'Session length',
   'How long a sign-in lasts before members must sign in again.',
   'integer', 'null', TRUE, 1, 720,
   '[{"value":null,"label":"No limit"},{"value":8,"label":"8 hours"},{"value":12,"label":"12 hours"},{"value":24,"label":"1 day"},{"value":72,"label":"3 days"},{"value":168,"label":"7 days"},{"value":336,"label":"14 days"},{"value":720,"label":"30 days"}]',
   'security.manage', 20),
  ('vendor_links.reuse', 'Vendor links', 'Vendor link use',
   'Whether a vendor can open a bid link again to save and come back, or only once.',
   'choice', '"until_deadline"', FALSE, NULL, NULL,
   '[{"value":"until_deadline","label":"Reusable until the bid deadline"},{"value":"single_use","label":"Single use"}]',
   'security.manage', 10),
  ('vendor_links.valid_days', 'Vendor links', 'Link validity without a deadline',
   'Days a vendor link stays valid when it has no bid deadline, such as a profile update or a payment application.',
   'integer', '14', FALSE, 1, 60,
   '[{"value":7,"label":"7 days"},{"value":14,"label":"14 days"},{"value":30,"label":"30 days"}]',
   'security.manage', 20);

-- Existing sign-in policies move over, then the old columns go.
INSERT INTO public.setting_values (organization_id, setting_key, level, value)
SELECT organization_id, 'security.require_mfa', 'organization', 'true'::jsonb
  FROM public.organization_settings WHERE require_mfa;
INSERT INTO public.setting_values (organization_id, setting_key, level, value)
SELECT organization_id, 'security.session_max_hours', 'organization', to_jsonb(session_max_hours)
  FROM public.organization_settings WHERE session_max_hours IS NOT NULL;

CREATE OR REPLACE FUNCTION public.fn_session_status(p_organization_id UUID, p_aal TEXT, p_signed_in_at TIMESTAMPTZ)
RETURNS TEXT AS $$
DECLARE
  v_hours   INTEGER := (public.fn_setting(p_organization_id, 'security.session_max_hours') #>> '{}')::integer;
  v_mfa     BOOLEAN := COALESCE((public.fn_setting(p_organization_id, 'security.require_mfa') #>> '{}')::boolean, FALSE);
BEGIN
  IF v_hours IS NOT NULL AND (p_signed_in_at IS NULL OR p_signed_in_at + make_interval(hours => v_hours) <= now()) THEN
    RETURN 'session_expired';
  END IF;
  IF v_mfa AND p_aal IS DISTINCT FROM 'aal2' THEN
    RETURN 'mfa_required';
  END IF;
  RETURN 'ok';
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

DROP FUNCTION public.fn_set_security_policy(UUID, BOOLEAN, INTEGER, UUID, TEXT);
ALTER TABLE public.organization_settings DROP COLUMN require_mfa, DROP COLUMN session_max_hours;

-- Row-level security: the registry is readable by every signed-in user; values
-- by the organization's members; history by those who may view the audit trail.
-- Only the backend writes.
ALTER TABLE public.setting_definitions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.plan_setting_values ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.setting_values ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.setting_value_history ENABLE ROW LEVEL SECURITY;
CREATE POLICY catalog_read ON public.setting_definitions FOR SELECT TO authenticated USING (TRUE);
CREATE POLICY org_read ON public.setting_values FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
CREATE POLICY audit_read ON public.setting_value_history FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('audit.view')));

REVOKE ALL ON public.setting_definitions, public.plan_setting_values, public.setting_values,
  public.setting_value_history FROM anon, authenticated;
GRANT SELECT ON public.setting_definitions, public.setting_values, public.setting_value_history TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.setting_definitions, public.plan_setting_values, public.setting_values TO service_role;
GRANT SELECT, INSERT ON public.setting_value_history TO service_role;

DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.fn_setting_value_error(TEXT, JSONB)',
    'public.fn_setting_definitions_check()',
    'public.fn_setting_values_check()',
    'public.fn_plan_setting_values_check()',
    'public.fn_setting_values_history()',
    'public.fn_resolve_setting(UUID, TEXT, UUID, UUID)',
    'public.fn_setting(UUID, TEXT, UUID, UUID)',
    'public.fn_effective_settings(UUID, UUID, UUID)',
    'public.fn_setting_scope_check(UUID, TEXT, TEXT, UUID, UUID, UUID)',
    'public.fn_set_setting(UUID, TEXT, TEXT, UUID, UUID, JSONB, UUID, TEXT)',
    'public.fn_reset_setting(UUID, TEXT, TEXT, UUID, UUID, UUID)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END;
$$;

COMMIT;
