-- Checks for migration 061. Run in the Supabase SQL editor (as postgres) after 061.
-- Everything runs in ONE transaction that is aborted (rolled back) by the final
-- error, so nothing is saved. Read the report in the error box: every line must
-- say PASS.
--
-- The script builds its own data (three users, one active market) inside the
-- transaction and does not depend on any existing row. There are no SKIP paths.
-- Expected outcomes are exact: 'ok', 'denied' (no EXECUTE right), or
-- '<sqlstate>:<text in the message>', so a test cannot pass on an unrelated error.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated;

-- ---- own test data (as postgres; the profile trigger creates the profiles) ----
INSERT INTO _ctx VALUES ('a', gen_random_uuid()), ('b', gen_random_uuid()), ('c', gen_random_uuid()),
                        ('admin', gen_random_uuid()), ('market', gen_random_uuid());

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-061-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('a', 'b', 'c', 'admin');

-- a and b are active sellers; c is not.
UPDATE public.profiles SET stripe_payouts_enabled = true
WHERE id IN (SELECT v FROM _ctx WHERE k IN ('a', 'b'));

INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by, status, max_hangers)
VALUES ((SELECT v FROM _ctx WHERE k = 'market'), 'check-061', 'check', 'check',
        now(), now() + interval '1 day', 10, 1, (SELECT v FROM _ctx WHERE k = 'admin'), 'ACTIVE', 50);

-- All three sellers are approved for the market, so only the new rules can refuse.
INSERT INTO public.market_enrollments (market_id, seller_id, status)
SELECT (SELECT v FROM _ctx WHERE k = 'market'), v, 'APPROVED' FROM _ctx WHERE k IN ('a', 'b', 'c');

-- Run `q` as `who` with JWT sub = uid (NULL = nobody signed in). Outcomes:
--   'ok'                 : no error
--   'denied'             : "permission denied for function" (no EXECUTE right)
--   '<state>:<fragment>' : SQLSTATE plus a fragment that must be in the message
-- Any other result is a FAIL that shows what happened.
CREATE FUNCTION pg_temp.attempt(label text, who text, uid uuid, q text, expect text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE got text; errmsg text; state text;
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', who)::text, true);
  -- older auth.uid() versions (e.g. local Supabase images) read this setting instead
  PERFORM set_config('request.jwt.claim.sub', coalesce(uid::text, ''), true);
  BEGIN
    EXECUTE 'SET LOCAL ROLE ' || who;
    EXECUTE q;
    got := 'ok';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS errmsg = MESSAGE_TEXT, state = RETURNED_SQLSTATE;
    got := CASE WHEN errmsg ILIKE 'permission denied for function%' THEN 'denied'
                ELSE state || ':' || errmsg END;
  END;
  RESET ROLE;
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN got = expect OR (expect LIKE '%:%' AND expect <> got AND got LIKE split_part(expect, ':', 1) || ':%'
                                AND position(split_part(expect, ':', 2) IN got) > 0)
         THEN 'PASS' ELSE 'FAIL (got ' || got || ', want ' || expect || ')' END);
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.attempt(text, text, uuid, text, text) TO anon, authenticated;

-- SQL templates (market and rental ids filled in).
CREATE FUNCTION pg_temp.create_q(n int) RETURNS text LANGUAGE sql AS $$
  SELECT format('SELECT * FROM public.rpc_create_hanger_rental(%L, %s)', (SELECT v FROM _ctx WHERE k='market'), n)
$$;
CREATE FUNCTION pg_temp.update_q(n int) RETURNS text LANGUAGE sql AS $$
  SELECT format('SELECT * FROM public.rpc_update_hanger_rental_quantity(%L, %s)', (SELECT v FROM _ctx WHERE k='rental'), n)
$$;
CREATE FUNCTION pg_temp.cancel_q() RETURNS text LANGUAGE sql AS $$
  SELECT format('SELECT public.rpc_cancel_hanger_rental(%L)', (SELECT v FROM _ctx WHERE k='rental'))
$$;
GRANT EXECUTE ON FUNCTION pg_temp.create_q(int), pg_temp.update_q(int), pg_temp.cancel_q() TO anon, authenticated;

-- ---- the old seller-id signatures are gone --------------------------------
INSERT INTO _res(test, result)
SELECT 'old signature gone: ' || sig,
  CASE WHEN to_regprocedure('public.' || sig) IS NULL THEN 'PASS' ELSE 'FAIL (still exists)' END
FROM (VALUES ('rpc_create_hanger_rental(uuid, uuid, integer)'),
             ('rpc_update_hanger_rental_quantity(uuid, uuid, integer)'),
             ('rpc_cancel_hanger_rental(uuid, uuid)')) AS t(sig);

-- ---- grants ------------------------------------------------------------
INSERT INTO _res(test, result)
SELECT 'EXECUTE on ' || sig || ' for ' || r || ' = ' || want,
  CASE WHEN to_regprocedure('public.' || sig) IS NOT NULL
        AND has_function_privilege(r, to_regprocedure('public.' || sig), 'EXECUTE') = want
       THEN 'PASS' ELSE 'FAIL' END
FROM (VALUES ('rpc_create_hanger_rental(uuid, integer)'),
             ('rpc_update_hanger_rental_quantity(uuid, integer)'),
             ('rpc_cancel_hanger_rental(uuid)')) AS f(sig)
CROSS JOIN (VALUES ('anon', false), ('authenticated', true)) AS g(r, want);

