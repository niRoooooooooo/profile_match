-- =============================================================================
-- 007_administrator_invariant_and_audit.sql
-- Phase 5.5.4A.1 — Administrator Security Foundation   (CORRECTED DRAFT, NOT APPLIED)
-- =============================================================================
-- Supersedes the Phase 5.5.1 and Phase 5.5.4A drafts of this file (neither was
-- ever applied). Requires 003 and 004. Independent of 005 and 006.
--
-- What it does
--   A. Transaction-safe invariant: at least one GLOBALLY active Administrator
--      (admin_accounts.role = 'administrator', status = 'active', no non-active
--      user_account_status row) remains after every write to admin_accounts
--      or user_account_status, including concurrent writes and auth.users
--      deletion cascades. There is NO bypass switch.
--   B. Revised guards, built from the RECOVERED applied 003/004 bodies:
--        admin_accounts_guard()           stays SECURITY INVOKER
--        admin_permission_grants_guard()  stays SECURITY INVOKER
--        user_account_status_guard()      stays SECURITY DEFINER
--      Trigger bindings, timing and events of these three are NOT changed.
--   C. New BEFORE DELETE guards on admin_permission_grants and
--      user_account_status (revocation / restoration safeguards).
--   D. Audit triggers on admin_accounts and admin_permission_grants that reuse
--      the deployed audit_access_change() UNCHANGED.
--   E. (Phase 5.5.4A.3) Permission-catalogue serialization: a BEFORE ... FOR
--      EACH STATEMENT trigger on admin_permissions takes the same advisory
--      lock before any catalogue row is touched, so reserving a key can no
--      longer race with a grant of that key (staging case C15). The 003
--      clean-up trigger admin_permissions_clear_reserved() is unchanged.
-- Not changed: audit_access_change(), admin_permissions_clear_reserved(),
-- every institutional function and trigger, every table, column, constraint,
-- index, RLS policy, storage policy and data row (the migration REFUSES to run
-- if an invalid explicit grant of a reserved key exists; it never deletes one).
--
-- Applying (owner, Supabase SQL Editor, only after the staging run passes):
--   SET profile_match.migration_007_reviewed = 'yes';
--   -- then run this whole file in the same session (one transaction).
-- =============================================================================
--
-- CALLER MODEL (public.admin_guard_caller)
--   * No JWT context at all (SQL Editor, owner maintenance, Supabase Auth's own
--     connection deleting a user): caller = NULL -> owner semantics exactly as
--     in 003/004 (NULL recorded actor allowed in admin_accounts for bootstrap).
--   * JWT context with a subject (PostgREST RPC by a signed-in user):
--     caller = auth.uid(); every recorded actor must equal the caller, a NULL
--     recorded actor is refused, and the caller must be a globally active
--     Administrator.
--   * JWT context WITHOUT a subject (anon, service_role): refused (42501).
--     The secret-key backend therefore can never act as "owner".
--
-- CONCURRENCY DESIGN
--   * One transaction-scoped advisory lock (bigint key 5501001) serializes
--     every write to admin_accounts, admin_permission_grants and
--     user_account_status. It is the FIRST action of each BEFORE ROW guard,
--     before any authorization or invariant decision, and is held until
--     COMMIT/ROLLBACK. Re-acquisition in the same transaction never blocks.
--   * Writes are accepted only under READ COMMITTED (checked BEFORE waiting;
--     otherwise 40001). There, every statement of a VOLATILE PL/pgSQL
--     function takes a new snapshot, so all checks made after the lock see
--     everything the previous holder committed: authorization and the
--     invariant are re-evaluated after waiting.
--   * The wait is bounded: lock_timeout 5s inside admin_invariant_lock()
--     (55P03, retryable).
--   * Lock order inside one statement: row lock / index entry, then the
--     advisory lock. Across statements a cycle is possible (T1 holds the
--     advisory lock and needs a row T2 holds while T2 waits for the advisory
--     lock); PostgreSQL aborts one transaction with 40P01. Mutation RPCs must
--     call public.admin_invariant_lock() BEFORE touching any row.
--   * These properties are a DESIGN. They are not proven until the staging
--     concurrency procedure has been executed on PostgreSQL.
--
-- DATABASE vs FUTURE MUTATION RPC RESPONSIBILITIES: read.md §30.
-- =============================================================================

BEGIN;
SET LOCAL lock_timeout = '5s';

