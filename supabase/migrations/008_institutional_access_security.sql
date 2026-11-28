-- =============================================================================
-- 008_institutional_access_security.sql
-- Phase 5.5.4B.1 — Institutional employee assignment: security foundation
-- (DRAFT FOR REVIEW — NOT APPROVED FOR PRODUCTION)
-- =============================================================================
-- Requires 003, 004 and the deployed 007 (it reuses 007's
-- admin_invariant_lock() and admin_guard_caller()). Does not modify 007.
--
-- What it does (institutional tables only)
--   A. Serializes every institutional membership / grant write with the 007
--      advisory lock, taken FIRST, so authorization, position, status,
--      head_only and accepts_memberships are re-evaluated after waiting.
--   B. Revised guards, built from the RECOVERED applied 004 bodies (every 004
--      rule and message is kept; both stay SECURITY DEFINER; their trigger
--      bindings are unchanged):
--        institutional_memberships_guard()
--          + caller binding (recorded actor = auth.uid() when a JWT exists;
--            a JWT without a subject is refused via admin_guard_caller())
--          + created_by / created_at immutable
--        institutional_permission_grants_guard()
--          + caller binding
--          + grant identity (user_id, actor_key, permission_key) immutable
--          + grants only on ACTIVE memberships
--   C. New BEFORE DELETE guard on memberships and grants: with a caller, only
--      a globally active Administrator, never on their own access. Owner
--      context and FK cascades (auth.users deletion) are unchanged.
--   D. Revocation clears grants: a second trigger binds the UNCHANGED 004
--      function institutional_memberships_clear_grants() to
--      status -> 'revoked', so re-activating a membership never restores old
--      grants. (Suspension keeps grants; suspended memberships give no access.)
--   E. Catalogue serialization: a statement-level trigger on
--      institutional_permissions and institutional_actors takes the advisory
--      lock before any catalogue row changes (head_only and
--      accepts_memberships races, staging cases I1/I2/I8/I12).
--   F. (5.5.4B.1.1) Actor availability invariant: an actor cannot stop
--      accepting memberships while ANY membership of it exists (both
--      orderings, staging I13/I14). Nothing is deleted or revoked.
--   G. (5.5.4B.1.1) Grant rows are immutable: every UPDATE is refused, so
--      granted_by and granted_at keep the original attribution. Changes are
--      explicit DELETE (revoke) and INSERT (grant).
-- Not changed: 007, audit_access_change(), institutional_get_my_access(),
-- institutional_memberships_clear_grants(), institutional_permissions_clear_
-- reserved(), all administrative objects, every table, column, constraint,
-- index, RLS policy, grant, storage policy and data row. The migration
-- REFUSES to run if inconsistent institutional data exists; it never deletes.
-- No mutation RPC and no API-callable function is added.
--
-- Applying (owner, Supabase SQL Editor, only after explicit approval):
--   SET profile_match.migration_008_reviewed = 'yes';
--   -- then run this whole file in the same session (one transaction).
-- =============================================================================

BEGIN;
SET LOCAL lock_timeout = '5s';

-- -----------------------------------------------------------------------------
-- 0. Block concurrent writes to the institutional tables until COMMIT.
-- -----------------------------------------------------------------------------
LOCK TABLE public.institutional_actors, public.institutional_permissions,
           public.institutional_memberships, public.institutional_permission_grants
    IN SHARE ROW EXCLUSIVE MODE;

-- -----------------------------------------------------------------------------
-- 1. Preflight
-- -----------------------------------------------------------------------------
DO $preflight$
DECLARE
    owner_oid oid := (SELECT c.relowner FROM pg_catalog.pg_class c
                      WHERE c.oid = 'public.institutional_memberships'::regclass);
    rec record;
    n   int;