INSERT INTO _res(test, result)
SELECT 'EXECUTE on cancel_overdue_pending_hanger_rentals() for ' || r || ' = ' || want,
  CASE WHEN has_function_privilege(r, 'public.cancel_overdue_pending_hanger_rentals()', 'EXECUTE') = want
       THEN 'PASS' ELSE 'FAIL' END
FROM (VALUES ('anon', false), ('authenticated', false), ('service_role', true)) AS g(r, want);

INSERT INTO _res(test, result)
SELECT 'rpc_create_hanger_rental is SECURITY DEFINER; update and cancel are not',
  CASE WHEN bool_and(prosecdef = (proname = 'rpc_create_hanger_rental')) AND count(*) = 3
       THEN 'PASS' ELSE 'FAIL' END
FROM pg_proc WHERE pronamespace = 'public'::regnamespace
  AND proname IN ('rpc_create_hanger_rental', 'rpc_update_hanger_rental_quantity', 'rpc_cancel_hanger_rental');

-- ---- visitors who are not signed in -------------------------------------
SELECT pg_temp.attempt('anon cannot call create', 'anon', NULL, pg_temp.create_q(1), 'denied');
SELECT pg_temp.attempt('anon cannot call update', 'anon', NULL, pg_temp.update_q(1), 'denied');
SELECT pg_temp.attempt('anon cannot call cancel', 'anon', NULL, pg_temp.cancel_q(), 'denied');
SELECT pg_temp.attempt('authenticated role without a user id is refused (create)', 'authenticated', NULL,
  pg_temp.create_q(1), '42501:Not signed in');
SELECT pg_temp.attempt('authenticated role without a user id is refused (update)', 'authenticated', NULL,
  pg_temp.update_q(1), '42501:Not signed in');
SELECT pg_temp.attempt('authenticated role without a user id is refused (cancel)', 'authenticated', NULL,
  pg_temp.cancel_q(), '42501:Not signed in');

-- ---- create: active sellers only, always for themselves -------------------------
SELECT pg_temp.attempt('a user who is not an active seller cannot create', 'authenticated',
  (SELECT v FROM _ctx WHERE k='c'), pg_temp.create_q(2), '42501:Active seller required');
SELECT pg_temp.attempt('active seller a can create a rental', 'authenticated',
  (SELECT v FROM _ctx WHERE k='a'), pg_temp.create_q(2), 'ok');

INSERT INTO _ctx SELECT 'rental', id FROM public.hanger_rentals
WHERE seller_id = (SELECT v FROM _ctx WHERE k='a') AND market_id = (SELECT v FROM _ctx WHERE k='market') LIMIT 1;

INSERT INTO _res(test, result)
SELECT 'the new rental belongs to the caller (a) and is PENDING',
  CASE WHEN count(*) = 1 AND bool_and(status = 'PENDING' AND hanger_count = 2) THEN 'PASS' ELSE 'FAIL' END
FROM public.hanger_rentals WHERE seller_id = (SELECT v FROM _ctx WHERE k='a');

INSERT INTO _res(test, result)
SELECT 'no rental was created for anyone else',
  CASE WHEN count(*) = 0 THEN 'PASS' ELSE 'FAIL (' || count(*) || ' row(s))' END
FROM public.hanger_rentals WHERE seller_id <> (SELECT v FROM _ctx WHERE k='a')
  AND market_id = (SELECT v FROM _ctx WHERE k='market');

-- ---- another seller cannot change or cancel a's rental ---------------------------
SELECT pg_temp.attempt('seller b cannot update a''s rental', 'authenticated',
  (SELECT v FROM _ctx WHERE k='b'), pg_temp.update_q(3), '40401:not editable');
SELECT pg_temp.attempt('seller b cannot cancel a''s rental', 'authenticated',
  (SELECT v FROM _ctx WHERE k='b'), pg_temp.cancel_q(), '40401:not cancellable');
INSERT INTO _res(test, result)
SELECT 'a''s rental is untouched after b''s attempts',
  CASE WHEN status = 'PENDING' AND hanger_count = 2 THEN 'PASS' ELSE 'FAIL' END
FROM public.hanger_rentals WHERE id = (SELECT v FROM _ctx WHERE k='rental');

-- ---- the owner can change and cancel ----------------------------------------
SELECT pg_temp.attempt('seller a can update own rental', 'authenticated',
  (SELECT v FROM _ctx WHERE k='a'), pg_temp.update_q(3), 'ok');
INSERT INTO _res(test, result)
SELECT 'the update changed the count to 3',
  CASE WHEN hanger_count = 3 THEN 'PASS' ELSE 'FAIL' END
FROM public.hanger_rentals WHERE id = (SELECT v FROM _ctx WHERE k='rental');
SELECT pg_temp.attempt('seller a can cancel own rental', 'authenticated',
  (SELECT v FROM _ctx WHERE k='a'), pg_temp.cancel_q(), 'ok');
INSERT INTO _res(test, result)
SELECT 'the rental is CANCELLED',
  CASE WHEN status = 'CANCELLED' THEN 'PASS' ELSE 'FAIL' END
FROM public.hanger_rentals WHERE id = (SELECT v FROM _ctx WHERE k='rental');

-- ---- result: every row must say PASS ------------------------------------
-- Raised as an ERROR on purpose: it aborts the transaction, so everything above
-- is rolled back and nothing is saved. A red error box starting with "RESULTS"
-- is the expected outcome.
DO $$
DECLARE report text;
BEGIN
  SELECT string_agg(test || '  ->  ' || result, chr(10) ORDER BY n) INTO report FROM _res;
  RAISE EXCEPTION 'RESULTS (rolled back on purpose):%', chr(10) || report;
END $$;
