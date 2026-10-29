BEGIN;

-- Phase 3 (Tasks 3.5, 3.6): the approval engine.
--
--   approval_processes   platform catalog of what can be approved, the optional
--                        actions each supports and the module's finish hook
--   approval_chains      an organization's chain for a process, or a project's override
--   approval_steps       the chain's ordered steps: who decides (a role or a named
--                        person), from what amount, and which optional actions
--   approval_runs        one request going through a chain
--   approval_run_steps   the steps copied when the request starts, so changing the
--                        rules never changes a request already under way
--   approval_decisions   everything done to a request, who and when; append-only
--
-- A module starts a request with fn_start_approval and learns the outcome through
-- its process's on_finish hook. Every organization starts with one step per
-- process, "Admin approval"; Phase 5 seeds the fuller starter chains. A step that
-- targets "this project's <role>" is added with project roles (Phase 7).

INSERT INTO public.permissions (key, module, label, description, sort_order) VALUES
  ('approvals.manage', 'Approvals', 'Manage approval rules',
   'Edit who approves each process, from what amount and with which actions.', 90);

-- Optional actions a step may allow. Approve and reject are always allowed.
CREATE OR REPLACE FUNCTION public.fn_approval_optional_actions()
RETURNS TEXT[] AS $$
  SELECT ARRAY['partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold'];
$$ LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp;

CREATE TABLE public.approval_processes (
  key          VARCHAR(40)   PRIMARY KEY CHECK (key ~ '^[a-z][a-z_]*$'),
  label        VARCHAR(80)   NOT NULL,
  description  VARCHAR(300)  NOT NULL,
  has_amount   BOOLEAN       NOT NULL,
  actions      TEXT[]        NOT NULL DEFAULT '{}',
  on_finish    REGPROCEDURE,
  sort_order   SMALLINT      NOT NULL DEFAULT 0,
  CONSTRAINT chk_approval_processes_actions CHECK (actions <@ public.fn_approval_optional_actions()),
  CONSTRAINT chk_approval_processes_amount_actions
    CHECK (has_amount OR NOT (actions && ARRAY['partial_approved', 'amount_adjusted']))
);
COMMENT ON TABLE public.approval_processes IS 'Platform catalog of approval processes. actions = the optional actions its steps may allow. on_finish = the owning module''s hook, called with the run id when a request finishes; set when the module is built.';

INSERT INTO public.approval_processes (key, label, description, has_amount, actions, sort_order) VALUES
  ('go_no_go', 'Go / no-go', 'Deciding whether to pursue a project or bid opportunity.', FALSE,
   ARRAY['revision_requested', 'clarification_requested', 'on_hold'], 10),
  ('award', 'Award', 'Awarding a bid package to a vendor.', TRUE,
   ARRAY['revision_requested', 'clarification_requested', 'on_hold'], 20),
  ('change_order', 'Change order', 'Approving a change to a contract''s scope or value.', TRUE,
   ARRAY['partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold'], 30),
  ('invoice', 'Invoice', 'Approving a vendor invoice for payment.', TRUE,
   ARRAY['partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold'], 40),
  ('retention_release', 'Retention release', 'Releasing retention held on a contract.', TRUE,
   ARRAY['partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold'], 50);

CREATE TABLE public.approval_chains (
  id               UUID          PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID          NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  process_key      VARCHAR(40)   NOT NULL REFERENCES public.approval_processes(key) ON DELETE CASCADE,
  project_id       UUID          REFERENCES public.projects(id) ON DELETE CASCADE,
  updated_by       UUID          REFERENCES public.users(id) ON DELETE SET NULL,
  created_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  updated_at       TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
  CONSTRAINT uq_approval_chains_id_org UNIQUE (id, organization_id)
);
CREATE UNIQUE INDEX uq_approval_chains_scope ON public.approval_chains
  (organization_id, process_key, COALESCE(project_id, '00000000-0000-0000-0000-000000000000'::uuid));
CREATE INDEX idx_approval_chains_project ON public.approval_chains (project_id) WHERE project_id IS NOT NULL;
COMMENT ON TABLE public.approval_chains IS 'An approval chain: the organization''s for a process (project_id NULL) or a project''s override, which replaces it for that project. Written only through fn_save_approval_chain / fn_delete_approval_chain.';

CREATE TRIGGER trg_approval_chains_updated_at
  BEFORE UPDATE ON public.approval_chains FOR EACH ROW EXECUTE FUNCTION public.fn_set_updated_at();
CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.approval_chains
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_02_same_org_project BEFORE INSERT OR UPDATE OF project_id ON public.approval_chains
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');

