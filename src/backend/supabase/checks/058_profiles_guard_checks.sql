-- Checks for migrations 058 + 059 (apply both first). Run in the Supabase SQL editor (as postgres) AFTER
-- applying 058. Everything runs in ONE transaction that is ROLLED BACK at the end,
-- so no row changes survive. Read the report in the error box: every line must say PASS.
-- Picks existing users: a plain user with a stripe_account_id, a plain user
-- without one, and an admin. A missing user type gives SKIP, not PASS.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated;

INSERT INTO _ctx
SELECT 'with_acct', (SELECT id FROM public.profiles WHERE role <> 'ADMIN' AND stripe_account_id IS NOT NULL LIMIT 1)
UNION ALL SELECT 'no_acct',  (SELECT id FROM public.profiles WHERE role <> 'ADMIN' AND stripe_account_id IS NULL LIMIT 1)
UNION ALL SELECT 'admin',    (SELECT id FROM public.profiles WHERE role = 'ADMIN' LIMIT 1);

-- Run `stmt` as `who` (anon | authenticated) with JWT sub = uid.
-- expect: 'refused' (must raise), 'row1' (must change exactly 1 row).
CREATE FUNCTION pg_temp.attempt(label text, who text, uid uuid, stmt text, expect text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint; refused boolean := false;
BEGIN
  IF uid IS NULL AND who <> 'anon' THEN
    INSERT INTO _res(test, result) VALUES (label, 'SKIP (no such user)'); RETURN;
  END IF;
  PERFORM set_config('request.jwt.claims',
    CASE WHEN uid IS NULL THEN '' ELSE json_build_object('sub', uid, 'role', who)::text END, true);
  BEGIN
    EXECUTE 'SET LOCAL ROLE ' || who;
    EXECUTE stmt;
    GET DIAGNOSTICS n = ROW_COUNT;
  EXCEPTION WHEN OTHERS THEN
    refused := true;
  END;
  RESET ROLE;
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN expect = 'refused' AND refused THEN 'PASS'
         WHEN expect = 'row1' AND NOT refused AND n = 1 THEN 'PASS'
         ELSE 'FAIL (refused=' || refused || ', rows=' || coalesce(n::text,'-') || ')' END);
END $$;

-- Run a scalar query as `who`; PASS when it equals `want`. A raised error = value 'error'.
CREATE FUNCTION pg_temp.scalar(label text, who text, uid uuid, q text, want text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE got text;
BEGIN
  PERFORM set_config('request.jwt.claims',
    CASE WHEN uid IS NULL THEN '' ELSE json_build_object('sub', uid, 'role', who)::text END, true);
  BEGIN
    EXECUTE 'SET LOCAL ROLE ' || who;
    EXECUTE q INTO got;
  EXCEPTION WHEN OTHERS THEN
    got := 'error';
  END;
  RESET ROLE;
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN got = want THEN 'PASS' ELSE 'FAIL (got ' || coalesce(got,'null') || ', want ' || want || ')' END);
END $$;

