-- Checks for migration 060. Run in the Supabase SQL editor (as postgres) after 060.
-- Everything runs in ONE transaction that is aborted (rolled back) by the final
-- error, so nothing is saved. Read the report in the error box: every line must
-- say PASS.
--
-- The script builds its own data (two users, one market) inside the transaction
-- and does not depend on any existing row. There are no SKIP paths.
-- A refusal only passes when the error is the row-security one, so a test cannot
-- pass because of an unrelated error.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated;

-- ---- own test data (as postgres; the profile trigger creates the profiles) ----
INSERT INTO _ctx VALUES ('plain', gen_random_uuid()), ('admin', gen_random_uuid()), ('market', gen_random_uuid());

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-060-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('plain', 'admin');

UPDATE public.profiles SET role = 'ADMIN' WHERE id = (SELECT v FROM _ctx WHERE k = 'admin');
-- The plain user is an active seller, so before 060 the old payout rule would have let the insert through.
UPDATE public.profiles SET stripe_payouts_enabled = true WHERE id = (SELECT v FROM _ctx WHERE k = 'plain');

INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by)
VALUES ((SELECT v FROM _ctx WHERE k = 'market'), 'check-060', 'check', 'check',
        now(), now() + interval '1 day', 1, 1, (SELECT v FROM _ctx WHERE k = 'admin'));

-- Run `q` as `who` with JWT sub = uid. Outcomes:
--   'rls'    : must raise the row-security error (SQLSTATE 42501, "row-level security")
--   'unique' : must raise a unique violation (SQLSTATE 23505)
--   'row1'   : must succeed and change exactly 1 row
-- Any other error is a FAIL that shows the error text.
CREATE FUNCTION pg_temp.attempt(label text, who text, uid uuid, q text, expect text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := 0; got text; errmsg text; state text;
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', who)::text, true);
  BEGIN
    EXECUTE 'SET LOCAL ROLE ' || who;
    EXECUTE q;
    GET DIAGNOSTICS n = ROW_COUNT;
    got := 'row' || n;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS errmsg = MESSAGE_TEXT, state = RETURNED_SQLSTATE;
    got := CASE WHEN state = '42501' AND errmsg ILIKE '%row-level security%' THEN 'rls'
                WHEN state = '23505' THEN 'unique'
                ELSE 'error: ' || state || ' ' || errmsg END;
  END;
  RESET ROLE;
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN got = expect THEN 'PASS' ELSE 'FAIL (got ' || got || ', want ' || expect || ')' END);
END $$;

-- SQL templates, filled with the test ids.
CREATE FUNCTION pg_temp.tx_insert() RETURNS text LANGUAGE sql AS $$
  SELECT format($f$INSERT INTO public.transactions
    (type, status, buyer_id, seller_id, total_amount, platform_fee, seller_amount, market_id)
    VALUES ('PURCHASE', 'COMPLETED', %L, %L, 100, 10, 90, %L)$f$,
    (SELECT v FROM _ctx WHERE k='plain'), (SELECT v FROM _ctx WHERE k='admin'), (SELECT v FROM _ctx WHERE k='market'))
$$;
CREATE FUNCTION pg_temp.payout_insert(seller text, st text) RETURNS text LANGUAGE sql AS $$
  SELECT format($f$INSERT INTO public.payouts
    (seller_id, market_id, amount, status, iban, bank_name, account_holder_name)
    VALUES (%L, %L, 20, %L, 'STRIPE', 'Stripe Connect', 'check')$f$,
    (SELECT v FROM _ctx WHERE k=seller), (SELECT v FROM _ctx WHERE k='market'), st)
$$;

GRANT EXECUTE ON FUNCTION pg_temp.tx_insert(), pg_temp.payout_insert(text, text) TO anon, authenticated;

-- ---- row security is on -------------------------------------------------
INSERT INTO _res(test, result)
SELECT 'row security is on for ' || relname, CASE WHEN relrowsecurity THEN 'PASS' ELSE 'FAIL' END
FROM pg_class WHERE oid IN ('public.transactions'::regclass, 'public.payouts'::regclass);

-- ---- the self-service insert rules are gone -----------------------------
INSERT INTO _res(test, result)
SELECT 'no INSERT rule left for plain users on transactions / payouts',
  CASE WHEN count(*) = 0 THEN 'PASS' ELSE 'FAIL (' || string_agg(tablename || ': ' || policyname, ', ') || ')' END
FROM pg_policies
WHERE schemaname = 'public' AND tablename IN ('transactions', 'payouts')
  AND policyname IN ('Buyers can create own transactions', 'Active sellers can request payouts');

-- ---- a signed-in non-admin cannot insert ----------------------------------
SELECT pg_temp.attempt('non-admin cannot insert a transaction (buyer = self)', 'authenticated',
  (SELECT v FROM _ctx WHERE k='plain'), pg_temp.tx_insert(), 'rls');
SELECT pg_temp.attempt('non-admin cannot insert a payout for self', 'authenticated',
  (SELECT v FROM _ctx WHERE k='plain'), pg_temp.payout_insert('plain', 'REQUESTED'), 'rls');

-- ---- an admin still can insert and update payouts --------------------------
SELECT pg_temp.attempt('admin can insert a payout', 'authenticated',
  (SELECT v FROM _ctx WHERE k='admin'), pg_temp.payout_insert('plain', 'REQUESTED'), 'row1');
SELECT pg_temp.attempt('admin can update a payout', 'authenticated',
  (SELECT v FROM _ctx WHERE k='admin'),
  format('UPDATE public.payouts SET status = ''PROCESSING'' WHERE status = ''REQUESTED'' AND seller_id = %L',
         (SELECT v FROM _ctx WHERE k='plain')), 'row1');
SELECT pg_temp.attempt('admin can insert a transaction', 'authenticated',
  (SELECT v FROM _ctx WHERE k='admin'), pg_temp.tx_insert(), 'row1');

-- ---- one REQUESTED payout per seller and market ------------------------------
-- State now: one PROCESSING payout (from the admin update above).
SELECT pg_temp.attempt('first REQUESTED payout is accepted', 'postgres',
  (SELECT v FROM _ctx WHERE k='admin'), pg_temp.payout_insert('plain', 'REQUESTED'), 'row1');
SELECT pg_temp.attempt('second REQUESTED payout, same seller and market, is rejected', 'postgres',
  (SELECT v FROM _ctx WHERE k='admin'), pg_temp.payout_insert('plain', 'REQUESTED'), 'unique');
SELECT pg_temp.attempt('a REQUESTED payout for the OTHER user is still accepted', 'postgres',
  (SELECT v FROM _ctx WHERE k='admin'), pg_temp.payout_insert('admin', 'REQUESTED'), 'row1');
SELECT pg_temp.attempt('first payout leaves REQUESTED', 'postgres',
  (SELECT v FROM _ctx WHERE k='admin'),
  format('UPDATE public.payouts SET status = ''FAILED'' WHERE seller_id = %L AND status = ''REQUESTED''',
         (SELECT v FROM _ctx WHERE k='plain')), 'row1');
SELECT pg_temp.attempt('a new REQUESTED payout is accepted once the first left REQUESTED', 'postgres',
  (SELECT v FROM _ctx WHERE k='admin'), pg_temp.payout_insert('plain', 'REQUESTED'), 'row1');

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