CREATE TABLE public.approval_steps (
  id                UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
  chain_id          UUID           NOT NULL,
  organization_id   UUID           NOT NULL,
  position          SMALLINT       NOT NULL CHECK (position BETWEEN 1 AND 10),
  name              VARCHAR(80)    NOT NULL CHECK (btrim(name) <> ''),
  approver_role     VARCHAR(20),
  approver_user_id  UUID           REFERENCES public.users(id) ON DELETE RESTRICT,
  applies_above     DECIMAL(15,2)  CHECK (applies_above >= 0),
  allowed_actions   TEXT[]         NOT NULL DEFAULT '{}',
  CONSTRAINT uq_approval_steps_position UNIQUE (chain_id, position),
  CONSTRAINT fk_approval_steps_chain FOREIGN KEY (chain_id, organization_id)
    REFERENCES public.approval_chains (id, organization_id) ON DELETE CASCADE,
  CONSTRAINT fk_approval_steps_role FOREIGN KEY (organization_id, approver_role)
    REFERENCES public.roles (organization_id, key),
  CONSTRAINT chk_approval_steps_approver CHECK ((approver_role IS NULL) <> (approver_user_id IS NULL))
);
CREATE INDEX idx_approval_steps_org_role ON public.approval_steps (organization_id, approver_role);
COMMENT ON TABLE public.approval_steps IS 'A chain''s steps in order. The approver is a role (any active member holding it) or one named member. applies_above: the step is needed only when the amount is above it (NULL = always). allowed_actions: the optional actions this step offers.';

CREATE TRIGGER trg_03_org_member_approver BEFORE INSERT OR UPDATE OF approver_user_id ON public.approval_steps
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_member('approver_user_id');

CREATE TABLE public.approval_runs (
  id                      UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id         UUID           NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  process_key             VARCHAR(40)    NOT NULL REFERENCES public.approval_processes(key),
  subject_id              UUID           NOT NULL,
  project_id              UUID           REFERENCES public.projects(id) ON DELETE CASCADE,
  title                   VARCHAR(200)   NOT NULL CHECK (btrim(title) <> ''),
  requested_amount        DECIMAL(15,2)  CHECK (requested_amount >= 0),
  current_amount          DECIMAL(15,2)  CHECK (current_amount >= 0),
  status                  VARCHAR(20)    NOT NULL DEFAULT 'pending'
                                         CHECK (status IN ('pending', 'on_hold', 'approved', 'rejected',
                                                           'revision_requested', 'cancelled')),
  current_position        SMALLINT,
  awaiting_clarification  BOOLEAN        NOT NULL DEFAULT FALSE,
  submitted_by            UUID           NOT NULL REFERENCES public.users(id) ON DELETE RESTRICT,
  submitted_at            TIMESTAMPTZ    NOT NULL DEFAULT clock_timestamp(),
  finished_at             TIMESTAMPTZ,
  CONSTRAINT uq_approval_runs_id_org UNIQUE (id, organization_id),
  CONSTRAINT chk_approval_runs_amount CHECK ((requested_amount IS NULL) = (current_amount IS NULL)),
  CONSTRAINT chk_approval_runs_open
    CHECK ((status IN ('pending', 'on_hold')) = (finished_at IS NULL)
           AND (status IN ('pending', 'on_hold')) = (current_position IS NOT NULL))
);
-- One request under way per record.
CREATE UNIQUE INDEX uq_approval_runs_open ON public.approval_runs (process_key, subject_id)
  WHERE status IN ('pending', 'on_hold');
CREATE INDEX idx_approval_runs_org_status ON public.approval_runs (organization_id, status, submitted_at DESC);
CREATE INDEX idx_approval_runs_subject ON public.approval_runs (subject_id);
COMMENT ON TABLE public.approval_runs IS 'A request going through an approval chain. subject_id = the record being approved (its table follows from process_key). current_amount = the amount carried to the next step after a partial or adjusted approval.';

CREATE TRIGGER trg_00_org_freeze BEFORE UPDATE OF organization_id ON public.approval_runs
  FOR EACH ROW EXECUTE FUNCTION public.fn_freeze_organization_id();
CREATE TRIGGER trg_02_same_org_project BEFORE INSERT OR UPDATE OF project_id ON public.approval_runs
  FOR EACH ROW EXECUTE FUNCTION public.fn_enforce_same_org('projects', 'project_id');

CREATE TABLE public.approval_run_steps (
  run_id            UUID           NOT NULL,
  organization_id   UUID           NOT NULL,
  position          SMALLINT       NOT NULL,
  name              VARCHAR(80)    NOT NULL,
  approver_role     VARCHAR(20),
  approver_user_id  UUID           REFERENCES public.users(id) ON DELETE RESTRICT,
  allowed_actions   TEXT[]         NOT NULL,
  status            VARCHAR(10)    NOT NULL DEFAULT 'waiting' CHECK (status IN ('waiting', 'current', 'approved')),
  approved_amount   DECIMAL(15,2),
  decided_by        UUID           REFERENCES public.users(id) ON DELETE RESTRICT,
  decided_at        TIMESTAMPTZ,
  PRIMARY KEY (run_id, position),
  CONSTRAINT fk_approval_run_steps_run FOREIGN KEY (run_id, organization_id)
    REFERENCES public.approval_runs (id, organization_id) ON DELETE CASCADE
);
CREATE INDEX idx_approval_run_steps_current ON public.approval_run_steps (organization_id, approver_role, approver_user_id)
  WHERE status = 'current';