-- ---- guard: normal user must be refused --------------------------------
SELECT pg_temp.attempt('user cannot self-promote to ADMIN', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET role = ''ADMIN'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot flip stripe_payouts_enabled', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET stripe_payouts_enabled = NOT stripe_payouts_enabled WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot change suspended_at', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET suspended_at = CASE WHEN suspended_at IS NULL THEN now() END WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot replace a set stripe_account_id', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET stripe_account_id = ''acct_attack'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot clear a set stripe_account_id', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET stripe_account_id = NULL WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot change iban_verified_at', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET iban_verified_at = CASE WHEN iban_verified_at IS NULL THEN now() END WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot change email', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET email = ''attacker@example.com'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot reset marketing_unsubscribe_token', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET marketing_unsubscribe_token = gen_random_uuid() WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');
SELECT pg_temp.attempt('user cannot backdate created_at', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET created_at = created_at - interval ''1 day'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'refused');

-- ---- guard: allowed edits succeed --------------------------------------
SELECT pg_temp.attempt('user can edit own phone', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('UPDATE public.profiles SET phone = ''+410000000'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'row1');
SELECT pg_temp.attempt('user can set first stripe_account_id (NULL -> value)', 'authenticated', (SELECT v FROM _ctx WHERE k='no_acct'),
  format('UPDATE public.profiles SET stripe_account_id = ''acct_check_058'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='no_acct')), 'row1');

-- ---- reads --------------------------------------------------------------
SELECT pg_temp.scalar('anon sees 0 rows of profiles', 'anon', NULL, 'SELECT count(*) FROM public.profiles', '0');
SELECT pg_temp.scalar('signed-in user sees no OTHER profile rows', 'authenticated', (SELECT v FROM _ctx WHERE k='with_acct'),
  format('SELECT count(*) FROM public.profiles WHERE id <> %L', (SELECT v FROM _ctx WHERE k='with_acct')), '0');
SELECT pg_temp.scalar('anon cannot read email through the view', 'anon', NULL, 'SELECT email FROM public.public_profiles LIMIT 1', 'error');
SELECT pg_temp.scalar('anon cannot read iban through the view', 'anon', NULL, 'SELECT iban FROM public.public_profiles LIMIT 1', 'error');
SELECT pg_temp.scalar('view exposes exactly 7 columns', 'anon', NULL,
  'SELECT count(*) FROM information_schema.columns WHERE table_schema=''public'' AND table_name=''public_profiles''', '7');
SELECT pg_temp.scalar('anon sees only sellers / public wardrobes in the view', 'anon', NULL,
  'SELECT count(*) FROM public.public_profiles WHERE NOT (stripe_payouts_enabled OR wardrobe_status = ''PUBLIC'')', '0');
SELECT pg_temp.scalar('anon sees no wardrobe items of owners hidden from the view', 'anon', NULL,
  'SELECT count(*) FROM public.items i WHERE i.status = ''WARDROBE'' AND NOT EXISTS (SELECT 1 FROM public.public_profiles pp WHERE pp.id = i.owner_id AND pp.wardrobe_status = ''PUBLIC'')', '0');

-- positive checks: expected values are computed here as postgres, before the role switch
SELECT pg_temp.scalar('anon sees at least one row in the view (if any qualify)', 'anon', NULL,
  'SELECT (count(*) > 0)::text FROM public.public_profiles',
  (SELECT (count(*) > 0)::text FROM public.profiles WHERE stripe_payouts_enabled OR wardrobe_status = 'PUBLIC'));
SELECT pg_temp.scalar('anon RACK item count equals the postgres count', 'anon', NULL,
  'SELECT count(*) FROM public.items WHERE status = ''RACK''',
  (SELECT count(*)::text FROM public.items WHERE status = 'RACK'));
SELECT pg_temp.scalar('anon wardrobe item count = items of PUBLIC-wardrobe owners', 'anon', NULL,
  'SELECT count(*) FROM public.items WHERE status = ''WARDROBE''',
  (SELECT count(*)::text FROM public.items i JOIN public.profiles p ON p.id = i.owner_id
    WHERE i.status = 'WARDROBE' AND p.wardrobe_status = 'PUBLIC'));
SELECT pg_temp.scalar('anon sees at least one public wardrobe item (if one exists)', 'anon', NULL,
  'SELECT (count(*) > 0)::text FROM public.items WHERE status = ''WARDROBE''',
  (SELECT (count(*) > 0)::text FROM public.items i JOIN public.profiles p ON p.id = i.owner_id
    WHERE i.status = 'WARDROBE' AND p.wardrobe_status = 'PUBLIC'));

-- ---- admin tests LAST: they change a user's role, which would alter later read results
SELECT pg_temp.attempt('admin can change role', 'authenticated', (SELECT v FROM _ctx WHERE k='admin'),
  format('UPDATE public.profiles SET role = ''ADMIN'' WHERE id = %L', (SELECT v FROM _ctx WHERE k='with_acct')), 'row1');
SELECT pg_temp.attempt('admin can suspend', 'authenticated', (SELECT v FROM _ctx WHERE k='admin'),
  format('UPDATE public.profiles SET suspended_at = now() WHERE id = %L', (SELECT v FROM _ctx WHERE k='no_acct')), 'row1');

-- ---- result: every row must say PASS ------------------------------------
-- The report is raised as an ERROR on purpose: that aborts the transaction, so
-- everything above is rolled back and nothing is saved. A red error box that
-- starts with "RESULTS" is the expected outcome.
DO $$
DECLARE report text;
BEGIN
  SELECT string_agg(rpad(result, 28) || test, chr(10) ORDER BY n) INTO report FROM _res;
  RAISE EXCEPTION 'RESULTS (rolled back on purpose):%', chr(10) || report;
END $$;
