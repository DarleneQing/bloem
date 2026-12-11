-- Checks for migration 067 (items in a cart count against the hanger limit).
-- Run in the Supabase SQL editor (as postgres), once BEFORE 067 and once AFTER.
-- BEFORE: 5 of the 13 lines say FAIL: the '067:' lines and the lines after the first of
-- them (B stays on the rack and takes the hanger). AFTER: all 13 PASS. Same harness as checks/065:
-- ONE transaction, aborted by the final error so nothing is saved; read the
-- report in the error box. Own data. Needs 065 and 066 applied.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated, service_role;

INSERT INTO _ctx SELECT k, gen_random_uuid() FROM unnest(ARRAY[
  'a','admin','buyer','m1','b1',
  'i1','i2','i3','i4','i5','i6','i7',
  'q1','q2','q3','q4','q5','q6','q7'
]) AS k;

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-067-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('a', 'admin', 'buyer');
UPDATE public.profiles SET stripe_payouts_enabled = true WHERE id = (SELECT v FROM _ctx WHERE k = 'a');
UPDATE public.profiles SET role = 'ADMIN' WHERE id = (SELECT v FROM _ctx WHERE k = 'admin');

INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by, status, max_hangers)
VALUES ((SELECT v FROM _ctx WHERE k = 'm1'), 'check-067', 'check', 'check', now(), now() + interval '1 day',
        10, 1, (SELECT v FROM _ctx WHERE k = 'admin'), 'ACTIVE', 50);
INSERT INTO public.qr_batches (id, name, prefix, market_id, code_count, created_by)
VALUES ((SELECT v FROM _ctx WHERE k = 'b1'), 'check-067', 'C067', (SELECT v FROM _ctx WHERE k = 'm1'),
        10, (SELECT v FROM _ctx WHERE k = 'admin'));
INSERT INTO public.qr_codes (id, code, batch_id, prefix, status)
SELECT v, 'BLOEM-C067-' || k, (SELECT v FROM _ctx WHERE k = 'b1'), 'C067', 'UNUSED' FROM _ctx WHERE k LIKE 'q%';

-- seller a: ONE paid hanger at m1, approved
INSERT INTO public.market_enrollments (market_id, seller_id, status)
VALUES ((SELECT v FROM _ctx WHERE k = 'm1'), (SELECT v FROM _ctx WHERE k = 'a'), 'APPROVED');
INSERT INTO public.hanger_rentals (market_id, seller_id, hanger_count, total_price, status)
VALUES ((SELECT v FROM _ctx WHERE k = 'm1'), (SELECT v FROM _ctx WHERE k = 'a'), 1, 1, 'CONFIRMED');

INSERT INTO public.items (id, owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price)
SELECT v, (SELECT v FROM _ctx WHERE k = 'a'), 'check-067 ' || k, 'TOPS', 'GOOD', ARRAY['x'], 'x', 'WARDROBE', 5
FROM _ctx WHERE k LIKE 'i%';

-- Run `q` as `who` with JWT sub = uid (NULL = nobody signed in). Outcome 'got':
--   'rows=N'             : no error; N rows touched (for DML)
--   '<state>:<message>'  : error; the expectation must match the SQLSTATE and be contained in the message
-- Any other result is a FAIL that shows what happened.
CREATE FUNCTION pg_temp.attempt(label text, who text, uid uuid, q text, expect text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE got text; errmsg text; state text; rc bigint;
BEGIN
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', uid, 'role', who)::text, true);
  -- older auth.uid() versions (e.g. local Supabase images) read this setting instead
  PERFORM set_config('request.jwt.claim.sub', coalesce(uid::text, ''), true);
  PERFORM set_config('request.jwt.claim.role', who, true);
  BEGIN
    EXECUTE 'SET LOCAL ROLE ' || who;
    EXECUTE q;
    GET DIAGNOSTICS rc = ROW_COUNT;
    got := 'rows=' || rc;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS errmsg = MESSAGE_TEXT, state = RETURNED_SQLSTATE;
    got := state || ':' || errmsg;
  END;
  RESET ROLE;
  -- no signed-in user left behind for the statements that follow
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', '', true);
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN got = expect OR (expect LIKE '%:%' AND got LIKE split_part(expect, ':', 1) || ':%'
                                AND position(split_part(expect, ':', 2) IN got) > 0)
         THEN 'PASS' ELSE 'FAIL (got ' || got || ', want ' || expect || ')' END);
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.attempt(text, text, uuid, text, text) TO anon, authenticated;