-- -----------------------------------------------------------------------------
-- 0. Block concurrent writes for the whole migration, so nothing can change
--    between the preflight and COMMIT. Reads stay possible. Fails after 5s
--    (55P03) if a writer holds the tables; simply re-run later.
-- -----------------------------------------------------------------------------
LOCK TABLE public.admin_accounts, public.admin_permission_grants,
           public.admin_permissions, public.user_account_status
    IN SHARE ROW EXCLUSIVE MODE;

-- -----------------------------------------------------------------------------
-- 1. Preflight
-- -----------------------------------------------------------------------------
DO $preflight$
DECLARE
    owner_oid oid := (SELECT c.relowner FROM pg_catalog.pg_class c
                      WHERE c.oid = 'public.admin_accounts'::regclass);
    rec record;
    n   int;
BEGIN
    IF coalesce(current_setting('profile_match.migration_007_reviewed', true), '') <> 'yes' THEN
        RAISE EXCEPTION 'Migration 007 not reviewed: SET profile_match.migration_007_reviewed = ''yes'' first';
    END IF;
    IF current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Run migration 007 under READ COMMITTED';
    END IF;
    IF pg_catalog.to_regprocedure('auth.uid()') IS NULL THEN
        RAISE EXCEPTION 'auth.uid() not found';
    END IF;

    -- 1a. Functions 007 replaces or relies on: exact body, signature,
    --     language, return type, volatility, security context, search_path,
    --     owner and privileges (003/004 revoked EXECUTE from every API role).
    FOR rec IN
        SELECT * FROM (VALUES
            ('public.admin_accounts_guard()',             'f5f59759ccd76c91693b08ade09a510a', 'plpgsql', 'trigger', false, 'v'),
            ('public.admin_permission_grants_guard()',    '2ebabbea5bda8f68979b9ba6c264d033', 'plpgsql', 'trigger', false, 'v'),
            ('public.admin_accounts_clear_grants()',      '768486e8187c33f34749df5dcbaa46a3', 'plpgsql', 'trigger', false, 'v'),
            ('public.admin_permissions_clear_reserved()', 'd9555fd92ccfd0c1d5b5f1473110f54b', 'plpgsql', 'trigger', false, 'v'),
            ('public.user_account_status_guard()',        'a508022936c24d37820a95dfb385c0a9', 'plpgsql', 'trigger', true,  'v'),
            ('public.audit_access_change()',              '9d651a8789f0ddf4f2096c476a998b34', 'plpgsql', 'trigger', true,  'v'),
            ('public.audit_logs_append_only()',           '6e8c19503f0a3d5083d486dbcc19d522', 'plpgsql', 'trigger', false, 'v'),
            ('public.is_active_administrator(uuid)',      '68874cb24022ea7fe79c074585f32b3f', 'sql',     'boolean', true,  's')
        ) AS v(sig, body_md5, lang, rettype, secdef, volatility)
    LOOP
        IF pg_catalog.to_regprocedure(rec.sig) IS NULL THEN
            RAISE EXCEPTION 'Function % not found; inspect first', rec.sig;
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
              AND p.proconfig = ARRAY['search_path=""']
              AND p.proowner = owner_oid) THEN
            RAISE EXCEPTION '% differs from the recovered 003/004 definition (body, language, return type, volatility, security, search_path or owner); inspect first', rec.sig;
        END IF;
        IF has_function_privilege('anon', rec.sig, 'EXECUTE')
           OR has_function_privilege('authenticated', rec.sig, 'EXECUTE')
           OR has_function_privilege('service_role', rec.sig, 'EXECUTE') THEN
            RAISE EXCEPTION 'API roles can execute %; inspect first', rec.sig;
        END IF;
    END LOOP;

    -- 1b. Tables: same owner, RLS enabled and not forced, no API privileges.
    FOR rec IN
        SELECT c.oid, c.relname, c.relowner, c.relrowsecurity, c.relforcerowsecurity
        FROM pg_catalog.pg_class c
        WHERE c.oid IN ('public.admin_accounts'::regclass, 'public.admin_permission_grants'::regclass,
                        'public.admin_permissions'::regclass, 'public.user_account_status'::regclass,
                        'public.audit_logs'::regclass)
    LOOP
        IF rec.relowner <> owner_oid OR NOT rec.relrowsecurity OR rec.relforcerowsecurity THEN
            RAISE EXCEPTION 'Table % owner/RLS differs from 003/004; inspect first', rec.relname;
        END IF;
        IF has_table_privilege('anon', rec.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR has_table_privilege('authenticated', rec.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR has_table_privilege('service_role', rec.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') THEN
            RAISE EXCEPTION 'API roles hold privileges on %; inspect first', rec.relname;
        END IF;
    END LOOP;

    -- 1c. Constraints the guards rely on.
    SELECT count(*) INTO n FROM (VALUES
        ('public.admin_accounts',          'admin_accounts_pkey',                        'p'),
        ('public.admin_accounts',          'admin_accounts_role_check',                  'c'),
        ('public.admin_accounts',          'admin_accounts_status_check',                'c'),
        ('public.admin_accounts',          'admin_accounts_not_self_created',            'c'),
        ('public.admin_accounts',          'admin_accounts_not_self_updated',            'c'),
        ('public.admin_permission_grants', 'admin_permission_grants_pkey',               'p'),
        ('public.admin_permission_grants', 'admin_permission_grants_not_self_granted',   'c'),
        ('public.user_account_status',     'user_account_status_pkey',                   'p'),
        ('public.user_account_status',     'user_account_status_status_check',           'c'),
        ('public.user_account_status',     'user_account_status_not_self',               'c')
    ) AS v(tbl, conname, contype)
    WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint c
                      WHERE c.conrelid = v.tbl::regclass AND c.conname = v.conname
                        AND c.contype::text = v.contype AND c.convalidated);
    IF n <> 0 THEN
        RAISE EXCEPTION '% required constraint(s) missing; inspect first', n;
    END IF;

    -- Single-column foreign keys with their delete actions
    -- (c = CASCADE, n = SET NULL, r = RESTRICT).
    SELECT count(*) INTO n FROM (VALUES
        ('public.admin_accounts',          'user_id',        'auth.users',             'c'),
        ('public.admin_accounts',          'created_by',     'auth.users',             'n'),
        ('public.admin_accounts',          'updated_by',     'auth.users',             'n'),
        ('public.admin_permission_grants', 'user_id',        'public.admin_accounts',  'c'),
        ('public.admin_permission_grants', 'permission_key', 'public.admin_permissions','r'),
        ('public.admin_permission_grants', 'granted_by',     'auth.users',             'n'),
        ('public.user_account_status',     'user_id',        'auth.users',             'c')
    ) AS v(tbl, col, ref, del)
    WHERE NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_constraint c
        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
        WHERE c.contype = 'f' AND c.conrelid = v.tbl::regclass AND cardinality(c.conkey) = 1
          AND a.attname = v.col AND c.confrelid = v.ref::regclass AND c.confdeltype::text = v.del
          AND c.convalidated);
    IF n <> 0 THEN
        RAISE EXCEPTION '% required foreign key(s) missing or with a different delete action; inspect first', n;
    END IF;

    -- 1d. Triggers: exact set on the four administrative tables; presence on
    --     the others. tgtype bits: 1 ROW, 2 BEFORE, 4 INSERT, 8 DELETE,
    --     16 UPDATE, 32 TRUNCATE. All must be enabled ('O').
    CREATE TEMP TABLE pm_007_expected_triggers (tbl regclass, tgname name, fn regprocedure,
                                               tgtype int, has_when boolean, cols name[]) ON COMMIT DROP;
    INSERT INTO pm_007_expected_triggers VALUES
        ('public.admin_accounts',          'admin_accounts_guard',             'public.admin_accounts_guard()',             31, false, '{}'),
        ('public.admin_accounts',          'admin_accounts_clear_grants',      'public.admin_accounts_clear_grants()',      17, true,  '{role}'),
        ('public.admin_permission_grants', 'admin_permission_grants_guard',    'public.admin_permission_grants_guard()',    23, false, '{}'),
        ('public.admin_permissions',       'admin_permissions_clear_reserved', 'public.admin_permissions_clear_reserved()', 17, true,  '{administrator_only}'),
        ('public.user_account_status',     'user_account_status_guard',        'public.user_account_status_guard()',        23, false, '{}'),
        ('public.user_account_status',     'audit_user_account_status',        'public.audit_access_change()',              29, false, '{}'),
        ('public.institutional_memberships',       'audit_institutional_memberships',       'public.audit_access_change()', 29, false, '{}'),
        ('public.institutional_permission_grants', 'audit_institutional_permission_grants', 'public.audit_access_change()', 29, false, '{}'),
        ('public.audit_logs',              'audit_logs_no_update_delete',      'public.audit_logs_append_only()',           27, false, '{}'),
        ('public.audit_logs',              'audit_logs_no_truncate',           'public.audit_logs_append_only()',           34, false, '{}');

    SELECT count(*) INTO n FROM pm_007_expected_triggers e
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
        RAISE EXCEPTION '% expected 003/004 trigger(s) missing, disabled or bound differently; inspect first', n;
    END IF;

    SELECT count(*) INTO n FROM pg_catalog.pg_trigger t
    WHERE NOT t.tgisinternal
      AND t.tgrelid IN ('public.admin_accounts'::regclass, 'public.admin_permission_grants'::regclass,
                        'public.admin_permissions'::regclass, 'public.user_account_status'::regclass)
      AND NOT EXISTS (SELECT 1 FROM pm_007_expected_triggers e
                      WHERE e.tbl = t.tgrelid AND e.tgname = t.tgname);
    IF n <> 0 THEN
        RAISE EXCEPTION '% unexpected trigger(s) on the administrative tables (007 already applied?); inspect first', n;
    END IF;

    -- 1e. No 007 object of any draft may exist.
    IF pg_catalog.to_regprocedure('public.admin_invariant_lock()') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.active_administrator_remains(uuid)') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.admin_guard_caller()') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.admin_access_delete_guard()') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.admin_permissions_catalogue_lock()') IS NOT NULL
       OR pg_catalog.to_regprocedure('public.assert_active_administrator_remains(uuid)') IS NOT NULL THEN
        RAISE EXCEPTION 'A function introduced by a 007 draft already exists; inspect first';
    END IF;

    -- 1f. The invariant must hold before we start (tables are locked).
    IF NOT EXISTS (SELECT 1 FROM public.admin_accounts a WHERE public.is_active_administrator(a.user_id)) THEN
        RAISE EXCEPTION 'No globally active Administrator exists; resolve before applying 007';
    END IF;

    -- 1g. Permission catalogue: exactly the 24 keys of 003, and no explicit
    --     grant of an Administrator-only key. Existing invalid grants are
    --     REPORTED and the migration is rejected; nothing is deleted.
    IF (SELECT array_agg(p.key ORDER BY p.key) FROM public.admin_permissions p) IS DISTINCT FROM ARRAY[
        'agents.collection.execute', 'agents.collection.history', 'agents.collection.schedule',
        'audit.view', 'organizations.archive', 'organizations.create',
        'organizations.documents.upload', 'organizations.documents.view', 'organizations.edit',
        'organizations.profiles.approve', 'organizations.profiles.edit', 'organizations.profiles.generate',
        'organizations.profiles.reject', 'organizations.view', 'permissions.manage', 'roles.manage',
        'sources.manage', 'sources.view', 'users.ban', 'users.delete', 'users.edit',
        'users.restore', 'users.suspend', 'users.view']::text[] THEN
        RAISE EXCEPTION 'admin_permissions does not contain exactly the 24 keys of 003; inspect first';
    END IF;
    SELECT count(*) INTO n
    FROM public.admin_permission_grants g
    JOIN public.admin_permissions p ON p.key = g.permission_key
    WHERE p.administrator_only;
    IF n <> 0 THEN
        RAISE EXCEPTION '% explicit grant(s) of Administrator-only permissions exist; review and remove them deliberately, then re-run (nothing was changed)', n;
    END IF;