COMMENT ON TABLE public.approval_run_steps IS 'The steps of one request, copied from its chain when it started; steps whose applies_above the amount does not exceed are left out. Positions are renumbered from 1.';

CREATE TABLE public.approval_decisions (
  id               UUID           PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id  UUID           NOT NULL,
  run_id           UUID           NOT NULL,
  position         SMALLINT,
  action           VARCHAR(30)    NOT NULL
                                  CHECK (action IN ('submitted', 'auto_approved', 'approved', 'partial_approved',
                                                    'amount_adjusted', 'rejected', 'revision_requested',
                                                    'clarification_requested', 'clarification_answered',
                                                    'on_hold', 'hold_released', 'cancelled')),
  amount           DECIMAL(15,2),
  notes            TEXT           CHECK (char_length(notes) <= 2000),
  actor            UUID           REFERENCES public.users(id) ON DELETE RESTRICT,
  created_at       TIMESTAMPTZ    NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT fk_approval_decisions_run FOREIGN KEY (run_id, organization_id)
    REFERENCES public.approval_runs (id, organization_id) ON DELETE CASCADE,
  CONSTRAINT chk_approval_decisions_reason
    CHECK (action NOT IN ('rejected', 'revision_requested', 'clarification_requested', 'clarification_answered')
           OR btrim(COALESCE(notes, '')) <> '')
);
CREATE INDEX idx_approval_decisions_run ON public.approval_decisions (run_id, created_at);
COMMENT ON TABLE public.approval_decisions IS 'Every action on a request, in order: submission, each decision, clarifications, holds, cancellation. position = the step acted at (NULL for the submitter''s actions). Append-only.';
CREATE TRIGGER trg_approval_decisions_append_only
  BEFORE UPDATE OR DELETE ON public.approval_decisions
  FOR EACH ROW EXECUTE FUNCTION public.fn_append_only();

-- A role that approves a step, in the rules or in a request under way, cannot be
-- deleted. Cascades from deleting the organization itself pass.
CREATE OR REPLACE FUNCTION public.fn_roles_approval_use_guard()
RETURNS TRIGGER AS $$
BEGIN
  IF pg_trigger_depth() > 1 THEN
    RETURN OLD;
  END IF;
  IF EXISTS (SELECT 1 FROM public.approval_steps
              WHERE organization_id = OLD.organization_id AND approver_role = OLD.key)
     OR EXISTS (SELECT 1 FROM public.approval_run_steps s JOIN public.approval_runs r ON r.id = s.run_id
                 WHERE s.organization_id = OLD.organization_id AND s.approver_role = OLD.key
                   AND s.status <> 'approved' AND r.status IN ('pending', 'on_hold')) THEN
    RAISE EXCEPTION 'The % role approves steps in the approval rules or in requests under way; change those first', OLD.name
      USING ERRCODE = 'PT409';
  END IF;
  RETURN OLD;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_02_roles_approval_use
  BEFORE DELETE ON public.roles FOR EACH ROW EXECUTE FUNCTION public.fn_roles_approval_use_guard();

-- Separation of duties, registered with the settings engine.
INSERT INTO public.setting_definitions
  (key, module, label, description, value_type, default_value, allowed_levels, edit_permission, sort_order)
VALUES
  ('approvals.separation_of_duties', 'Approvals', 'Separation of duties',
   'The person who submits a request cannot approve or decide any step of it. With one admin and the default rules, turn this off or add another approver.',
   'boolean', 'true', ARRAY['organization'], 'approvals.manage', 10);

-- ----------------------------------------------------------------------------
-- Default chains: one "Admin approval" step per process
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_seed_default_approval_chains(p_organization_id UUID, p_process_key TEXT DEFAULT NULL)
RETURNS VOID AS $$
DECLARE
  p public.approval_processes;
  v_chain UUID;
BEGIN
  FOR p IN SELECT * FROM public.approval_processes WHERE p_process_key IS NULL OR key = p_process_key LOOP
    INSERT INTO public.approval_chains (organization_id, process_key)
    VALUES (p_organization_id, p.key)
    ON CONFLICT (organization_id, process_key, (COALESCE(project_id, '00000000-0000-0000-0000-000000000000'::uuid)))
    DO NOTHING
    RETURNING id INTO v_chain;
    IF v_chain IS NOT NULL THEN
      INSERT INTO public.approval_steps (chain_id, organization_id, position, name, approver_role, allowed_actions)
      VALUES (v_chain, p_organization_id, 1, 'Admin approval', 'admin', p.actions);
    END IF;
  END LOOP;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