BEGIN
    IF coalesce(current_setting('profile_match.migration_008_reviewed', true), '') <> 'yes' THEN
        RAISE EXCEPTION 'Migration 008 not reviewed: SET profile_match.migration_008_reviewed = ''yes'' first';
    END IF;
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Run migration 008 under READ COMMITTED';
    END IF;
    IF pg_catalog.to_regprocedure('auth.uid()') IS NULL THEN
        RAISE EXCEPTION 'auth.uid() not found';
    END IF;

    -- 1a. Functions 008 replaces or relies on (004 recovered bodies, 007
    --     deployed helpers): exact body, language, return type, volatility,
    --     security, search_path, owner; no EXECUTE for API roles.
    FOR rec IN
        SELECT * FROM (VALUES
            ('public.institutional_memberships_guard()',          'd8da522cc358847d153246b3132b12e0', 'plpgsql', 'trigger', true,  'v', true),
            ('public.institutional_permission_grants_guard()',    '08bcac76c1d28f360df5a4f927f38ae7', 'plpgsql', 'trigger', true,  'v', true),
            ('public.institutional_memberships_clear_grants()',   'ac128b77f29b486688ae2ea2162a1f87', 'plpgsql', 'trigger', true,  'v', true),
            ('public.institutional_permissions_clear_reserved()', '24c603dd223042a20a9822ede401e64a', 'plpgsql', 'trigger', true,  'v', true),
            ('public.audit_access_change()',                      '9d651a8789f0ddf4f2096c476a998b34', 'plpgsql', 'trigger', true,  'v', true),
            ('public.is_active_administrator(uuid)',              '68874cb24022ea7fe79c074585f32b3f', 'sql',     'boolean', true,  's', true),
            ('public.admin_invariant_lock()',                     '94b78b1ca322aaf349c6575decf040db', 'plpgsql', 'void',    false, 'v', false),
            ('public.admin_guard_caller()',                       '184ee0517412f6eb7196c60d9a07684d', 'plpgsql', 'uuid',    false, 'v', true)
        ) AS v(sig, body_md5, lang, rettype, secdef, volatility, exact_config)
    LOOP
        IF pg_catalog.to_regprocedure(rec.sig) IS NULL THEN
            RAISE EXCEPTION 'Function % not found (is migration 007 applied?); inspect first', rec.sig;
        END IF;
        SELECT count(*) INTO n FROM pg_catalog.pg_proc p
        WHERE p.pronamespace = 'public'::regnamespace
          AND p.proname = split_part(split_part(rec.sig, '.', 2), '(', 1);
        IF n <> 1 THEN
            RAISE EXCEPTION 'Function % is overloaded; inspect first', rec.sig;
        END IF;
        IF NOT EXISTS (
            SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_language l ON l.oid = p.prolang
            WHERE p.oid = pg_catalog.to_regprocedure(rec.sig)
              AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g'))) = rec.body_md5
              AND l.lanname = rec.lang
              AND p.prorettype = rec.rettype::regtype
              AND p.prosecdef = rec.secdef
              AND p.provolatile::text = rec.volatility
              AND (CASE WHEN rec.exact_config THEN p.proconfig = ARRAY['search_path=""']
                        ELSE 'search_path=""' = ANY (p.proconfig) END)
              AND p.proowner = owner_oid) THEN
            RAISE EXCEPTION '% differs from the recovered 004 / deployed 007 definition; inspect first', rec.sig;
        END IF;
        IF has_function_privilege('anon', rec.sig, 'EXECUTE')
           OR has_function_privilege('authenticated', rec.sig, 'EXECUTE')
           OR has_function_privilege('service_role', rec.sig, 'EXECUTE') THEN
            RAISE EXCEPTION 'API roles can execute %; inspect first', rec.sig;
        END IF;
    END LOOP;
    -- The self-lookup must be unchanged (it stays executable by authenticated).
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                   WHERE p.oid = 'public.institutional_get_my_access()'::regprocedure
                     AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g'))) = '276f428e9afd20400c597a69dcee16a7'
                     AND p.prosecdef) THEN
        RAISE EXCEPTION 'institutional_get_my_access() differs from 004; inspect first';
    END IF;

    -- 1b. Tables: same owner, RLS enabled and not forced, no API privileges.
    FOR rec IN
        SELECT c.oid, c.relname, c.relowner, c.relrowsecurity, c.relforcerowsecurity
        FROM pg_catalog.pg_class c
        WHERE c.oid IN ('public.institutional_actors'::regclass, 'public.institutional_permissions'::regclass,
                        'public.institutional_memberships'::regclass, 'public.institutional_permission_grants'::regclass,
                        'public.audit_logs'::regclass)
    LOOP
        IF rec.relowner <> owner_oid OR NOT rec.relrowsecurity OR rec.relforcerowsecurity THEN
            RAISE EXCEPTION 'Table % owner/RLS differs from 004; inspect first', rec.relname;
        END IF;
        IF has_table_privilege('anon', rec.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR has_table_privilege('authenticated', rec.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR has_table_privilege('service_role', rec.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') THEN
            RAISE EXCEPTION 'API roles hold privileges on %; inspect first', rec.relname;
        END IF;
    END LOOP;

    -- 1c. Constraints and foreign keys (column lists and delete actions;
    --     c = CASCADE, r = RESTRICT, a = NO ACTION).
    SELECT count(*) INTO n FROM (VALUES
        ('public.institutional_memberships',       'institutional_memberships_pkey',             'p'),
        ('public.institutional_memberships',       'institutional_memberships_position_check',   'c'),
        ('public.institutional_memberships',       'institutional_memberships_status_check',     'c'),
        ('public.institutional_memberships',       'institutional_memberships_not_self_created', 'c'),
        ('public.institutional_memberships',       'institutional_memberships_not_self_updated', 'c'),
        ('public.institutional_permission_grants', 'institutional_permission_grants_pkey',       'p'),
        ('public.institutional_permission_grants', 'institutional_permission_grants_not_self',   'c'),
        ('public.institutional_permissions',       'institutional_permissions_pkey',             'p'),
        ('public.institutional_permissions',       'institutional_permissions_actor_prefix',     'c'),
        ('public.institutional_actors',            'institutional_actors_pkey',                  'p')
    ) AS v(tbl, conname, contype)
    WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint c
                      WHERE c.conrelid = v.tbl::regclass AND c.conname = v.conname
                        AND c.contype::text = v.contype AND c.convalidated);
    IF n <> 0 THEN
        RAISE EXCEPTION '% required constraint(s) missing; inspect first', n;
    END IF;
    SELECT count(*) INTO n FROM (VALUES
        ('public.institutional_memberships',       ARRAY['user_id']::name[],                      'auth.users',                           'c'),
        ('public.institutional_memberships',       ARRAY['actor_key']::name[],                    'public.institutional_actors',          'a'),
        ('public.institutional_permission_grants', ARRAY['user_id', 'actor_key']::name[],         'public.institutional_memberships',     'c'),
        ('public.institutional_permission_grants', ARRAY['permission_key', 'actor_key']::name[],  'public.institutional_permissions',     'r')
    ) AS v(tbl, cols, ref, del)
    WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_constraint c
        WHERE c.contype = 'f' AND c.conrelid = v.tbl::regclass AND c.confrelid = v.ref::regclass
          AND c.confdeltype::text = v.del AND c.convalidated
          AND (SELECT array_agg(a.attname ORDER BY k.ord)
               FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
               JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = k.attnum) = v.cols);
    IF n <> 0 THEN
        RAISE EXCEPTION '% required foreign key(s) missing or with a different delete action; inspect first', n;
    END IF;

    -- 1d. Triggers on the four institutional tables: exactly the 004 set.
    --     tgtype bits: 1 ROW, 2 BEFORE, 4 INSERT, 8 DELETE, 16 UPDATE, 32 TRUNCATE.
    CREATE TEMP TABLE pm_008_expected_triggers (tbl regclass, tgname name, fn regprocedure,
                                               tgtype int, has_when boolean, cols name[]) ON COMMIT DROP;
    INSERT INTO pm_008_expected_triggers VALUES
        ('public.institutional_memberships',       'institutional_memberships_guard',          'public.institutional_memberships_guard()',          23, false, '{}'),
        ('public.institutional_memberships',       'institutional_memberships_clear_grants',   'public.institutional_memberships_clear_grants()',   17, true,  '{position}'),
        ('public.institutional_memberships',       'audit_institutional_memberships',          'public.audit_access_change()',                      29, false, '{}'),
        ('public.institutional_permission_grants', 'institutional_permission_grants_guard',    'public.institutional_permission_grants_guard()',    23, false, '{}'),
        ('public.institutional_permission_grants', 'audit_institutional_permission_grants',    'public.audit_access_change()',                      29, false, '{}'),
        ('public.institutional_permissions',       'institutional_permissions_clear_reserved', 'public.institutional_permissions_clear_reserved()', 17, true,  '{head_only}');
    SELECT count(*) INTO n FROM pm_008_expected_triggers e
    WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_trigger t
        WHERE t.tgrelid = e.tbl AND t.tgname = e.tgname AND NOT t.tgisinternal
          AND t.tgfoid = e.fn AND t.tgtype = e.tgtype AND t.tgenabled = 'O'
          AND (t.tgqual IS NOT NULL) = e.has_when
          AND coalesce((SELECT array_agg(a.attname ORDER BY a.attname)
                        FROM unnest(t.tgattr::int2[]) k
                        JOIN pg_catalog.pg_attribute a ON a.attrelid = t.tgrelid AND a.attnum = k),
                       '{}') = e.cols);
    IF n <> 0 THEN
        RAISE EXCEPTION '% expected 004 trigger(s) missing, disabled or bound differently; inspect first', n;
    END IF;
    SELECT count(*) INTO n FROM pg_catalog.pg_trigger t
    WHERE NOT t.tgisinternal
      AND t.tgrelid IN ('public.institutional_actors'::regclass, 'public.institutional_permissions'::regclass,
                        'public.institutional_memberships'::regclass, 'public.institutional_permission_grants'::regclass)
      AND NOT EXISTS (SELECT 1 FROM pm_008_expected_triggers e WHERE e.tbl = t.tgrelid AND e.tgname = t.tgname);
    IF n <> 0 THEN
        RAISE EXCEPTION '% unexpected trigger(s) on the institutional tables (008 already applied?); inspect first', n;
    END IF;
    IF pg_catalog.to_regprocedure('public.institutional_access_delete_guard()') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.institutional_catalogue_lock()') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.institutional_actors_guard()') IS NOT NULL THEN
        RAISE EXCEPTION 'A function introduced by 008 already exists; inspect first';
    END IF;

    -- 1e. Catalogues exactly as seeded by 004 (keys, flags, actors).
    IF (SELECT array_agg(a.key || ':' || a.accepts_memberships::text ORDER BY a.key) FROM public.institutional_actors a)
       IS DISTINCT FROM ARRAY['industry_liaison:true', 'industry_partner:false', 'innovation_center:true', 'management:true'] THEN
        RAISE EXCEPTION 'institutional_actors differs from the 004 seed; inspect first';
    END IF;
    IF (SELECT array_agg(p.key ORDER BY p.key) FROM public.institutional_permissions p) IS DISTINCT FROM ARRAY[
        'industry_liaison.employees.view', 'industry_liaison.engagement.update', 'industry_liaison.engagement.view',
        'industry_liaison.matches.view', 'industry_liaison.outreach.approve', 'industry_liaison.outreach.draft',
        'industry_liaison.outreach.review', 'industry_liaison.outreach.send', 'industry_liaison.partners.view',
        'industry_liaison.reports.view', 'innovation_center.employees.view', 'innovation_center.inventions.view',
        'innovation_center.matches.approve', 'innovation_center.matches.review', 'innovation_center.matches.view',
        'innovation_center.portfolio.view', 'innovation_center.profiles.approve', 'innovation_center.profiles.reject',
        'innovation_center.profiles.request_correction', 'innovation_center.profiles.review', 'innovation_center.reports.view',
        'management.analytics.view', 'management.employees.view', 'management.overview.view', 'management.performance.view',
        'management.portfolio.view', 'management.reports.export', 'management.reports.view']::text[] THEN
        RAISE EXCEPTION 'institutional_permissions does not contain exactly the 28 keys of 004; inspect first';
    END IF;
    IF (SELECT array_agg(p.key ORDER BY p.key) FROM public.institutional_permissions p WHERE p.head_only) IS DISTINCT FROM ARRAY[
        'industry_liaison.employees.view', 'industry_liaison.outreach.approve', 'industry_liaison.outreach.send',
        'innovation_center.employees.view', 'innovation_center.matches.approve', 'innovation_center.profiles.approve',
        'innovation_center.profiles.reject', 'management.employees.view', 'management.performance.view',
        'management.reports.export']::text[] THEN
        RAISE EXCEPTION 'institutional_permissions head_only flags differ from 004 (and from the application registry); inspect first';
    END IF;

    -- 1f. Data consistency: REPORT and REFUSE, never delete.
    SELECT count(*) INTO n FROM public.institutional_permission_grants g
    JOIN public.institutional_permissions p ON p.key = g.permission_key WHERE p.head_only;
    IF n <> 0 THEN
        RAISE EXCEPTION '% explicit grant(s) of Head-only permissions exist; review and remove them deliberately (nothing was changed)', n;
    END IF;
    SELECT count(*) INTO n FROM public.institutional_permission_grants g
    JOIN public.institutional_memberships m ON m.user_id = g.user_id AND m.actor_key = g.actor_key
    WHERE m.position <> 'employee';
    IF n <> 0 THEN
        RAISE EXCEPTION '% explicit grant(s) on Head memberships exist; review and remove them deliberately (nothing was changed)', n;
    END IF;
    SELECT count(*) INTO n FROM public.institutional_permission_grants g
    JOIN public.institutional_memberships m ON m.user_id = g.user_id AND m.actor_key = g.actor_key
    WHERE m.status = 'revoked';
    IF n <> 0 THEN
        RAISE EXCEPTION '% explicit grant(s) on revoked memberships exist; review and remove them deliberately (nothing was changed)', n;
    END IF;
    SELECT count(*) INTO n FROM public.institutional_memberships m
    JOIN public.institutional_actors a ON a.key = m.actor_key WHERE NOT a.accepts_memberships;
    IF n <> 0 THEN
        RAISE EXCEPTION '% membership(s) in actors that do not accept memberships exist; inspect first (nothing was changed)', n;
    END IF;

    -- 1g. The 007 last-Administrator invariant must hold.
    IF NOT EXISTS (SELECT 1 FROM public.admin_accounts a WHERE public.is_active_administrator(a.user_id)) THEN
        RAISE EXCEPTION 'No globally active Administrator exists; resolve before applying 008';
    END IF;
