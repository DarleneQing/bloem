-- Checks for migration 065. Run in the Supabase SQL editor (as postgres), once
-- BEFORE 065 (the lines for the new rules must say FAIL) and once AFTER (all PASS).
-- Same harness as checks/063: ONE transaction, aborted by the final error so
-- nothing is saved; read the report in the error box. Own data, no SKIP paths.
-- Expected outcomes: 'rows=N' or '<sqlstate>:<text in the message>'.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated, service_role;

INSERT INTO _ctx SELECT k, gen_random_uuid() FROM unnest(ARRAY[
  'a','b','buyer','admin',
  'm_ok','m_noenr','m_norent','m_limit','b_ok','b_noenr','b_norent','b_limit',
  'i_w1','i_w2','i_w3','i_w4','i_w5','i_w6','i_w7','i_rack','i_cart','i_sold','i_b','i_lim','i_flow','i_del',
  'q_ok','q_ok2','q_used','q_noenr','q_norent','q_limit','q_void','q_hand','q_sold','q_unlink','q_cart','q_lim_a','q_lim_b'
]) AS k;

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-065-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('a', 'b', 'buyer', 'admin');
UPDATE public.profiles SET stripe_payouts_enabled = true
WHERE id IN (SELECT v FROM _ctx WHERE k IN ('a', 'b'));
UPDATE public.profiles SET role = 'ADMIN' WHERE id = (SELECT v FROM _ctx WHERE k = 'admin');

INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by, status, max_hangers)
SELECT v, 'check-065-' || k, 'check', 'check', now(), now() + interval '1 day', 10, 1,
       (SELECT v FROM _ctx WHERE k = 'admin'), 'ACTIVE', 50
FROM _ctx WHERE k LIKE 'm\_%';

-- one batch per scenario
INSERT INTO public.qr_batches (id, name, prefix, market_id, code_count, created_by)
SELECT b.v, 'check-065-' || b.k, 'C065', (SELECT m.v FROM _ctx m WHERE m.k = 'm_' || substr(b.k, 3)),
       40, (SELECT v FROM _ctx WHERE k = 'admin')
FROM _ctx b WHERE b.k LIKE 'b\_%';

-- tags: which batch each belongs to
INSERT INTO public.qr_codes (id, code, batch_id, prefix, status)
SELECT q.v, 'BLOEM-C065-' || q.k, (SELECT b.v FROM _ctx b WHERE b.k = CASE q.k
    WHEN 'q_noenr' THEN 'b_noenr' WHEN 'q_norent' THEN 'b_norent'
    WHEN 'q_limit' THEN 'b_limit' WHEN 'q_lim_a' THEN 'b_limit' WHEN 'q_lim_b' THEN 'b_limit'
    ELSE 'b_ok' END),
  'C065', 'UNUSED'
FROM _ctx q WHERE q.k LIKE 'q\_%';
UPDATE public.qr_codes SET status = 'LINKED' WHERE id = (SELECT v FROM _ctx WHERE k = 'q_used');
UPDATE public.qr_codes SET status = 'INVALID', invalidated_at = now() WHERE id = (SELECT v FROM _ctx WHERE k = 'q_void');

-- items (owner a, except i_b)
INSERT INTO public.items (id, owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price, sold_at)
SELECT c.v, (SELECT o.v FROM _ctx o WHERE o.k = CASE WHEN c.k = 'i_b' THEN 'b' ELSE 'a' END),
       'check-065 ' || c.k, 'TOPS', 'GOOD', ARRAY['x'], 'x',
       CASE WHEN c.k IN ('i_rack','i_lim') THEN 'RACK' WHEN c.k = 'i_cart' THEN 'RACK'
            WHEN c.k = 'i_sold' THEN 'SOLD' ELSE 'WARDROBE' END::item_status,
       5, CASE c.k WHEN 'i_sold' THEN now() END
FROM _ctx c WHERE c.k LIKE 'i\_%';
UPDATE public.items SET market_id = (SELECT v FROM _ctx WHERE k = 'm_limit') WHERE id = (SELECT v FROM _ctx WHERE k = 'i_lim');