CREATE OR REPLACE FUNCTION public.fn_organizations_seed_approval_chains()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_default_approval_chains(NEW.id);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
-- Named to fire after trg_organizations_seed_roles (same event, alphabetical
-- order), so the admin role the default steps name already exists.
CREATE TRIGGER trg_organizations_seed_workflows
  AFTER INSERT ON public.organizations FOR EACH ROW EXECUTE FUNCTION public.fn_organizations_seed_approval_chains();

-- A process added later starts every organization on the default chain.
CREATE OR REPLACE FUNCTION public.fn_approval_processes_seed_chains()
RETURNS TRIGGER AS $$
BEGIN
  PERFORM public.fn_seed_default_approval_chains(o.id, NEW.key) FROM public.organizations o;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;
CREATE TRIGGER trg_approval_processes_seed_chains
  AFTER INSERT ON public.approval_processes FOR EACH ROW EXECUTE FUNCTION public.fn_approval_processes_seed_chains();

SELECT public.fn_seed_default_approval_chains(id) FROM public.organizations;

-- ----------------------------------------------------------------------------
-- Rules: saving and removing chains
-- ----------------------------------------------------------------------------

-- Replaces a chain's steps. p_steps: [{name, approver_role | approver_user_id,
-- applies_above, allowed_actions}], in order. A project_id saves that project's
-- override.
CREATE OR REPLACE FUNCTION public.fn_save_approval_chain(
  p_organization_id UUID, p_process_key TEXT, p_project_id UUID, p_steps JSONB, p_actor UUID
)
RETURNS SETOF public.approval_chains AS $$
DECLARE
  p        public.approval_processes;
  v_chain  public.approval_chains;
  v_step   JSONB;
  v_pos    INTEGER := 0;
  v_role   TEXT;
  v_user   UUID;
  v_above  NUMERIC;
  v_acts   TEXT[];
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  SELECT * INTO p FROM public.approval_processes WHERE key = p_process_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown approval process: %', p_process_key USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('projects', p_project_id, p_organization_id);
  IF p_steps IS NULL OR jsonb_typeof(p_steps) <> 'array' OR jsonb_array_length(p_steps) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION 'A chain needs between 1 and 10 steps' USING ERRCODE = 'PT422';
  END IF;

  INSERT INTO public.approval_chains (organization_id, process_key, project_id, updated_by)
  VALUES (p_organization_id, p_process_key, p_project_id, p_actor)
  ON CONFLICT (organization_id, process_key, (COALESCE(project_id, '00000000-0000-0000-0000-000000000000'::uuid)))
  DO UPDATE SET updated_by = EXCLUDED.updated_by, updated_at = NOW()
  RETURNING * INTO v_chain;
  DELETE FROM public.approval_steps WHERE chain_id = v_chain.id;

  FOR v_step IN SELECT value FROM jsonb_array_elements(p_steps) LOOP
    v_pos := v_pos + 1;
    IF jsonb_typeof(v_step) <> 'object' OR btrim(COALESCE(v_step ->> 'name', '')) = '' THEN
      RAISE EXCEPTION 'Step %: give the step a name', v_pos USING ERRCODE = 'PT422';
    END IF;
    v_role := NULLIF(v_step ->> 'approver_role', '');
    v_user := NULLIF(v_step ->> 'approver_user_id', '')::uuid;
    IF (v_role IS NULL) = (v_user IS NULL) THEN
      RAISE EXCEPTION 'Step %: choose either a role or a person to approve', v_pos USING ERRCODE = 'PT422';
    END IF;
    IF v_role IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.roles WHERE organization_id = p_organization_id AND key = v_role) THEN
      RAISE EXCEPTION 'Step %: unknown role %', v_pos, v_role USING ERRCODE = 'PT422';
    END IF;
    IF jsonb_typeof(v_step -> 'applies_above') = 'number' THEN
      v_above := (v_step ->> 'applies_above')::numeric;
      IF NOT p.has_amount THEN
        RAISE EXCEPTION 'Step %: % requests have no amount, so a step cannot depend on one', v_pos, p.label
          USING ERRCODE = 'PT422';
      END IF;
      IF v_above < 0 THEN
        RAISE EXCEPTION 'Step %: the amount cannot be negative', v_pos USING ERRCODE = 'PT422';
      END IF;
    ELSIF COALESCE(jsonb_typeof(v_step -> 'applies_above'), 'null') = 'null' THEN
      v_above := NULL;
    ELSE
      RAISE EXCEPTION 'Step %: the amount must be a number', v_pos USING ERRCODE = 'PT422';
    END IF;
    IF COALESCE(jsonb_typeof(v_step -> 'allowed_actions'), 'null') NOT IN ('array', 'null') THEN
      RAISE EXCEPTION 'Step %: allowed actions must be a list', v_pos USING ERRCODE = 'PT422';
    END IF;
    v_acts := ARRAY(SELECT DISTINCT jsonb_array_elements_text(COALESCE(v_step -> 'allowed_actions', '[]')) ORDER BY 1);
    IF NOT v_acts <@ p.actions THEN
      RAISE EXCEPTION 'Step %: % requests do not support %', v_pos, p.label,
        array_to_string(ARRAY(SELECT unnest(v_acts) EXCEPT SELECT unnest(p.actions)), ', ') USING ERRCODE = 'PT422';
    END IF;

    INSERT INTO public.approval_steps
      (chain_id, organization_id, position, name, approver_role, approver_user_id, applies_above, allowed_actions)
    VALUES (v_chain.id, p_organization_id, v_pos, btrim(v_step ->> 'name'), v_role, v_user, v_above, v_acts);
  END LOOP;

  RETURN NEXT v_chain;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Removes a project's override, so the project follows the organization's chain again.