END
$preflight$;

-- -----------------------------------------------------------------------------
-- 2. Serialization lock: first action of every guarded write
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.admin_invariant_lock()
RETURNS void
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
SET lock_timeout = '5s'
AS $function$
BEGIN
    -- Checked before waiting: an older snapshot could miss the previous
    -- holder's committed change.
    IF pg_catalog.current_setting('transaction_isolation') <> 'read committed' THEN
        RAISE EXCEPTION 'Administrator and account-status changes require READ COMMITTED isolation'
            USING ERRCODE = '40001';
    END IF;
    PERFORM pg_catalog.pg_advisory_xact_lock(5501001);
END;
$function$;

-- -----------------------------------------------------------------------------
-- 3. Caller context (see CALLER MODEL above)
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.admin_guard_caller()
RETURNS uuid
LANGUAGE plpgsql
VOLATILE
SET search_path = ''
AS $function$
DECLARE
    caller uuid := auth.uid();
    jwt_context boolean :=
        coalesce(nullif(pg_catalog.current_setting('request.jwt.claims', true), ''),
                 nullif(pg_catalog.current_setting('request.jwt.claim.sub', true), ''),
                 nullif(pg_catalog.current_setting('request.jwt.claim.role', true), '')) IS NOT NULL;
BEGIN
    IF jwt_context AND caller IS NULL THEN
        RAISE EXCEPTION 'Administrative changes through the API require an authenticated caller'
            USING ERRCODE = '42501';
    END IF;
    RETURN caller;