-- enrolments and rentals for seller a
INSERT INTO public.market_enrollments (market_id, seller_id, status)
SELECT m.v, (SELECT v FROM _ctx WHERE k = 'a'), 'APPROVED' FROM _ctx m WHERE m.k IN ('m_ok', 'm_norent', 'm_limit');
INSERT INTO public.hanger_rentals (market_id, seller_id, hanger_count, total_price, status)
SELECT (SELECT v FROM _ctx WHERE k = m.k), (SELECT v FROM _ctx WHERE k = 'a'), 5, 5, 'CONFIRMED' FROM (VALUES ('m_ok')) m(k);
INSERT INTO public.hanger_rentals (market_id, seller_id, hanger_count, total_price, status)
VALUES ((SELECT v FROM _ctx WHERE k = 'm_limit'), (SELECT v FROM _ctx WHERE k = 'a'), 1, 1, 'CONFIRMED'),
       ((SELECT v FROM _ctx WHERE k = 'm_norent'), (SELECT v FROM _ctx WHERE k = 'a'), 1, 1, 'PENDING');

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
-- shorthand: items / qr_codes / enrolments updated as a user
CREATE FUNCTION pg_temp.upd(label text, who text, uid text, tbl text, setc text, idkey text, expect text)
RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.attempt(label, who, CASE WHEN uid IS NULL THEN NULL ELSE pg_temp.u(uid) END,
    format('UPDATE public.%s SET %s WHERE id = %L', tbl, setc, pg_temp.c(idkey)), expect)
$$;
CREATE FUNCTION pg_temp.chk(label text, ok boolean) RETURNS void LANGUAGE sql AS $$
  INSERT INTO _res(test, result) VALUES (label, CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END)
$$;


-- shorthand: call the link function as a user
CREATE FUNCTION pg_temp.link(label text, who text, uid text, qr text, item text, expect text)
RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.attempt(label, who, CASE WHEN uid IS NULL THEN NULL ELSE pg_temp.u(uid) END,
    format('SELECT public.link_qr_code_to_item(%L, %L)', pg_temp.c(qr), pg_temp.c(item)), expect)
$$;
GRANT EXECUTE ON FUNCTION pg_temp.link(text, text, text, text, text, text) TO anon, authenticated, service_role;

-- ===========================================================================
-- Gap 3a: link function, one line per refusal
-- ===========================================================================
SELECT pg_temp.link('link: not signed in / visitor cannot call it', 'anon', NULL, 'q_ok', 'i_w1', '42501:permission denied');
SELECT pg_temp.link('link: refused, not the owner of the item', 'authenticated', 'a', 'q_ok', 'i_b', '42501:You do not own this item');
SELECT pg_temp.link('link: refused, item not in WARDROBE', 'authenticated', 'a', 'q_ok', 'i_rack', '22023:WARDROBE');
SELECT pg_temp.link('link: refused, tag already in use', 'authenticated', 'a', 'q_used', 'i_w1', '22023:already linked');
SELECT pg_temp.link('link: refused, tag is void', 'authenticated', 'a', 'q_void', 'i_w1', '22023:already invalid');
SELECT pg_temp.link('link: refused, no enrolment for the market', 'authenticated', 'a', 'q_noenr', 'i_w1', '42501:not registered');
SELECT pg_temp.link('link: refused, no paid (CONFIRMED) rental', 'authenticated', 'a', 'q_norent', 'i_w1', '42501:paid hanger rental');
SELECT pg_temp.link('link: refused, hanger limit reached', 'authenticated', 'a', 'q_limit', 'i_w2', '22023:hanger limit');
SELECT pg_temp.link('link: refused, seller b has no enrolment', 'authenticated', 'b', 'q_ok', 'i_b', '42501:not registered');
SELECT pg_temp.link('link: works with a paid rental', 'authenticated', 'a', 'q_ok', 'i_w1', 'rows=1');
SELECT pg_temp.chk('link: tag LINKED to the item, item RACK on the market (both written)',
  (SELECT q.status = 'LINKED' AND q.item_id = pg_temp.u('i_w1') FROM public.qr_codes q WHERE q.id = pg_temp.u('q_ok'))
  AND (SELECT i.status = 'RACK' AND i.market_id = pg_temp.u('m_ok') AND i.listed_at IS NOT NULL FROM public.items i WHERE i.id = pg_temp.u('i_w1')));
