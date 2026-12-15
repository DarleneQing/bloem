-- Checks for migrations 058 + 059. Run in the Supabase SQL editor (as postgres)
-- after 059. Everything runs in ONE transaction that is aborted (rolled back) by
-- the final error, so no row changes survive. Read the report in the error box:
-- every line must say PASS.
--
-- Test users: ANY one non-admin user ('plain') and any one admin. Stripe
-- state is set up inside the transaction as postgres, so no pre-existing
-- Stripe user is needed.
-- SKIP only happens on a database with no non-admin user or no admin.
-- ANY SKIP MEANS THAT PART IS UNTESTED: it is not a pass.
-- A guard test only passes when the error is the guard's own message.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated;

INSERT INTO _ctx
SELECT 'plain', (SELECT id FROM public.profiles WHERE role <> 'ADMIN' ORDER BY created_at LIMIT 1)
UNION ALL SELECT 'admin', (SELECT id FROM public.profiles WHERE role = 'ADMIN' ORDER BY created_at LIMIT 1);

-- Run `tpl` (with %L = target id) as `who` (anon | authenticated), JWT sub = uid.
-- expect: 'refused' (must raise the guard's error), 'row1' (must change exactly 1 row).
-- SKIP when a signed-in test has no user or the target row is missing.
CREATE FUNCTION pg_temp.attempt(label text, who text, uid uuid, target uuid, tpl text, expect text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint; refused boolean := false; errmsg text;
BEGIN
  IF (uid IS NULL AND who <> 'anon') OR target IS NULL THEN
    INSERT INTO _res(test, result) VALUES (label, 'SKIP (no such user)'); RETURN;
  END IF;
  PERFORM set_config('request.jwt.claims',
    CASE WHEN uid IS NULL THEN '' ELSE json_build_object('sub', uid, 'role', who)::text END, true);
  BEGIN
    EXECUTE 'SET LOCAL ROLE ' || who;
    EXECUTE format(tpl, target);
    GET DIAGNOSTICS n = ROW_COUNT;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS errmsg = MESSAGE_TEXT;
    refused := errmsg LIKE 'profiles: you may not change%';
    IF NOT refused THEN
      RESET ROLE;
      INSERT INTO _res(test, result) VALUES (label, 'FAIL (unexpected error: ' || errmsg || ')');
      RETURN;
    END IF;
  END;
  RESET ROLE;
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN expect = 'refused' AND refused THEN 'PASS'
         WHEN expect = 'row1' AND NOT refused AND n = 1 THEN 'PASS'
         ELSE 'FAIL (refused=' || refused || ', rows=' || coalesce(n::text,'-') || ')' END);
END $$;

-- Run a scalar query as `who`; PASS when it equals `want`. A raised error = value 'error'.
-- SKIP when a signed-in test has no user.
CREATE FUNCTION pg_temp.scalar(label text, who text, uid uuid, q text, want text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE got text;
BEGIN
  IF uid IS NULL AND who <> 'anon' THEN
    INSERT INTO _res(test, result) VALUES (label, 'SKIP (no such user)'); RETURN;
  END IF;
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

-- ---- guard: allowed edits succeed, then the stripe_account_id rules -----------
-- Setup as postgres (no auth.uid(), guard lets it through): start with no account id.
UPDATE public.profiles SET stripe_account_id = NULL WHERE id = (SELECT v FROM _ctx WHERE k='plain');

SELECT pg_temp.attempt('user can edit own phone', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET phone = ''+410000000'' WHERE id = %L', 'row1');
SELECT pg_temp.attempt('user can set first stripe_account_id (NULL -> value)', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET stripe_account_id = ''acct_check_058'' WHERE id = %L', 'row1');
-- Setup as postgres again, so the replace/clear tests below do not depend on the test above passing.
UPDATE public.profiles SET stripe_account_id = 'acct_check_058' WHERE id = (SELECT v FROM _ctx WHERE k='plain');

-- ---- guard: normal user must be refused (the account id is now set) -----------
SELECT pg_temp.attempt('user cannot self-promote to ADMIN', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET role = ''ADMIN'' WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot flip stripe_payouts_enabled', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET stripe_payouts_enabled = NOT stripe_payouts_enabled WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot change suspended_at', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET suspended_at = CASE WHEN suspended_at IS NULL THEN now() END WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot replace a set stripe_account_id', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET stripe_account_id = ''acct_attack'' WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot clear a set stripe_account_id', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET stripe_account_id = NULL WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot change iban_verified_at', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET iban_verified_at = CASE WHEN iban_verified_at IS NULL THEN now() END WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot change email', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET email = ''attacker@example.com'' WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot reset marketing_unsubscribe_token', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET marketing_unsubscribe_token = gen_random_uuid() WHERE id = %L', 'refused');
SELECT pg_temp.attempt('user cannot backdate created_at', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET created_at = created_at - interval ''1 day'' WHERE id = %L', 'refused');

-- ---- reads --------------------------------------------------------------
SELECT pg_temp.scalar('anon sees 0 rows of profiles', 'anon', NULL, 'SELECT count(*) FROM public.profiles', '0');
SELECT pg_temp.scalar('signed-in user sees no OTHER profile rows', 'authenticated', (SELECT v FROM _ctx WHERE k='plain'),
  format('SELECT count(*) FROM public.profiles WHERE id <> %L', (SELECT v FROM _ctx WHERE k='plain')), '0');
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

-- ---- admin tests LAST: they change a user's role/suspension, which would alter later read results
SELECT pg_temp.attempt('admin can suspend', 'authenticated', (SELECT v FROM _ctx WHERE k='admin'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET suspended_at = now() WHERE id = %L', 'row1');
SELECT pg_temp.attempt('admin can change role', 'authenticated', (SELECT v FROM _ctx WHERE k='admin'), (SELECT v FROM _ctx WHERE k='plain'),
  'UPDATE public.profiles SET role = ''ADMIN'' WHERE id = %L', 'row1');

-- ---- result: every row must say PASS ------------------------------------
-- The report is raised as an ERROR on purpose: that aborts the transaction, so
-- everything above is rolled back and nothing is saved. A red error box that
-- starts with "RESULTS" is the expected outcome.
DO $$
DECLARE report text;
BEGIN
  SELECT string_agg(test || '  ->  ' || result, chr(10) ORDER BY n) INTO report FROM _res;
  RAISE EXCEPTION 'RESULTS (rolled back on purpose):%', chr(10) || report;
END $$;