END;
$function$;

-- -----------------------------------------------------------------------------
-- 4. Invariant helper (call only while holding the lock)
--    TRUE if a globally active Administrator other than p_affected exists.
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.active_administrator_remains(p_affected uuid)
RETURNS boolean
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = ''
SET row_security = off
AS $function$
    SELECT EXISTS (
        SELECT 1
        FROM public.admin_accounts AS a
        WHERE a.role = 'administrator'
          AND a.status = 'active'
          AND a.user_id IS DISTINCT FROM p_affected
          AND NOT EXISTS (SELECT 1 FROM public.user_account_status AS s
                          WHERE s.user_id = a.user_id AND s.status <> 'active'));
$function$;

-- -----------------------------------------------------------------------------
-- 5. admin_accounts_guard: recovered 003 behaviour + lock + caller binding +
--    global status. Stays SECURITY INVOKER; trigger binding unchanged
--    (BEFORE INSERT OR UPDATE OR DELETE, FOR EACH ROW).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_accounts_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    actor uuid;
    caller uuid;
    removes_active_admin boolean := false;
    attribution_only boolean := false;
BEGIN
    -- Serialize BEFORE any authorization or invariant decision.
    PERFORM public.admin_invariant_lock();
    caller := public.admin_guard_caller();

    IF TG_OP = 'INSERT' THEN
        actor := NEW.created_by;
    ELSIF TG_OP = 'UPDATE' THEN
        actor := NEW.updated_by;
        -- Attribution-only: ONLY an ON DELETE SET NULL cascade from auth.users
        -- (fired from a trigger, depth > 1) that clears created_by and/or
        -- updated_by. Every other column, including any column added later,
        -- must be unchanged; updated_at is excluded because it is assigned
        -- below. A direct UPDATE (depth 1) is never attribution-only.
        attribution_only := pg_catalog.pg_trigger_depth() > 1
            AND (pg_catalog.to_jsonb(NEW) - 'created_by' - 'updated_by' - 'updated_at')
              = (pg_catalog.to_jsonb(OLD) - 'created_by' - 'updated_by' - 'updated_at')
            AND (NEW.created_by IS NULL OR NEW.created_by = OLD.created_by)
            AND (NEW.updated_by IS NULL OR NEW.updated_by = OLD.updated_by)
            AND (NEW.created_by IS DISTINCT FROM OLD.created_by
                 OR NEW.updated_by IS DISTINCT FROM OLD.updated_by);
        NEW.updated_at := now();
        IF OLD.status IS DISTINCT FROM NEW.status THEN
            NEW.status_changed_at := now();
        END IF;
        removes_active_admin := OLD.role = 'administrator' AND OLD.status = 'active'
            AND (NEW.role <> 'administrator' OR NEW.status <> 'active');
        IF NEW.user_id IS DISTINCT FROM OLD.user_id THEN
            RAISE EXCEPTION 'Administrative account identity cannot be changed';
        END IF;
    ELSE
        removes_active_admin := OLD.role = 'administrator' AND OLD.status = 'active';
    END IF;

    IF TG_OP = 'DELETE' THEN
        -- Deletion has no recorded-actor column: authorize the caller itself.
        -- Owner context (caller NULL) keeps 003 behaviour, including the
        -- auth.users ON DELETE CASCADE run by Supabase Auth.
        IF caller IS NOT NULL THEN
            IF NOT public.is_active_administrator(caller) THEN
                RAISE EXCEPTION 'Only an active Administrator can remove administrative accounts'
                    USING ERRCODE = '42501';
            END IF;
            IF caller = OLD.user_id THEN
                RAISE EXCEPTION 'Administrators cannot remove their own administrative account'
                    USING ERRCODE = '42501';
            END IF;
        END IF;
    ELSIF NOT attribution_only THEN
        -- NULL actor = database-owner maintenance / bootstrap (as in 003),
        -- accepted only without a caller.
        IF actor IS NOT NULL AND NOT public.is_active_administrator(actor) THEN
            RAISE EXCEPTION 'Recorded actor must be an active Administrator' USING ERRCODE = '42501';
        END IF;
        IF caller IS NOT NULL AND actor IS DISTINCT FROM caller THEN
            RAISE EXCEPTION 'Recorded actor must be the authenticated caller' USING ERRCODE = '42501';
        END IF;
    END IF;

    -- Only a row that currently counts can reduce the number of globally
    -- active Administrators.
    IF removes_active_admin
       AND public.is_active_administrator(OLD.user_id)
       AND NOT public.active_administrator_remains(OLD.user_id) THEN
        RAISE EXCEPTION 'The last active Administrator cannot be removed or restricted' USING ERRCODE = '23514';
    END IF;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 6. admin_permission_grants_guard: recovered 003 behaviour + lock + caller