CREATE OR REPLACE FUNCTION public.fn_delete_approval_chain(
  p_organization_id UUID, p_process_key TEXT, p_project_id UUID, p_actor UUID
)
RETURNS VOID AS $$
BEGIN
  PERFORM public.fn_require_permission(p_organization_id, p_actor, 'approvals.manage');
  IF p_project_id IS NULL THEN
    RAISE EXCEPTION 'The organization''s chain cannot be removed; edit its steps instead' USING ERRCODE = 'PT422';
  END IF;
  PERFORM public.fn_assert_in_org('projects', p_project_id, p_organization_id);
  DELETE FROM public.approval_chains
   WHERE organization_id = p_organization_id AND process_key = p_process_key AND project_id = p_project_id;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- ----------------------------------------------------------------------------
-- Requests
-- ----------------------------------------------------------------------------

-- Whether p_user may act at a request step: an active member who holds the
-- step's role or is its named approver.
CREATE OR REPLACE FUNCTION public.fn_is_step_approver(
  p_organization_id UUID, p_role TEXT, p_approver_user_id UUID, p_user UUID
)
RETURNS BOOLEAN AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.memberships m
     WHERE m.organization_id = p_organization_id AND m.user_id = p_user AND m.is_active
       AND (m.role = p_role OR m.user_id = p_approver_user_id));
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Calls the process's hook once a request finishes, so its module can act on it.
CREATE OR REPLACE FUNCTION public.fn_approval_finished(p_run_id UUID)
RETURNS VOID AS $$
DECLARE
  v_hook REGPROCEDURE;
BEGIN
  SELECT p.on_finish INTO v_hook
    FROM public.approval_runs r JOIN public.approval_processes p ON p.key = r.process_key
   WHERE r.id = p_run_id;
  IF v_hook IS NOT NULL THEN
    EXECUTE format('SELECT %s($1)', v_hook::oid::regproc) USING p_run_id;
  END IF;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- The plug-in point: a module calls this when one of its records needs approval.