SELECT pg_temp.link('link: refused, the item is already on the rack', 'authenticated', 'a', 'q_ok2', 'i_w1', '22023:');

-- ===========================================================================
-- Gap 3a: the by-hand path is refused
-- ===========================================================================
SELECT pg_temp.upd('hand: seller sets a tag UNUSED>LINKED themselves', 'authenticated', 'a', 'qr_codes',
  format('status = ''LINKED'', item_id = %L, linked_at = now()', pg_temp.c('i_w3')), 'q_hand', '42501:');
SELECT pg_temp.upd('hand: seller puts an item on a market rack (market_id) themselves', 'authenticated', 'a', 'items',
  format('status = ''RACK'', market_id = %L', pg_temp.c('m_ok')), 'i_w3', '42501:');
SELECT pg_temp.upd('hand: seller sets market_id without a status change', 'authenticated', 'a', 'items',
  format('market_id = %L', pg_temp.c('m_ok')), 'i_w3', '42501:');
-- the re-rack sequence (review finding): leave the rack keeping the market, then come back
UPDATE public.items SET status = 'RACK', market_id = (SELECT v FROM _ctx WHERE k = 'm_ok'), listed_at = now()
 WHERE id = (SELECT v FROM _ctx WHERE k = 'i_w2');
SELECT pg_temp.upd('hand: leaving the rack while keeping the market is refused', 'authenticated', 'a', 'items',
  'status = ''WARDROBE''', 'i_w2', '42501:');
UPDATE public.items SET status = 'WARDROBE' WHERE id = (SELECT v FROM _ctx WHERE k = 'i_w2');  -- left over, as postgres
SELECT pg_temp.upd('hand: WARDROBE>RACK with the market already set is refused (re-rack)', 'authenticated', 'a', 'items',
  'status = ''RACK''', 'i_w2', '42501:');
UPDATE public.items SET market_id = NULL, listed_at = NULL WHERE id = (SELECT v FROM _ctx WHERE k = 'i_w2');
-- 3b stays
SELECT pg_temp.upd('3b: "ready to sell" WARDROBE>RACK with no market and no tag still works', 'authenticated', 'a', 'items',
  'status = ''RACK'', selling_price = 7', 'i_w4', 'rows=1');
SELECT pg_temp.upd('remove from rack: RACK>WARDROBE clears market', 'authenticated', 'a', 'items',
  'status = ''WARDROBE'', market_id = NULL, listed_at = NULL', 'i_lim', 'rows=1');
-- tag still linked (round 2): leaving or entering the rack by hand is refused
UPDATE public.items SET status = 'RACK' WHERE id = (SELECT v FROM _ctx WHERE k = 'i_lim');
UPDATE public.qr_codes SET status = 'LINKED', item_id = (SELECT v FROM _ctx WHERE k = 'i_lim'), linked_at = now()
 WHERE id = (SELECT v FROM _ctx WHERE k = 'q_lim_a');
SELECT pg_temp.upd('hand: RACK>WARDROBE keeping the tag linked is refused', 'authenticated', 'a', 'items',
  'status = ''WARDROBE'', market_id = NULL, listed_at = NULL', 'i_lim', '42501:');
UPDATE public.items SET status = 'WARDROBE' WHERE id = (SELECT v FROM _ctx WHERE k = 'i_lim');  -- left over, as postgres
SELECT pg_temp.upd('hand: WARDROBE>RACK ("ready to sell") with a tag still linked is refused', 'authenticated', 'a', 'items',
  'status = ''RACK'', selling_price = 7', 'i_lim', '42501:');
UPDATE public.qr_codes SET status = 'UNUSED', item_id = NULL, linked_at = NULL WHERE id = (SELECT v FROM _ctx WHERE k = 'q_lim_a');