--    binding + globally active grantor. Stays SECURITY INVOKER; binding
--    unchanged (BEFORE INSERT OR UPDATE, FOR EACH ROW).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_permission_grants_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path = '' AS $$
DECLARE
    caller uuid;
    attribution_only boolean := false;
BEGIN
    -- Serialize: a grant cannot commit against a concurrent change of the
    -- target's role or the grantor's status.
    PERFORM public.admin_invariant_lock();
    caller := public.admin_guard_caller();

    -- Attribution-only: ONLY the auth.users ON DELETE SET NULL cascade that
    -- clears granted_by (depth > 1); every other column unchanged.
    IF TG_OP = 'UPDATE' THEN
        attribution_only := pg_catalog.pg_trigger_depth() > 1
            AND NEW.granted_by IS NULL AND OLD.granted_by IS NOT NULL
            AND (pg_catalog.to_jsonb(NEW) - 'granted_by') = (pg_catalog.to_jsonb(OLD) - 'granted_by');
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM public.admin_accounts a
        WHERE a.user_id = NEW.user_id AND a.role = 'admin_employee'
    ) THEN
        RAISE EXCEPTION 'Permissions can only be assigned to Admin Employee accounts' USING ERRCODE = '23514';
    END IF;
    IF EXISTS (
        SELECT 1 FROM public.admin_permissions p
        WHERE p.key = NEW.permission_key AND p.administrator_only
    ) THEN
        RAISE EXCEPTION 'Permission % is reserved for Administrators', NEW.permission_key USING ERRCODE = '23514';
    END IF;
    IF NOT attribution_only THEN
        IF NEW.granted_by IS NOT NULL AND NOT public.is_active_administrator(NEW.granted_by) THEN
            RAISE EXCEPTION 'Recorded grantor must be an active Administrator' USING ERRCODE = '42501';
        END IF;
        IF caller IS NOT NULL AND NEW.granted_by IS DISTINCT FROM caller THEN
            RAISE EXCEPTION 'Recorded grantor must be the authenticated caller' USING ERRCODE = '42501';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 7. user_account_status_guard: recovered 004 behaviour + lock + immutable