END
$preflight$;

-- -----------------------------------------------------------------------------
-- 2. institutional_memberships_guard: recovered 004 behaviour + lock first +
--    caller binding + immutable creation attribution. Stays SECURITY DEFINER.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.institutional_memberships_guard()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    acting UUID;
    caller UUID;
BEGIN
    -- Serialize BEFORE any authorization or consistency decision.
    PERFORM public.admin_invariant_lock();
    caller := public.admin_guard_caller();

    IF TG_OP = 'UPDATE' AND (NEW.user_id <> OLD.user_id OR NEW.actor_key <> OLD.actor_key) THEN
        RAISE EXCEPTION 'Membership user and actor cannot be changed' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'UPDATE' AND (NEW.created_by IS DISTINCT FROM OLD.created_by
                             OR NEW.created_at IS DISTINCT FROM OLD.created_at) THEN
        RAISE EXCEPTION 'Membership creation attribution cannot be changed' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.institutional_actors x
                   WHERE x.key = NEW.actor_key AND x.accepts_memberships) THEN
        RAISE EXCEPTION 'Actor % does not accept memberships', NEW.actor_key USING ERRCODE = '23514';
    END IF;
    acting := CASE WHEN TG_OP = 'INSERT' THEN NEW.created_by ELSE NEW.updated_by END;
    IF NOT public.is_active_administrator(acting) THEN
        RAISE EXCEPTION 'Only an active Administrator can change institutional memberships'
            USING ERRCODE = '42501';
    END IF;
    IF caller IS NOT NULL AND acting IS DISTINCT FROM caller THEN
        RAISE EXCEPTION 'Recorded actor must be the authenticated caller' USING ERRCODE = '42501';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        NEW.updated_at := now();
    END IF;
    RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 3. institutional_permission_grants_guard: recovered 004 behaviour + lock