-- ===========================================================================
-- Gap 1: insert guard
-- ===========================================================================
SELECT pg_temp.attempt('insert: own item in WARDROBE (what uploadItem writes)', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status) VALUES (%L, ''n'', ''TOPS'', ''GOOD'', ARRAY[''x''], ''x'', ''WARDROBE'')', pg_temp.c('a')), 'rows=1');
SELECT pg_temp.attempt('insert: with status RACK is refused', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status) VALUES (%L, ''n'', ''TOPS'', ''GOOD'', ARRAY[''x''], ''x'', ''RACK'')', pg_temp.c('a')), '42501:');
SELECT pg_temp.attempt('insert: with a buyer is refused', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status, buyer_id) VALUES (%L, ''n'', ''TOPS'', ''GOOD'', ARRAY[''x''], ''x'', ''WARDROBE'', %L)', pg_temp.c('a'), pg_temp.c('buyer')), '42501:');
SELECT pg_temp.attempt('insert: with a market is refused', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status, market_id) VALUES (%L, ''n'', ''TOPS'', ''GOOD'', ARRAY[''x''], ''x'', ''WARDROBE'', %L)', pg_temp.c('a'), pg_temp.c('m_ok')), '42501:');
SELECT pg_temp.attempt('insert: for another owner is refused', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status) VALUES (%L, ''n'', ''TOPS'', ''GOOD'', ARRAY[''x''], ''x'', ''WARDROBE'')', pg_temp.c('b')), '42501:');
SELECT pg_temp.attempt('insert: server key may write any status', 'service_role', NULL,
  format('INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price) VALUES (%L, ''n'', ''TOPS'', ''GOOD'', ARRAY[''x''], ''x'', ''RACK'', 5)', pg_temp.c('a')), 'rows=1');

-- ===========================================================================
-- Gap 2: delete guard
-- ===========================================================================
SELECT pg_temp.attempt('delete: item in RACK is refused', 'authenticated', pg_temp.u('a'),
  format('DELETE FROM public.items WHERE id = %L', pg_temp.c('i_rack')), '42501:');