--    user_id + caller binding. Stays SECURITY DEFINER; binding unchanged
--    (BEFORE INSERT OR UPDATE, FOR EACH ROW).
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.user_account_status_guard()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
    caller UUID;
BEGIN
    -- Serialize BEFORE any authorization or invariant decision.
    PERFORM public.admin_invariant_lock();
    caller := public.admin_guard_caller();

    IF TG_OP = 'UPDATE' AND NEW.user_id IS DISTINCT FROM OLD.user_id THEN
        RAISE EXCEPTION 'Account status user cannot be changed' USING ERRCODE = '23514';
    END IF;
    IF NOT public.is_active_administrator(NEW.changed_by) THEN
        RAISE EXCEPTION 'Only an active Administrator can change account status' USING ERRCODE = '42501';
    END IF;
    IF caller IS NOT NULL AND NEW.changed_by IS DISTINCT FROM caller THEN
        RAISE EXCEPTION 'Recorded actor must be the authenticated caller' USING ERRCODE = '42501';
    END IF;
    -- Restricting an account that currently counts as a globally active
    -- Administrator (the table still shows the OLD status here).
    IF NEW.status <> 'active'
       AND public.is_active_administrator(NEW.user_id)
       AND NOT public.active_administrator_remains(NEW.user_id) THEN
        RAISE EXCEPTION 'The last active Administrator cannot be suspended or banned'
            USING ERRCODE = '23514';
    END IF;
    NEW.changed_at := NOW();
    RETURN NEW;
END;
$$;

-- -----------------------------------------------------------------------------
-- 8. Revocation / restoration guard (BEFORE DELETE) for
--    admin_permission_grants and user_account_status.
--    Owner context (caller NULL) is unchanged, so FK cascades (auth.users
--    deletion, admin_accounts deletion) and the clear-grants triggers keep
--    working; with a caller, only a globally active Administrator may delete.
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.admin_access_delete_guard()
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
    IF caller IS NOT NULL AND NOT public.is_active_administrator(caller) THEN
        RAISE EXCEPTION 'Only an active Administrator can revoke permissions or restore accounts'
            USING ERRCODE = '42501';
    END IF;
    RETURN OLD;
END;
$function$;

CREATE TRIGGER admin_permission_grants_delete_guard
BEFORE DELETE ON public.admin_permission_grants
FOR EACH ROW EXECUTE FUNCTION public.admin_access_delete_guard();

CREATE TRIGGER user_account_status_delete_guard
BEFORE DELETE ON public.user_account_status
FOR EACH ROW EXECUTE FUNCTION public.admin_access_delete_guard();