--    first + caller binding + immutable identity + active membership.
--    Stays SECURITY DEFINER.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.institutional_permission_grants_guard()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    caller UUID;
BEGIN
    -- Serialize: a grant cannot commit against a concurrent promotion,
    -- revocation, head_only change or the grantor's restriction.
    PERFORM public.admin_invariant_lock();
    caller := public.admin_guard_caller();

    IF TG_OP = 'UPDATE' AND (NEW.user_id IS DISTINCT FROM OLD.user_id
                             OR NEW.actor_key IS DISTINCT FROM OLD.actor_key
                             OR NEW.permission_key IS DISTINCT FROM OLD.permission_key) THEN
        RAISE EXCEPTION 'Permission grant identity cannot be changed' USING ERRCODE = '23514';
    END IF;
    -- Grants are immutable: granted_by / granted_at keep the original
    -- attribution. No legitimate UPDATE exists (no FK cascade updates grants);
    -- replacements are explicit DELETE + INSERT.
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'Permission grants cannot be modified; revoke and grant instead' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.institutional_memberships m
                   WHERE m.user_id = NEW.user_id AND m.actor_key = NEW.actor_key
                     AND m.position = 'employee') THEN
        RAISE EXCEPTION 'Permissions are assigned to Employees only; Heads receive them automatically'
            USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.institutional_memberships m
                   WHERE m.user_id = NEW.user_id AND m.actor_key = NEW.actor_key
                     AND m.status = 'active') THEN
        RAISE EXCEPTION 'Permissions can only be granted on active memberships' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (SELECT 1 FROM public.institutional_permissions p
               WHERE p.key = NEW.permission_key AND p.head_only) THEN
        RAISE EXCEPTION 'Permission % is reserved for Heads', NEW.permission_key USING ERRCODE = '23514';
    END IF;
    IF NOT public.is_active_administrator(NEW.granted_by) THEN
        RAISE EXCEPTION 'Only an active Administrator can grant permissions' USING ERRCODE = '42501';
    END IF;
    IF caller IS NOT NULL AND NEW.granted_by IS DISTINCT FROM caller THEN
        RAISE EXCEPTION 'Recorded grantor must be the authenticated caller' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 4. Removal guard (BEFORE DELETE) for memberships and grants.