-- The chain is the project's override if there is one, else the organization's.
CREATE OR REPLACE FUNCTION public.fn_start_approval(
  p_organization_id UUID, p_process_key TEXT, p_subject_id UUID, p_project_id UUID,
  p_title TEXT, p_amount NUMERIC, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  p        public.approval_processes;
  v_chain  UUID;
  v_run    public.approval_runs;
  v_count  INTEGER;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.memberships
                  WHERE organization_id = p_organization_id AND user_id = p_actor AND is_active) THEN
    RAISE EXCEPTION 'Not a member of this organization' USING ERRCODE = 'PT403';
  END IF;
  SELECT * INTO p FROM public.approval_processes WHERE key = p_process_key;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown approval process: %', p_process_key USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('projects', p_project_id, p_organization_id);
  IF p_subject_id IS NULL OR btrim(COALESCE(p_title, '')) = '' THEN
    RAISE EXCEPTION 'A request needs its record and a title' USING ERRCODE = 'PT422';
  END IF;
  IF p.has_amount AND (p_amount IS NULL OR p_amount < 0) THEN
    RAISE EXCEPTION '% requests need an amount of zero or more', p.label USING ERRCODE = 'PT422';
  END IF;
  IF NOT p.has_amount AND p_amount IS NOT NULL THEN
    RAISE EXCEPTION '% requests have no amount', p.label USING ERRCODE = 'PT422';
  END IF;
  IF EXISTS (SELECT 1 FROM public.approval_runs
              WHERE process_key = p_process_key AND subject_id = p_subject_id AND status IN ('pending', 'on_hold')) THEN
    RAISE EXCEPTION 'This record already has a request under way' USING ERRCODE = 'PT409';
  END IF;

  SELECT id INTO v_chain FROM public.approval_chains
   WHERE organization_id = p_organization_id AND process_key = p_process_key
     AND (project_id = p_project_id OR project_id IS NULL)
   ORDER BY project_id NULLS LAST LIMIT 1;
  IF v_chain IS NULL THEN
    RAISE EXCEPTION 'No approval rules are set for %', p.label USING ERRCODE = 'PT409';
  END IF;

  INSERT INTO public.approval_runs
    (organization_id, process_key, subject_id, project_id, title, requested_amount, current_amount,
     current_position, submitted_by)
  VALUES (p_organization_id, p_process_key, p_subject_id, p_project_id, btrim(p_title), p_amount, p_amount, 1, p_actor)
  RETURNING * INTO v_run;

  INSERT INTO public.approval_run_steps
    (run_id, organization_id, position, name, approver_role, approver_user_id, allowed_actions, status)
  SELECT v_run.id, p_organization_id, row_number() OVER (ORDER BY s.position), s.name, s.approver_role,
         s.approver_user_id, s.allowed_actions, CASE WHEN row_number() OVER (ORDER BY s.position) = 1 THEN 'current' ELSE 'waiting' END
    FROM public.approval_steps s
   WHERE s.chain_id = v_chain AND (s.applies_above IS NULL OR p_amount > s.applies_above);
  GET DIAGNOSTICS v_count = ROW_COUNT;

  INSERT INTO public.approval_decisions (organization_id, run_id, action, amount, actor)
  VALUES (p_organization_id, v_run.id, 'submitted', p_amount, p_actor);

  -- No step applies at this amount: approved as submitted.
  IF v_count = 0 THEN
    UPDATE public.approval_runs SET status = 'approved', current_position = NULL, finished_at = clock_timestamp()
     WHERE id = v_run.id RETURNING * INTO v_run;
    INSERT INTO public.approval_decisions (organization_id, run_id, action, amount, notes)
    VALUES (p_organization_id, v_run.id, 'auto_approved', p_amount, 'No approval step applies at this amount.');
    PERFORM public.fn_approval_finished(v_run.id);
  END IF;

  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- A decision at the request's current step.