-- -----------------------------------------------------------------------------
-- 8b. Permission-catalogue serialization (Phase 5.5.4A.3)
--     Every INSERT/UPDATE/DELETE/TRUNCATE statement on admin_permissions takes
--     the advisory lock BEFORE any catalogue row is locked or changed.
--       * Reservation first: the reserving transaction holds the lock until
--         COMMIT; a concurrent grant's guard waits, then re-reads the key as
--         Administrator-only and is refused (23514).
--       * Grant first: the catalogue statement waits for the grant to commit;
--         the 003 clean-up DELETE (AFTER ROW, its own statement with a fresh
--         READ COMMITTED snapshot) then sees and removes that grant.
--     Consequently no explicit grant of a reserved key can survive, and
--     un-reserving a key later cannot reactivate one. Non-READ COMMITTED
--     catalogue changes are refused (40001); waits are bounded (55P03).
--     Stays SECURITY INVOKER (like the 003 trigger functions of this table).
-- -----------------------------------------------------------------------------
CREATE FUNCTION public.admin_permissions_catalogue_lock()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
    PERFORM public.admin_invariant_lock();
    RETURN NULL;
END;
$function$;

CREATE TRIGGER admin_permissions_catalogue_lock
BEFORE INSERT OR UPDATE OR DELETE OR TRUNCATE ON public.admin_permissions
FOR EACH STATEMENT EXECUTE FUNCTION public.admin_permissions_catalogue_lock();

-- -----------------------------------------------------------------------------
-- 9. Audit coverage for administrative tables: the DEPLOYED, UNCHANGED
--    audit_access_change() (attribution = auth.uid(), else 'system').
-- -----------------------------------------------------------------------------
CREATE TRIGGER audit_admin_accounts
AFTER INSERT OR UPDATE OR DELETE ON public.admin_accounts
FOR EACH ROW EXECUTE FUNCTION public.audit_access_change();

CREATE TRIGGER audit_admin_permission_grants
AFTER INSERT OR UPDATE OR DELETE ON public.admin_permission_grants
FOR EACH ROW EXECUTE FUNCTION public.audit_access_change();

-- -----------------------------------------------------------------------------
-- 10. Privileges: internal only. Supabase default privileges grant EXECUTE
--     on new public functions to anon/authenticated/service_role.
-- -----------------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.admin_invariant_lock(),
                       public.admin_guard_caller(),
                       public.active_administrator_remains(uuid),
                       public.admin_access_delete_guard(),
                       public.admin_permissions_catalogue_lock(),
                       public.admin_accounts_guard(),
                       public.admin_permission_grants_guard(),
                       public.user_account_status_guard()
    FROM PUBLIC, anon, authenticated, service_role;

-- -----------------------------------------------------------------------------
-- 11. Postconditions
-- -----------------------------------------------------------------------------
DO $verify$
DECLARE
    owner_oid oid := (SELECT c.relowner FROM pg_catalog.pg_class c
                      WHERE c.oid = 'public.admin_accounts'::regclass);
    rec record;
    r   text;
    n   int;