--    Owner context (caller NULL) unchanged: FK cascades from auth.users and
--    the 004 clean-up triggers keep working. With a caller: only a globally
--    active Administrator, and never on their own institutional access.
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.institutional_access_delete_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
    caller uuid;
BEGIN
    PERFORM public.admin_invariant_lock();
    caller := public.admin_guard_caller();
    IF caller IS NOT NULL THEN
        IF NOT public.is_active_administrator(caller) THEN
            RAISE EXCEPTION 'Only an active Administrator can remove institutional access'
                USING ERRCODE = '42501';
        END IF;
        IF caller = OLD.user_id THEN
            RAISE EXCEPTION 'Administrators cannot remove their own institutional access'
                USING ERRCODE = '42501';
        END IF;
    END IF;
    RETURN OLD;
END;
$function$;

CREATE TRIGGER institutional_memberships_delete_guard
BEFORE DELETE ON public.institutional_memberships
FOR EACH ROW EXECUTE FUNCTION public.institutional_access_delete_guard();

CREATE TRIGGER institutional_permission_grants_delete_guard
BEFORE DELETE ON public.institutional_permission_grants
FOR EACH ROW EXECUTE FUNCTION public.institutional_access_delete_guard();

-- -----------------------------------------------------------------------------
-- 5. Revocation clears grants (reuses the UNCHANGED 004 clean-up function).
--    Re-activating a revoked membership therefore restores no old grant.
-- -----------------------------------------------------------------------------
CREATE TRIGGER institutional_memberships_clear_grants_on_revoke
AFTER UPDATE OF status ON public.institutional_memberships
FOR EACH ROW WHEN (NEW.status = 'revoked' AND OLD.status <> 'revoked')
EXECUTE FUNCTION public.institutional_memberships_clear_grants();