--   approved            the step approves the amount in front of it
--   partial_approved    approves less than that amount; the rest of the chain sees the new amount
--   amount_adjusted     sets the recommended amount (up to the requested amount) and approves
--   rejected            ends the request (reason required)
--   revision_requested  returns it to the submitter to change and submit again (reason required)
--   clarification_requested  asks the submitter a question; the request stays at this step
--   on_hold / hold_released  pauses and resumes the request
CREATE OR REPLACE FUNCTION public.fn_decide_approval(
  p_organization_id UUID, p_run_id UUID, p_action TEXT, p_amount NUMERIC, p_notes TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run    public.approval_runs;
  v_step   public.approval_run_steps;
  p        public.approval_processes;
  v_amount NUMERIC;
  v_next   SMALLINT;
  v_sod    BOOLEAN;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  SELECT * INTO p FROM public.approval_processes WHERE key = v_run.process_key;

  IF p_action IS NULL OR p_action NOT IN ('approved', 'partial_approved', 'amount_adjusted', 'rejected',
       'revision_requested', 'clarification_requested', 'on_hold', 'hold_released') THEN
    RAISE EXCEPTION 'Unknown decision: %', COALESCE(p_action, 'none') USING ERRCODE = 'PT422';
  END IF;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;

  SELECT * INTO v_step FROM public.approval_run_steps WHERE run_id = p_run_id AND position = v_run.current_position;
  IF NOT public.fn_is_step_approver(p_organization_id, v_step.approver_role, v_step.approver_user_id, p_actor) THEN
    RAISE EXCEPTION 'You are not an approver for the current step' USING ERRCODE = 'PT403';
  END IF;
  v_sod := COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', v_run.project_id) #>> '{}')::boolean, TRUE);
  IF v_sod AND p_actor = v_run.submitted_by THEN
    RAISE EXCEPTION 'You submitted this request, so someone else must decide it' USING ERRCODE = 'PT403';
  END IF;

  IF p_action IN ('partial_approved', 'amount_adjusted', 'revision_requested', 'clarification_requested', 'on_hold', 'hold_released')
     AND NOT (CASE p_action WHEN 'hold_released' THEN 'on_hold' ELSE p_action END) = ANY (v_step.allowed_actions) THEN
    RAISE EXCEPTION 'That action is not allowed at this step' USING ERRCODE = 'PT422';
  END IF;
  IF p_action = 'hold_released' AND v_run.status <> 'on_hold' THEN
    RAISE EXCEPTION 'The request is not on hold' USING ERRCODE = 'PT409';
  END IF;
  IF v_run.status = 'on_hold'
     AND p_action NOT IN ('hold_released', 'rejected', 'revision_requested', 'clarification_requested') THEN
    RAISE EXCEPTION 'Release the hold first' USING ERRCODE = 'PT409';
  END IF;
  IF p_action IN ('rejected', 'revision_requested', 'clarification_requested') AND btrim(COALESCE(p_notes, '')) = '' THEN
    RAISE EXCEPTION 'Give a reason; it is sent to the submitter' USING ERRCODE = 'PT422';
  END IF;

  IF p_action IN ('partial_approved', 'amount_adjusted') THEN
    IF p_amount IS NULL OR p_amount <= 0 THEN
      RAISE EXCEPTION 'Enter an amount above zero' USING ERRCODE = 'PT422';
    END IF;
    IF p_action = 'partial_approved' AND p_amount >= v_run.current_amount THEN
      RAISE EXCEPTION 'A partial approval must be less than %', v_run.current_amount USING ERRCODE = 'PT422';
    END IF;
    IF p_amount > v_run.requested_amount THEN
      RAISE EXCEPTION 'The amount cannot exceed the requested %', v_run.requested_amount USING ERRCODE = 'PT422';
    END IF;
  ELSIF p_amount IS NOT NULL THEN
    RAISE EXCEPTION 'Only a partial or adjusted approval takes an amount' USING ERRCODE = 'PT422';
  END IF;

  IF p_action IN ('approved', 'partial_approved', 'amount_adjusted') THEN
    v_amount := COALESCE(p_amount, v_run.current_amount);
    UPDATE public.approval_run_steps
       SET status = 'approved', approved_amount = v_amount, decided_by = p_actor, decided_at = clock_timestamp()
     WHERE run_id = p_run_id AND position = v_run.current_position;
    SELECT min(position) INTO v_next FROM public.approval_run_steps
     WHERE run_id = p_run_id AND position > v_run.current_position;
    IF v_next IS NULL THEN
      UPDATE public.approval_runs
         SET status = 'approved', current_amount = v_amount, current_position = NULL,
             awaiting_clarification = FALSE, finished_at = clock_timestamp()
       WHERE id = p_run_id RETURNING * INTO v_run;
    ELSE
      UPDATE public.approval_run_steps SET status = 'current' WHERE run_id = p_run_id AND position = v_next;
      UPDATE public.approval_runs
         SET current_amount = v_amount, current_position = v_next, awaiting_clarification = FALSE
       WHERE id = p_run_id RETURNING * INTO v_run;
    END IF;
  ELSIF p_action IN ('rejected', 'revision_requested') THEN
    UPDATE public.approval_runs
       SET status = p_action, current_position = NULL, awaiting_clarification = FALSE, finished_at = clock_timestamp()
     WHERE id = p_run_id RETURNING * INTO v_run;
  ELSIF p_action = 'clarification_requested' THEN
    UPDATE public.approval_runs SET awaiting_clarification = TRUE WHERE id = p_run_id RETURNING * INTO v_run;
  ELSE
    UPDATE public.approval_runs SET status = CASE p_action WHEN 'on_hold' THEN 'on_hold' ELSE 'pending' END
     WHERE id = p_run_id RETURNING * INTO v_run;
  END IF;

  INSERT INTO public.approval_decisions (organization_id, run_id, position, action, amount, notes, actor)
  VALUES (p_organization_id, p_run_id, v_step.position, p_action, v_amount, NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor);

  IF v_run.finished_at IS NOT NULL THEN
    PERFORM public.fn_approval_finished(p_run_id);
  END IF;
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- The submitter answers a clarification request.
CREATE OR REPLACE FUNCTION public.fn_answer_approval_clarification(
  p_organization_id UUID, p_run_id UUID, p_notes TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run public.approval_runs;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  IF v_run.submitted_by IS DISTINCT FROM p_actor THEN
    RAISE EXCEPTION 'Only the submitter can answer' USING ERRCODE = 'PT403';
  END IF;
  IF v_run.status NOT IN ('pending', 'on_hold') OR NOT v_run.awaiting_clarification THEN
    RAISE EXCEPTION 'No question is waiting for an answer' USING ERRCODE = 'PT409';
  END IF;
  IF btrim(COALESCE(p_notes, '')) = '' THEN
    RAISE EXCEPTION 'Write an answer' USING ERRCODE = 'PT422';
  END IF;
  UPDATE public.approval_runs SET awaiting_clarification = FALSE WHERE id = p_run_id RETURNING * INTO v_run;
  INSERT INTO public.approval_decisions (organization_id, run_id, action, notes, actor)
  VALUES (p_organization_id, p_run_id, 'clarification_answered', btrim(p_notes), p_actor);
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- The submitter withdraws a request under way (a module also calls this when
-- its record is withdrawn).
CREATE OR REPLACE FUNCTION public.fn_cancel_approval(
  p_organization_id UUID, p_run_id UUID, p_notes TEXT, p_actor UUID
)
RETURNS SETOF public.approval_runs AS $$
DECLARE
  v_run public.approval_runs;
BEGIN
  IF p_run_id IS NULL THEN
    RAISE EXCEPTION 'Record not found' USING ERRCODE = 'PT404';
  END IF;
  PERFORM public.fn_assert_in_org('approval_runs', p_run_id, p_organization_id);
  SELECT * INTO v_run FROM public.approval_runs WHERE id = p_run_id FOR UPDATE;
  IF v_run.submitted_by IS DISTINCT FROM p_actor THEN
    RAISE EXCEPTION 'Only the submitter can withdraw a request' USING ERRCODE = 'PT403';
  END IF;
  IF v_run.status NOT IN ('pending', 'on_hold') THEN
    RAISE EXCEPTION 'This request is already finished' USING ERRCODE = 'PT409';
  END IF;
  UPDATE public.approval_runs
     SET status = 'cancelled', current_position = NULL, awaiting_clarification = FALSE, finished_at = clock_timestamp()
   WHERE id = p_run_id RETURNING * INTO v_run;
  INSERT INTO public.approval_decisions (organization_id, run_id, action, notes, actor)
  VALUES (p_organization_id, p_run_id, 'cancelled', NULLIF(btrim(COALESCE(p_notes, '')), ''), p_actor);
  PERFORM public.fn_approval_finished(p_run_id);
  RETURN NEXT v_run;
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

-- Requests waiting on p_user: under way, at a step they may decide, and not
-- their own while separation of duties is on.
CREATE OR REPLACE FUNCTION public.fn_approval_inbox(p_organization_id UUID, p_user UUID)
RETURNS SETOF public.approval_runs AS $$
  SELECT r.*
    FROM public.approval_runs r
    JOIN public.approval_run_steps s ON s.run_id = r.id AND s.position = r.current_position
   WHERE r.organization_id = p_organization_id
     AND r.status IN ('pending', 'on_hold')
     AND public.fn_is_step_approver(p_organization_id, s.approver_role, s.approver_user_id, p_user)
     AND (r.submitted_by <> p_user
          OR NOT COALESCE((public.fn_setting(p_organization_id, 'approvals.separation_of_duties', r.project_id) #>> '{}')::boolean, TRUE))
   ORDER BY r.submitted_at;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- ----------------------------------------------------------------------------
-- Row-level security: the rules are readable by members; requests by those
-- who manage approvals (the API serves submitters and approvers their own).
-- Only the backend writes.
-- ----------------------------------------------------------------------------
ALTER TABLE public.approval_processes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.approval_chains ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.approval_steps ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.approval_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.approval_run_steps ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.approval_decisions ENABLE ROW LEVEL SECURITY;
CREATE POLICY catalog_read ON public.approval_processes FOR SELECT TO authenticated USING (TRUE);
CREATE POLICY org_read ON public.approval_chains FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
CREATE POLICY org_read ON public.approval_steps FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids()));
CREATE POLICY manager_read ON public.approval_runs FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('approvals.manage')));
CREATE POLICY manager_read ON public.approval_run_steps FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('approvals.manage')));
CREATE POLICY manager_read ON public.approval_decisions FOR SELECT TO authenticated
  USING (organization_id IN (SELECT public.fn_user_org_ids_with('approvals.manage')));