BEGIN
    -- Security context, owner and privileges of every new or replaced function.
    FOR rec IN
        SELECT * FROM (VALUES
            ('public.admin_invariant_lock()',              false),
            ('public.admin_guard_caller()',                false),
            ('public.active_administrator_remains(uuid)',  true),
            ('public.admin_access_delete_guard()',         true),
            ('public.admin_permissions_catalogue_lock()',  false),
            ('public.admin_accounts_guard()',              false),
            ('public.admin_permission_grants_guard()',     false),
            ('public.user_account_status_guard()',         true)
        ) AS v(sig, secdef)
    LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                       WHERE p.oid = rec.sig::regprocedure AND p.prosecdef = rec.secdef
                         AND p.proowner = owner_oid
                         AND 'search_path=""' = ANY (p.proconfig)) THEN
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

    -- audit_access_change() must be untouched.
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_proc p
                   WHERE p.oid = 'public.audit_access_change()'::regprocedure
                     AND md5(btrim(regexp_replace(p.prosrc, '[[:space:]]+', ' ', 'g')))
                         = '9d651a8789f0ddf4f2096c476a998b34') THEN
        RAISE EXCEPTION 'audit_access_change() was modified';
    END IF;

    -- The DEFINER helpers' owner must read both tables without RLS hiding rows.
    IF NOT EXISTS (
        SELECT 1 FROM pg_catalog.pg_roles o
        WHERE o.oid = owner_oid
          AND (o.rolsuper OR o.rolbypassrls
               OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_class c
                              WHERE c.oid IN ('public.admin_accounts'::regclass, 'public.user_account_status'::regclass)
                                AND (c.relowner <> owner_oid OR c.relforcerowsecurity)))) THEN
        RAISE EXCEPTION 'Owner of the 007 helpers cannot bypass RLS on the protected tables';
    END IF;

    -- New triggers: exact binding, timing, events, enabled.
    SELECT count(*) INTO n FROM (VALUES
        ('public.admin_accounts',          'audit_admin_accounts',                 'public.audit_access_change()',       29),
        ('public.admin_permission_grants', 'audit_admin_permission_grants',        'public.audit_access_change()',       29),
        ('public.admin_permission_grants', 'admin_permission_grants_delete_guard', 'public.admin_access_delete_guard()', 11),
        ('public.user_account_status',     'user_account_status_delete_guard',     'public.admin_access_delete_guard()', 11),
        -- statement level (no ROW bit): BEFORE 2 + INSERT 4 + DELETE 8 + UPDATE 16 + TRUNCATE 32
        ('public.admin_permissions',       'admin_permissions_catalogue_lock',     'public.admin_permissions_catalogue_lock()', 62)
    ) AS v(tbl, tgname, fn, tgtype)
    WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                      WHERE t.tgrelid = v.tbl::regclass AND t.tgname = v.tgname AND NOT t.tgisinternal
                        AND t.tgfoid = v.fn::regprocedure AND t.tgtype = v.tgtype
                        AND t.tgenabled = 'O' AND t.tgqual IS NULL);
    IF n <> 0 THEN
        RAISE EXCEPTION '% new trigger(s) missing or bound differently', n;
    END IF;

    IF (SELECT count(*) FROM pg_catalog.pg_trigger t
        JOIN pg_catalog.pg_class c ON c.oid = t.tgrelid
        WHERE t.tgfoid = 'public.audit_access_change()'::regprocedure
          AND c.relnamespace = 'public'::regnamespace
          AND NOT t.tgisinternal AND t.tgenabled = 'O') <> 5 THEN
        RAISE EXCEPTION 'Expected five enabled audit_access_change triggers';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.admin_accounts a WHERE public.is_active_administrator(a.user_id)) THEN
        RAISE EXCEPTION 'Invariant violated after migration';
    END IF;

    -- Catalogue unchanged and still consistent.
    IF (SELECT count(*) FROM public.admin_permissions) <> 24 THEN
        RAISE EXCEPTION 'admin_permissions no longer has 24 keys';
    END IF;
    IF EXISTS (SELECT 1 FROM public.admin_permission_grants g
               JOIN public.admin_permissions p ON p.key = g.permission_key
               WHERE p.administrator_only) THEN
        RAISE EXCEPTION 'An explicit grant of an Administrator-only permission exists after migration';
    END IF;
    -- The 003 clean-up trigger must still be bound exactly as before.
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_trigger t
                   WHERE t.tgrelid = 'public.admin_permissions'::regclass
                     AND t.tgname = 'admin_permissions_clear_reserved' AND NOT t.tgisinternal
                     AND t.tgfoid = 'public.admin_permissions_clear_reserved()'::regprocedure
                     AND t.tgtype = 17 AND t.tgenabled = 'O' AND t.tgqual IS NOT NULL) THEN
        RAISE EXCEPTION 'admin_permissions_clear_reserved trigger changed';
    END IF;
END
$verify$;

COMMIT;

-- =============================================================================
-- POST-MIGRATION VERIFICATION (read-only)
-- =============================================================================
-- V1 public functions: 18 (003-005) + 3 (006) + 5 (007) = 26.
--    SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace;
-- V2 triggers on the administrative tables:
--    SELECT c.relname, t.tgname, t.tgenabled FROM pg_trigger t
--      JOIN pg_class c ON c.oid = t.tgrelid
--     WHERE NOT t.tgisinternal AND c.relname IN ('admin_accounts','admin_permission_grants',
--           'admin_permissions','user_account_status') ORDER BY 1, 2;
--     -- 18 inspected triggers overall + 5 = 23
-- V2b no explicit grant of a reserved key (must return no rows):
--    SELECT g.* FROM public.admin_permission_grants g
--      JOIN public.admin_permissions p ON p.key = g.permission_key WHERE p.administrator_only;
-- V3 invariant: SELECT count(*) FROM public.admin_accounts a
--      WHERE public.is_active_administrator(a.user_id);   -- expect >= 1
-- V4 the staging procedure in phase_5_5_4A_review.zip is mandatory BEFORE production.
--
-- ROLLBACK (owner approval): rollback_007.sql in phase_5_5_4A_review.zip.
-- =============================================================================