-- id of a user / object by key, as text for format('%L')
CREATE FUNCTION pg_temp.c(key text) RETURNS text LANGUAGE sql AS $$ SELECT v::text FROM _ctx WHERE k = key $$;
GRANT EXECUTE ON FUNCTION pg_temp.c(text) TO anon, authenticated;
CREATE FUNCTION pg_temp.u(key text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM _ctx WHERE k = key $$;

GRANT EXECUTE ON FUNCTION pg_temp.c(text), pg_temp.u(text) TO service_role;
GRANT EXECUTE ON FUNCTION pg_temp.attempt(text, text, uuid, text, text) TO service_role;
CREATE FUNCTION pg_temp.chk(label text, ok boolean) RETURNS void LANGUAGE sql AS $$
  INSERT INTO _res(test, result) VALUES (label, CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END)
$$;


-- shorthand: update a row as a user
CREATE FUNCTION pg_temp.upd(label text, who text, uid text, tbl text, setc text, idkey text, expect text)
RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.attempt(label, who, CASE WHEN uid IS NULL THEN NULL ELSE pg_temp.u(uid) END,
    format('UPDATE public.%s SET %s WHERE id = %L', tbl, setc, pg_temp.c(idkey)), expect)
$$;

-- shorthand: call the link function as a user
CREATE FUNCTION pg_temp.link(label text, who text, uid text, qr text, item text, expect text)
RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.attempt(label, who, CASE WHEN uid IS NULL THEN NULL ELSE pg_temp.u(uid) END,
    format('SELECT public.link_qr_code_to_item(%L, %L)', pg_temp.c(qr), pg_temp.c(item)), expect)
$$;
GRANT EXECUTE ON FUNCTION pg_temp.link(text, text, text, text, text, text) TO anon, authenticated, service_role;

-- an item "ready to sell" (RACK, no market, no tag) must not use the hanger
UPDATE public.items SET status = 'RACK' WHERE id = (SELECT v FROM _ctx WHERE k = 'i7');

-- ===========================================================================
-- 1 rented hanger. A = i1, B = i2
-- ===========================================================================
SELECT pg_temp.link('free hanger: link A works (a no-market RACK item does not count)', 'authenticated', 'a', 'q1', 'i1', 'rows=1');
-- a buyer puts A in the cart (done as postgres: the cart function is not under test)
UPDATE public.items SET status = 'RESERVED' WHERE id = (SELECT v FROM _ctx WHERE k = 'i1');
SELECT pg_temp.link('067: A in a cart, link B is refused (hanger limit)', 'authenticated', 'a', 'q2', 'i2', '22023:hanger limit');
SELECT pg_temp.chk('067: B was not put on the rack and its tag stays free',
  (SELECT status = 'WARDROBE' AND market_id IS NULL FROM public.items WHERE id = pg_temp.u('i2'))
  AND (SELECT status = 'UNUSED' FROM public.qr_codes WHERE id = pg_temp.u('q2')));
-- the cart is emptied / expires: A is back on the rack, the limit is unchanged
UPDATE public.items SET status = 'RACK' WHERE id = (SELECT v FROM _ctx WHERE k = 'i1');
SELECT pg_temp.link('A back on the rack from the cart: link B still refused', 'authenticated', 'a', 'q2', 'i2', '22023:hanger limit');

-- A is sold: the hanger is free
UPDATE public.items SET status = 'SOLD', sold_at = now() WHERE id = (SELECT v FROM _ctx WHERE k = 'i1');
UPDATE public.qr_codes SET status = 'SOLD' WHERE id = (SELECT v FROM _ctx WHERE k = 'q1');
SELECT pg_temp.link('A sold: link B works (sale frees the hanger)', 'authenticated', 'a', 'q2', 'i2', 'rows=1');

-- B is removed from the rack by the seller (removeFromRack: tag first, then item)
SELECT pg_temp.link('B on the rack: link C refused', 'authenticated', 'a', 'q3', 'i3', '22023:hanger limit');
SELECT pg_temp.upd('remove B: tag unlinked', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL, linked_at = NULL', 'q2', 'rows=1');
SELECT pg_temp.upd('remove B: item back to the wardrobe', 'authenticated', 'a', 'items',
  'status = ''WARDROBE'', market_id = NULL, listed_at = NULL', 'i2', 'rows=1');
SELECT pg_temp.link('B removed: link C works', 'authenticated', 'a', 'q3', 'i3', 'rows=1');

-- C goes into a cart and is then paid for (webhook): the hanger is free again
UPDATE public.items SET status = 'RESERVED' WHERE id = (SELECT v FROM _ctx WHERE k = 'i3');
SELECT pg_temp.link('067: C in a cart: link D refused', 'authenticated', 'a', 'q4', 'i4', '22023:hanger limit');
UPDATE public.items SET status = 'SOLD', buyer_id = (SELECT v FROM _ctx WHERE k = 'buyer'), sold_at = now()
 WHERE id = (SELECT v FROM _ctx WHERE k = 'i3');
UPDATE public.qr_codes SET status = 'SOLD' WHERE id = (SELECT v FROM _ctx WHERE k = 'q3');
SELECT pg_temp.link('C sold from the cart: link D works', 'authenticated', 'a', 'q4', 'i4', 'rows=1');

-- the message is unchanged
SELECT pg_temp.link('message unchanged', 'authenticated', 'a', 'q5', 'i5',
  '22023:You have reached your hanger limit. You have rented 1 hanger(s) and have already linked 1 item(s).');

-- grants are kept by CREATE OR REPLACE
SELECT pg_temp.chk('link function: SECURITY DEFINER, search_path set, authenticated only',
  (SELECT p.prosecdef AND p.proconfig::text LIKE '%search_path=public%' FROM pg_proc p WHERE p.oid = to_regprocedure('public.link_qr_code_to_item(uuid, uuid)'))
  AND has_function_privilege('authenticated', 'public.link_qr_code_to_item(uuid, uuid)', 'EXECUTE')
  AND NOT has_function_privilege('anon', 'public.link_qr_code_to_item(uuid, uuid)', 'EXECUTE'));

-- ---- result: every row must say PASS (before 067: 5 of 13 say FAIL, the '067:' lines and the ones after the first; after: all PASS) ----
DO $$
DECLARE report text;
BEGIN
  SELECT string_agg(test || '  ->  ' || result, chr(10) ORDER BY n) INTO report FROM _res;
  RAISE EXCEPTION 'RESULTS (rolled back on purpose):%', chr(10) || report;
END $$;