-- -----------------------------------------------------------------------------
-- 6. Catalogue serialization (statement level, before any catalogue row).
--    Same design as 007's admin_permissions_catalogue_lock.
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.institutional_catalogue_lock()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
    PERFORM public.admin_invariant_lock();
    RETURN NULL;
END;
$function$;

CREATE TRIGGER institutional_permissions_catalogue_lock
BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.institutional_permissions
FOR EACH STATEMENT EXECUTE FUNCTION public.institutional_catalogue_lock();

CREATE TRIGGER institutional_actors_catalogue_lock
BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.institutional_actors
FOR EACH STATEMENT EXECUTE FUNCTION public.institutional_catalogue_lock();

-- -----------------------------------------------------------------------------
-- 6b. Actor availability invariant (5.5.4B.1.1): accepts_memberships may only
--     become false when the actor has NO memberships (any status). Runs after
--     the statement-level lock above, so it sees every committed membership
--     (assignment-first ordering, I13). Existing memberships are never
--     deleted or revoked automatically.
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.institutional_actors_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
    PERFORM public.admin_invariant_lock();
    IF EXISTS (SELECT 1 FROM public.institutional_memberships m WHERE m.actor_key = OLD.key) THEN
        RAISE EXCEPTION 'Actor % still has memberships; remove them before disabling it', OLD.key
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$function$;