REVOKE ALL ON public.approval_processes, public.approval_chains, public.approval_steps, public.approval_runs,
  public.approval_run_steps, public.approval_decisions FROM anon, authenticated;
GRANT SELECT ON public.approval_processes, public.approval_chains, public.approval_steps, public.approval_runs,
  public.approval_run_steps, public.approval_decisions TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.approval_processes, public.approval_chains, public.approval_steps,
  public.approval_runs, public.approval_run_steps TO service_role;
GRANT SELECT, INSERT ON public.approval_decisions TO service_role;

DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'public.fn_approval_optional_actions()',
    'public.fn_roles_approval_use_guard()',
    'public.fn_seed_default_approval_chains(UUID, TEXT)',
    'public.fn_organizations_seed_approval_chains()',
    'public.fn_approval_processes_seed_chains()',
    'public.fn_save_approval_chain(UUID, TEXT, UUID, JSONB, UUID)',
    'public.fn_delete_approval_chain(UUID, TEXT, UUID, UUID)',
    'public.fn_is_step_approver(UUID, TEXT, UUID, UUID)',
    'public.fn_approval_finished(UUID)',
    'public.fn_start_approval(UUID, TEXT, UUID, UUID, TEXT, NUMERIC, UUID)',
    'public.fn_decide_approval(UUID, UUID, TEXT, NUMERIC, TEXT, UUID)',
    'public.fn_answer_approval_clarification(UUID, UUID, TEXT, UUID)',
    'public.fn_cancel_approval(UUID, UUID, TEXT, UUID)',
    'public.fn_approval_inbox(UUID, UUID)'
  ] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', f);
  END LOOP;
END $$;

COMMIT;