SELECT pg_temp.attempt('update: seller cannot put a RACK item into RESERVED by hand', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.items SET status = ''RESERVED'' WHERE id = %L', pg_temp.c('i_cart')), '42501:');
UPDATE public.items SET status = 'RESERVED', buyer_id = NULL WHERE id = (SELECT v FROM _ctx WHERE k = 'i_cart');
SELECT pg_temp.attempt('delete: RESERVED item is refused', 'authenticated', pg_temp.u('a'),
  format('DELETE FROM public.items WHERE id = %L', pg_temp.c('i_cart')), '42501:');
SELECT pg_temp.attempt('delete: SOLD item is hidden by the delete rule (0 rows)', 'authenticated', pg_temp.u('a'),
  format('DELETE FROM public.items WHERE id = %L', pg_temp.c('i_sold')), 'rows=0');
SELECT pg_temp.attempt('delete: item in WARDROBE works', 'authenticated', pg_temp.u('a'),
  format('DELETE FROM public.items WHERE id = %L', pg_temp.c('i_del')), 'rows=1');
SELECT pg_temp.attempt('delete: admin may delete a RACK item', 'authenticated', pg_temp.u('admin'),
  format('DELETE FROM public.items WHERE id = %L', pg_temp.c('i_rack')), 'rows=1');

-- ===========================================================================
-- Gap 4: tag rule looks at the item
-- ===========================================================================
-- q_sold / q_unlink / q_cart are LINKED to items in different states (set up as postgres)
UPDATE public.qr_codes SET status = 'LINKED', item_id = (SELECT v FROM _ctx WHERE k = 'i_w5'), linked_at = now() WHERE id = (SELECT v FROM _ctx WHERE k = 'q_sold');
UPDATE public.items SET status = 'RACK' WHERE id = (SELECT v FROM _ctx WHERE k = 'i_w5');
UPDATE public.qr_codes SET status = 'LINKED', item_id = (SELECT v FROM _ctx WHERE k = 'i_w6'), linked_at = now() WHERE id = (SELECT v FROM _ctx WHERE k = 'q_unlink');
UPDATE public.items SET status = 'RACK' WHERE id = (SELECT v FROM _ctx WHERE k = 'i_w6');
UPDATE public.qr_codes SET status = 'LINKED', item_id = (SELECT v FROM _ctx WHERE k = 'i_w7'), linked_at = now() WHERE id = (SELECT v FROM _ctx WHERE k = 'q_cart');
UPDATE public.items SET status = 'RESERVED' WHERE id = (SELECT v FROM _ctx WHERE k = 'i_w7');

SELECT pg_temp.upd('tag: SOLD while its item is still RACK is refused', 'authenticated', 'a', 'qr_codes',
  'status = ''SOLD''', 'q_sold', '42501:');
SELECT pg_temp.upd('tag: unlink while its item is RESERVED is refused', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL, linked_at = NULL', 'q_cart', '42501:');
SELECT pg_temp.upd('tag: unlink while its item is RACK works (removeFromRack)', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL, linked_at = NULL', 'q_unlink', 'rows=1');
SELECT pg_temp.upd('item: owner marks RACK>SOLD', 'authenticated', 'a', 'items',
  'status = ''SOLD'', sold_at = now()', 'i_w5', 'rows=1');
SELECT pg_temp.upd('tag: SOLD after its item is SOLD works (markItemAsSold)', 'authenticated', 'a', 'qr_codes',
  'status = ''SOLD''', 'q_sold', 'rows=1');
SELECT pg_temp.upd('tag: admin may still change a tag', 'authenticated', 'admin', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL', 'q_cart', 'rows=1');

-- ===========================================================================
-- Database functions and the server key still work (they run as the owner / service_role)
-- ===========================================================================
SELECT pg_temp.attempt('server key: item RESERVED>RACK (cart expiry style)', 'service_role', NULL,
  format('UPDATE public.items SET status = ''RACK'' WHERE id = %L', pg_temp.c('i_w7')), 'rows=1');
SELECT pg_temp.attempt('server key: mark item SOLD with a buyer (Stripe webhook)', 'service_role', NULL,
  format('UPDATE public.items SET status = ''SOLD'', buyer_id = %L, sold_at = now() WHERE id = %L', pg_temp.c('buyer'), pg_temp.c('i_w7')), 'rows=1');
SELECT pg_temp.attempt('admin: edits any item', 'authenticated', pg_temp.u('admin'),
  format('UPDATE public.items SET title = ''admin'' WHERE id = %L', pg_temp.c('i_b')), 'rows=1');

-- ===========================================================================
-- Gap 5: visitors, and function settings
-- ===========================================================================
SELECT pg_temp.chk('anon has no write rights on any table in public',
  NOT EXISTS (SELECT 1 FROM pg_tables t, unnest(ARRAY['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER']) p
              WHERE t.schemaname = 'public' AND has_table_privilege('anon', format('public.%I', t.tablename), p)));
CREATE TABLE public._chk065_newtable (id int);
SELECT pg_temp.chk('a table created later gives anon no write rights (default privileges)',
  NOT EXISTS (SELECT 1 FROM unnest(ARRAY['INSERT','UPDATE','DELETE','TRUNCATE']) p
              WHERE has_table_privilege('anon', 'public._chk065_newtable', p)));
SELECT pg_temp.chk('anon can still read public tables (SELECT kept on items)', has_table_privilege('anon', 'public.items', 'SELECT'));
SELECT pg_temp.chk('link function: SECURITY DEFINER, search_path set, authenticated only',
  CASE WHEN to_regprocedure('public.link_qr_code_to_item(uuid, uuid)') IS NULL THEN false ELSE
    (SELECT p.prosecdef AND p.proconfig::text LIKE '%search_path=public%' FROM pg_proc p WHERE p.oid = to_regprocedure('public.link_qr_code_to_item(uuid, uuid)'))
    AND has_function_privilege('authenticated', 'public.link_qr_code_to_item(uuid, uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.link_qr_code_to_item(uuid, uuid)', 'EXECUTE')
  END);
SELECT pg_temp.chk('the guard functions run with the caller''s rights (not SECURITY DEFINER)',
  (SELECT count(*) = 4 AND bool_and(NOT prosecdef) FROM pg_proc
   WHERE pronamespace = 'public'::regnamespace
     AND proname IN ('guard_items_update', 'guard_items_insert', 'guard_items_delete', 'guard_qr_codes_update')));

-- ---- result: every row must say PASS ------------------------------------
DO $$
DECLARE report text;
BEGIN
  SELECT string_agg(test || '  ->  ' || result, chr(10) ORDER BY n) INTO report FROM _res;
  RAISE EXCEPTION 'RESULTS (rolled back on purpose):%', chr(10) || report;
END $$;