CREATE TRIGGER institutional_actors_guard
BEFORE UPDATE OF accepts_memberships ON public.institutional_actors
FOR EACH ROW WHEN (OLD.accepts_memberships AND NOT NEW.accepts_memberships)
EXECUTE FUNCTION public.institutional_actors_guard();

-- -----------------------------------------------------------------------------
-- 7. Privileges: internal only.
-- -----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.institutional_access_delete_guard(),
                       public.institutional_catalogue_lock(),
                       public.institutional_actors_guard(),
                       public.institutional_memberships_guard(),
                       public.institutional_permission_grants_guard()
    FROM PUBLIC, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 8. Postconditions
-- -----------------------------------------------------------------------------
DO $verify$
DECLARE
    owner_oid oid := (SELECT c.relowner FROM pg_catalog.pg_class c
                      WHERE c.oid = 'public.institutional_memberships'::regclass);
    rec record;
    r   text;
    n   int;
BEGIN
    FOR rec IN
        SELECT * FROM (VALUES
            ('public.institutional_memberships_guard()',       true),
            ('public.institutional_permission_grants_guard()', true),
            ('public.institutional_access_delete_guard()',     true),
            ('public.institutional_catalogue_lock()',          false),
            ('public.institutional_actors_guard()',            true)
        ) AS v(sig, secdef)
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                       WHERE p.oid = rec.sig::regprocedure AND p.prosecdef = rec.secdef
                         AND p.proowner = owner_oid AND p.proconfig = ARRAY['search_path=""']) THEN
            RAISE EXCEPTION '% security context, owner or search_path differs from the design', rec.sig;
        END IF;
        FOREACH r IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
            IF has_function_privilege(r, rec.sig, 'EXECUTE') THEN
                RAISE EXCEPTION 'Role % can execute %', r, rec.sig;
            END IF;
        END LOOP;
        IF EXISTS (SELECT 1 FROM pg_catalog.pg_proc p,
                          aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
                   WHERE p.oid = rec.sig::regprocedure AND x.grantee = 0 AND x.privilege_type = 'EXECUTE') THEN
            RAISE EXCEPTION 'PUBLIC can execute %', rec.sig;
        END IF;
    END LOOP;

    -- Unchanged shared functions.
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = 'public.audit_access_change()'::regprocedure
                   AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g'))) = '9d651a8789f0ddf4f2096c476a998b34')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = 'public.institutional_memberships_clear_grants()'::regprocedure
                   AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g'))) = 'ac128b77f29b486688ae2ea2162a1f87')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = 'public.institutional_permissions_clear_reserved()'::regprocedure
                   AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g'))) = '24c603dd223042a20a9822ede401e64a')
       OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p WHERE p.oid = 'public.institutional_get_my_access()'::regprocedure
                   AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g'))) = '276f428e9afd20400c597a69dcee16a7') THEN
        RAISE EXCEPTION 'A shared function that 008 must not change was modified';
    END IF;

    -- New triggers: exact binding, timing, events, enabled.
    SELECT count(*) INTO n FROM (VALUES
        ('public.institutional_memberships',       'institutional_memberships_delete_guard',           'public.institutional_access_delete_guard()',        11, false, '{}'::name[]),
        ('public.institutional_permission_grants', 'institutional_permission_grants_delete_guard',     'public.institutional_access_delete_guard()',        11, false, '{}'::name[]),
        ('public.institutional_memberships',       'institutional_memberships_clear_grants_on_revoke', 'public.institutional_memberships_clear_grants()',   17, true,  '{status}'::name[]),
        ('public.institutional_permissions',       'institutional_permissions_catalogue_lock',         'public.institutional_catalogue_lock()',             62, false, '{}'::name[]),
        ('public.institutional_actors',            'institutional_actors_catalogue_lock',              'public.institutional_catalogue_lock()',             62, false, '{}'::name[]),
        -- row level: ROW 1 + BEFORE 2 + UPDATE 16, OF accepts_memberships, WHEN true -> false
        ('public.institutional_actors',            'institutional_actors_guard',                       'public.institutional_actors_guard()',               19, true,  '{accepts_memberships}'::name[])
    ) AS v(tbl, tgname, fn, tgtype, has_when, cols)
    WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_trigger t
        WHERE t.tgrelid = v.tbl::regclass AND t.tgname = v.tgname AND NOT t.tgisinternal
          AND t.tgfoid = v.fn::regprocedure AND t.tgtype = v.tgtype AND t.tgenabled = 'O'
          AND (t.tgqual IS NOT NULL) = v.has_when
          AND coalesce((SELECT array_agg(a.attname ORDER BY a.attname)
                        FROM unnest(t.tgattr::int2[]) k
                        JOIN pg_catalog.pg_attribute a ON a.attrelid = t.tgrelid AND a.attnum = k),
                       '{}') = v.cols);
    IF n <> 0 THEN
        RAISE EXCEPTION '% new trigger(s) missing or bound differently', n;
    END IF;
    IF (SELECT count(*) FROM pg_catalog.pg_trigger t
        WHERE NOT t.tgisinternal
          AND t.tgrelid IN ('public.institutional_actors'::regclass, 'public.institutional_permissions'::regclass,
                            'public.institutional_memberships'::regclass, 'public.institutional_permission_grants'::regclass)) <> 12 THEN
        RAISE EXCEPTION 'Expected exactly 12 triggers on the institutional tables (6 from 004 + 6 from 008)';
    END IF;

    -- Catalogues and data unchanged and consistent.
    IF (SELECT count(*) FROM public.institutional_permissions) <> 28
       OR (SELECT count(*) FROM public.institutional_permissions WHERE head_only) <> 10
       OR (SELECT count(*) FROM public.institutional_actors) <> 4 THEN
        RAISE EXCEPTION 'Institutional catalogues changed';
    END IF;
    IF EXISTS (SELECT 1 FROM public.institutional_permission_grants g
               JOIN public.institutional_memberships m ON m.user_id = g.user_id AND m.actor_key = g.actor_key
               JOIN public.institutional_permissions p ON p.key = g.permission_key
               WHERE p.head_only OR m.position <> 'employee' OR m.status = 'revoked') THEN
        RAISE EXCEPTION 'An invalid institutional grant exists after migration';
    END IF;
    IF EXISTS (SELECT 1 FROM public.institutional_memberships m
               JOIN public.institutional_actors a ON a.key = m.actor_key WHERE NOT a.accepts_memberships) THEN
        RAISE EXCEPTION 'A membership in a non-accepting actor exists after migration';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.admin_accounts a WHERE public.is_active_administrator(a.user_id)) THEN
        RAISE EXCEPTION 'Administrator invariant violated after migration';
    END IF;
END
$verify$;

COMMIT;

-- =============================================================================
-- POST-MIGRATION VERIFICATION (read-only)
-- =============================================================================
-- W1 public functions: production 26 (after 007) + 3 = 29.
-- W2 triggers on the institutional tables (expect 12):
--    SELECT c.relname, t.tgname, t.tgenabled FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
--     WHERE NOT t.tgisinternal AND c.relname IN ('institutional_actors','institutional_permissions',
--           'institutional_memberships','institutional_permission_grants') ORDER BY 1, 2;
-- W3 no invalid institutional grant (must return no rows):
--    SELECT g.* FROM public.institutional_permission_grants g
--      JOIN public.institutional_memberships m ON m.user_id = g.user_id AND m.actor_key = g.actor_key
--      JOIN public.institutional_permissions p ON p.key = g.permission_key
--     WHERE p.head_only OR m.position <> 'employee' OR m.status = 'revoked';
-- W4 Administrator invariant: SELECT count(*) FROM public.admin_accounts a
--      WHERE public.is_active_administrator(a.user_id);   -- expect >= 1
-- ROLLBACK (owner approval): rollback_008.sql in phase_5_5_4B_1_review.zip.
-- =============================================================================
