-- Checks for migration 063. Run in the Supabase SQL editor (as postgres) after 063.
-- Everything runs in ONE transaction that is aborted (rolled back) by the final
-- error, so nothing is saved. Read the report in the error box: every line must
-- say PASS.
--
-- The script builds its own data (users, markets, items, QR codes, carts) inside
-- the transaction and does not depend on any existing row. There are no SKIP paths.
-- Expected outcomes are exact: 'rows=N' (the statement ran and touched N rows; an
-- UPDATE/DELETE that a rule filters out reports rows=0) or '<sqlstate>:<text in the
-- message>' for an error, so a test cannot pass on an unrelated error.
-- Roles: 'authenticated' = signed-in user, 'anon' = visitor, 'service_role' = the
-- server key. The SQL editor / pg_cron run as postgres.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated, service_role;

-- ---- own test data (as postgres; the profile trigger creates the profiles) ----
INSERT INTO _ctx VALUES ('a', gen_random_uuid()), ('b', gen_random_uuid()), ('buyer', gen_random_uuid()),
                        ('admin', gen_random_uuid()),
                        ('m1', gen_random_uuid()), ('m2', gen_random_uuid()), ('m3', gen_random_uuid()),
                        ('batch', gen_random_uuid()),
                        ('i_wardrobe', gen_random_uuid()), ('i_rack', gen_random_uuid()), ('i_cart', gen_random_uuid()),
                        ('i_sale', gen_random_uuid()), ('i_sold', gen_random_uuid()), ('i_b', gen_random_uuid()),
                        ('i_flow', gen_random_uuid()),
                        ('q1', gen_random_uuid()), ('q2', gen_random_uuid()), ('q3', gen_random_uuid()),
                        ('q4', gen_random_uuid()), ('q5', gen_random_uuid()), ('q6', gen_random_uuid()),
                        ('q7', gen_random_uuid()), ('q8', gen_random_uuid());

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-063-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('a', 'b', 'buyer', 'admin');

UPDATE public.profiles SET stripe_payouts_enabled = true
WHERE id IN (SELECT v FROM _ctx WHERE k IN ('a', 'b'));
UPDATE public.profiles SET role = 'ADMIN' WHERE id = (SELECT v FROM _ctx WHERE k = 'admin');

INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by, status, max_hangers)
SELECT v, 'check-063-' || k, 'check', 'check', now(), now() + interval '1 day', 10, 1,
       (SELECT v FROM _ctx WHERE k = 'admin'), 'ACTIVE', 50
FROM _ctx WHERE k IN ('m1', 'm2', 'm3');

INSERT INTO public.qr_batches (id, name, prefix, market_id, code_count, created_by)
VALUES ((SELECT v FROM _ctx WHERE k = 'batch'), 'check-063', 'C063', (SELECT v FROM _ctx WHERE k = 'm1'), 8,
        (SELECT v FROM _ctx WHERE k = 'admin'));
INSERT INTO public.qr_codes (id, code, batch_id, prefix)
SELECT v, 'BLOEM-C063-' || k, (SELECT v FROM _ctx WHERE k = 'batch'), 'C063' FROM _ctx WHERE k LIKE 'q_';

-- Items: owner a (WARDROBE, RACK x3, SOLD, plus one for the QR flow) and one of b's.
INSERT INTO public.items (id, owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price, sold_at)
SELECT c.v, (SELECT o.v FROM _ctx o WHERE o.k = CASE WHEN c.k = 'i_b' THEN 'b' ELSE 'a' END),
       'check-063 ' || c.k, 'TOPS', 'GOOD', ARRAY['x'], 'x',
       CASE c.k WHEN 'i_wardrobe' THEN 'WARDROBE' WHEN 'i_flow' THEN 'WARDROBE' WHEN 'i_b' THEN 'WARDROBE'
              WHEN 'i_sold' THEN 'SOLD' ELSE 'RACK' END::item_status,
       5, CASE c.k WHEN 'i_sold' THEN now() END
FROM _ctx c WHERE c.k LIKE 'i\_%';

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

-- ===========================================================================
-- items: the owner (seller a)
-- ===========================================================================
SELECT pg_temp.upd('item: owner edits title and price in WARDROBE', 'authenticated', 'a', 'items',
  'title = ''edited'', selling_price = 9', 'i_wardrobe', 'rows=1');
SELECT pg_temp.upd('item: owner edits title and price in RACK', 'authenticated', 'a', 'items',
  'title = ''edited'', selling_price = 9', 'i_rack', 'rows=1');
SELECT pg_temp.upd('item: owner moves WARDROBE > RACK (market and listed_at as the link flow sets them)', 'authenticated', 'a', 'items',
  format('status = ''RACK'', market_id = %L, listed_at = now(), updated_at = now()', pg_temp.c('m1')), 'i_wardrobe', 'rows=1');
SELECT pg_temp.upd('item: owner moves RACK > WARDROBE (market and listed_at cleared)', 'authenticated', 'a', 'items',
  'status = ''WARDROBE'', market_id = NULL, listed_at = NULL, updated_at = now()', 'i_wardrobe', 'rows=1');
SELECT pg_temp.upd('item: owner moves WARDROBE > RACK again', 'authenticated', 'a', 'items',
  'status = ''RACK''', 'i_wardrobe', 'rows=1');
SELECT pg_temp.upd('item: owner moves RACK > SOLD with sold_at', 'authenticated', 'a', 'items',
  'status = ''SOLD'', sold_at = now(), updated_at = now()', 'i_sale', 'rows=1');

SELECT pg_temp.upd('item: owner cannot move SOLD > RACK', 'authenticated', 'a', 'items',
  'status = ''RACK''', 'i_sold', '42501:cannot be changed');
SELECT pg_temp.upd('item: owner cannot move SOLD > WARDROBE', 'authenticated', 'a', 'items',
  'status = ''WARDROBE''', 'i_sale', '42501:cannot be changed');
SELECT pg_temp.upd('item: owner cannot edit a SOLD item', 'authenticated', 'a', 'items',
  'title = ''x''', 'i_sold', '42501:cannot be changed');
SELECT pg_temp.upd('item: owner cannot move WARDROBE > SOLD', 'authenticated', 'a', 'items',
  'status = ''SOLD'', sold_at = now()', 'i_flow', '42501:status change');
SELECT pg_temp.upd('item: owner cannot set RESERVED', 'authenticated', 'a', 'items',
  'status = ''RESERVED''', 'i_rack', '42501:status change');
SELECT pg_temp.upd('item: owner cannot set buyer_id by hand', 'authenticated', 'a', 'items',
  format('buyer_id = %L', pg_temp.c('buyer')), 'i_rack', '42501:may not change');
SELECT pg_temp.upd('item: owner cannot set buyer_id together with SOLD', 'authenticated', 'a', 'items',
  format('status = ''SOLD'', sold_at = now(), buyer_id = %L', pg_temp.c('buyer')), 'i_rack', '42501:may not change');
SELECT pg_temp.upd('item: owner cannot hand the item to another owner', 'authenticated', 'a', 'items',
  format('owner_id = %L', pg_temp.c('b')), 'i_rack', '42501:may not change');
SELECT pg_temp.upd('item: owner cannot change created_at', 'authenticated', 'a', 'items',
  'created_at = now() - interval ''1 year''', 'i_rack', '42501:may not change');
SELECT pg_temp.upd('item: owner cannot set sold_at by hand', 'authenticated', 'a', 'items',
  'sold_at = now()', 'i_rack', '42501:sold_at');
SELECT pg_temp.upd('item: seller b cannot update a''s item', 'authenticated', 'b', 'items',
  'title = ''x''', 'i_rack', 'rows=0');
SELECT pg_temp.upd('item: anon cannot update an item', 'anon', NULL, 'items',
  'title = ''x''', 'i_rack', '42501:permission denied');

-- ===========================================================================
-- items: the buyer's cart flow runs through the database's own functions
-- ===========================================================================
SELECT pg_temp.attempt('cart: buyer reserves the seller''s item through rpc_reserve_cart_item', 'authenticated', pg_temp.u('buyer'),
  format('SELECT * FROM public.rpc_reserve_cart_item(%L)', pg_temp.c('i_cart')), 'rows=1');
SELECT pg_temp.chk('cart: the item is RESERVED and still the seller''s',
  EXISTS (SELECT 1 FROM public.items WHERE id = pg_temp.u('i_cart') AND status = 'RESERVED' AND owner_id = pg_temp.u('a') AND buyer_id IS NULL));
SELECT pg_temp.upd('item: owner cannot change an item in a buyer''s cart', 'authenticated', 'a', 'items',
  'title = ''x''', 'i_cart', '42501:cannot be changed');
SELECT pg_temp.upd('item: owner cannot pull an item out of a buyer''s cart (RESERVED > RACK)', 'authenticated', 'a', 'items',
  'status = ''RACK''', 'i_cart', '42501:cannot be changed');
SELECT pg_temp.attempt('cart: buyer removes the cart row', 'authenticated', pg_temp.u('buyer'),
  format('DELETE FROM public.cart_items WHERE item_id = %L', pg_temp.c('i_cart')), 'rows=1');
SELECT pg_temp.chk('cart: removing the cart row returned the item to RACK',
  EXISTS (SELECT 1 FROM public.items WHERE id = pg_temp.u('i_cart') AND status = 'RACK'));

SELECT pg_temp.attempt('cart: buyer reserves the item again', 'authenticated', pg_temp.u('buyer'),
  format('SELECT * FROM public.rpc_reserve_cart_item(%L)', pg_temp.c('i_cart')), 'rows=1');
-- expiry cleanup, as pg_cron runs it (postgres)
UPDATE public.cart_items SET reserved_at = now() - interval '2 hours', expires_at = now() - interval '90 minutes' WHERE item_id = pg_temp.u('i_cart');
SELECT public.cleanup_expired_cart_items();
SELECT pg_temp.chk('cart: expired-cart cleanup removed the row and returned the item to RACK',
  NOT EXISTS (SELECT 1 FROM public.cart_items WHERE item_id = pg_temp.u('i_cart'))
  AND EXISTS (SELECT 1 FROM public.items WHERE id = pg_temp.u('i_cart') AND status = 'RACK'));

-- ===========================================================================
-- items: admin and server key are not restricted
-- ===========================================================================
SELECT pg_temp.upd('item: admin can update any item (status, buyer, sold_at)', 'authenticated', 'admin', 'items',
  format('status = ''SOLD'', buyer_id = %L, sold_at = now()', pg_temp.c('buyer')), 'i_rack', 'rows=1');
SELECT pg_temp.upd('item: admin can move a SOLD item back', 'authenticated', 'admin', 'items',
  'status = ''RACK'', buyer_id = NULL, sold_at = NULL', 'i_rack', 'rows=1');
SELECT pg_temp.upd('item: the server key can set sold, buyer and sold_at (Stripe webhook)', 'service_role', NULL, 'items',
  format('status = ''SOLD'', buyer_id = %L, sold_at = now()', pg_temp.c('buyer')), 'i_rack', 'rows=1');
SELECT pg_temp.upd('item: the server key can move SOLD back too', 'service_role', NULL, 'items',
  'status = ''RACK'', buyer_id = NULL, sold_at = NULL', 'i_rack', 'rows=1');

-- ===========================================================================
-- qr_codes
-- ===========================================================================
SELECT pg_temp.upd('qr: anon cannot update a code', 'anon', NULL, 'qr_codes',
  'status = ''INVALID''', 'q1', '42501:permission denied');
SELECT pg_temp.attempt('qr: anon can still read codes (scanning)', 'anon', NULL,
  format('SELECT * FROM public.qr_codes WHERE batch_id = %L', pg_temp.c('batch')), 'rows=8');
SELECT pg_temp.upd('qr: signed-in user cannot link a code to someone else''s item', 'authenticated', 'b', 'qr_codes',
  format('status = ''LINKED'', item_id = %L, linked_at = now()', pg_temp.c('i_wardrobe')), 'q1', '42501:row-level security');
SELECT pg_temp.upd('qr: signed-in user cannot mark an unused code LINKED with no item', 'authenticated', 'b', 'qr_codes',
  'status = ''LINKED''', 'q1', '42501:row-level security');
SELECT pg_temp.upd('qr: signed-in user cannot set an unused code INVALID', 'authenticated', 'b', 'qr_codes',
  'status = ''INVALID''', 'q1', '42501:invalid code');
SELECT pg_temp.upd('qr: signed-in user cannot set the invalidation fields', 'authenticated', 'b', 'qr_codes',
  'invalidated_at = now(), invalidation_reason = ''x''', 'q1', '42501:may not change');
SELECT pg_temp.upd('qr: signed-in user cannot change an unused code''s code', 'authenticated', 'b', 'qr_codes',
  'code = ''HACKED''', 'q1', '42501:may not change');
SELECT pg_temp.upd('qr: signed-in user cannot change an unused code''s prefix', 'authenticated', 'b', 'qr_codes',
  'prefix = ''HACKED''', 'q1', '42501:may not change');
SELECT pg_temp.upd('qr: signed-in user cannot move a code to another batch', 'authenticated', 'b', 'qr_codes',
  format('batch_id = %L', pg_temp.c('m1')), 'q1', '42501:may not change');
SELECT pg_temp.upd('qr: seller a cannot link a code to b''s item', 'authenticated', 'a', 'qr_codes',
  format('status = ''LINKED'', item_id = %L, linked_at = now()', pg_temp.c('i_b')), 'q1', '42501:row-level security');

-- the link flow of the app: code first, then the item, undo on failure
SELECT pg_temp.upd('qr: seller a links an unused code to own item', 'authenticated', 'a', 'qr_codes',
  format('status = ''LINKED'', item_id = %L, linked_at = now(), updated_at = now()', pg_temp.c('i_flow')), 'q1', 'rows=1');
SELECT pg_temp.upd('qr: ... then the item goes to RACK', 'authenticated', 'a', 'items',
  format('status = ''RACK'', market_id = %L, listed_at = now()', pg_temp.c('m1')), 'i_flow', 'rows=1');
SELECT pg_temp.upd('qr: seller a cannot change the linked code''s code', 'authenticated', 'a', 'qr_codes',
  'code = ''HACKED''', 'q1', '42501:may not change');
SELECT pg_temp.upd('qr: seller a cannot hand a linked code to b''s item', 'authenticated', 'a', 'qr_codes',
  format('item_id = %L', pg_temp.c('i_b')), 'q1', '42501:another item');
SELECT pg_temp.upd('qr: seller a cannot invalidate own linked code', 'authenticated', 'a', 'qr_codes',
  'status = ''INVALID''', 'q1', '42501:invalid code');
SELECT pg_temp.upd('qr: seller b cannot touch a''s linked code', 'authenticated', 'b', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL', 'q1', 'rows=0');
-- mark sold: item first (RACK > SOLD), then the code (LINKED > SOLD)
SELECT pg_temp.upd('qr: ... item marked sold', 'authenticated', 'a', 'items',
  'status = ''SOLD'', sold_at = now()', 'i_flow', 'rows=1');
SELECT pg_temp.upd('qr: ... linked code marked SOLD', 'authenticated', 'a', 'qr_codes',
  'status = ''SOLD'', updated_at = now()', 'q1', 'rows=1');

-- undo path ("link, then the item update fails, so unlink") and remove-from-rack
SELECT pg_temp.upd('qr: seller a links a second code to a wardrobe item', 'authenticated', 'a', 'qr_codes',
  format('status = ''LINKED'', item_id = %L, linked_at = now()', pg_temp.c('i_wardrobe')), 'q2', 'rows=1');
SELECT pg_temp.upd('qr: undo step: seller a unlinks the code (UNUSED, no item)', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL, linked_at = NULL, updated_at = now()', 'q2', 'rows=1');
SELECT pg_temp.chk('qr: the code is unused and free again',
  EXISTS (SELECT 1 FROM public.qr_codes WHERE id = pg_temp.u('q2') AND status = 'UNUSED' AND item_id IS NULL));

-- tighter QR rules: status moves, re-pointing, linked_at, invalid codes
UPDATE public.qr_codes SET status = 'LINKED', item_id = pg_temp.u('i_wardrobe'), linked_at = now() WHERE id = pg_temp.u('q7');
UPDATE public.qr_codes SET status = 'LINKED', item_id = pg_temp.u('i_rack'), linked_at = now() WHERE id = pg_temp.u('q8');
SELECT pg_temp.upd('qr: seller a cannot mark an UNUSED code SOLD', 'authenticated', 'a', 'qr_codes',
  format('status = ''SOLD'', item_id = %L', pg_temp.c('i_cart')), 'q5', '42501:status change');
SELECT pg_temp.upd('qr: seller a cannot move a SOLD code back to UNUSED', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED''', 'q1', '42501:status change');
SELECT pg_temp.upd('qr: seller a cannot move a SOLD code back to LINKED', 'authenticated', 'a', 'qr_codes',
  'status = ''LINKED''', 'q1', '42501:status change');
SELECT pg_temp.upd('qr: seller a cannot re-point a LINKED code to another own item', 'authenticated', 'a', 'qr_codes',
  format('item_id = %L', pg_temp.c('i_cart')), 'q7', '42501:another item');
SELECT pg_temp.upd('qr: seller a cannot change linked_at alone', 'authenticated', 'a', 'qr_codes',
  'linked_at = now() + interval ''1 day''', 'q7', '42501:linked_at');
SELECT pg_temp.upd('qr: an admin invalidates a LINKED code (item stays attached)', 'authenticated', 'admin', 'qr_codes',
  'status = ''INVALID'', invalidated_at = now(), invalidation_reason = ''check''', 'q8', 'rows=1');
SELECT pg_temp.upd('qr: owner cannot re-link the code an admin invalidated', 'authenticated', 'a', 'qr_codes',
  'status = ''LINKED''', 'q8', '42501:invalid code');
SELECT pg_temp.upd('qr: owner cannot unlink or sell the invalidated code either', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED'', item_id = NULL, linked_at = NULL', 'q8', '42501:invalid code');
SELECT pg_temp.upd('qr: owner cannot set own LINKED code to INVALID', 'authenticated', 'a', 'qr_codes',
  'status = ''INVALID''', 'q7', '42501:invalid code');
SELECT pg_temp.upd('qr: the server key can still re-link a code (not restricted)', 'service_role', NULL, 'qr_codes',
  'status = ''LINKED''', 'q8', 'rows=1');

-- an invalidated code is out of reach for sellers
SELECT pg_temp.upd('qr: admin can invalidate a code', 'authenticated', 'admin', 'qr_codes',
  'status = ''INVALID'', invalidated_at = now(), invalidation_reason = ''check''', 'q3', 'rows=1');
SELECT pg_temp.upd('qr: seller a cannot revive an invalidated code', 'authenticated', 'a', 'qr_codes',
  'status = ''UNUSED'', invalidated_at = NULL', 'q3', 'rows=0');
SELECT pg_temp.upd('qr: seller a cannot link an invalidated code', 'authenticated', 'a', 'qr_codes',
  format('status = ''LINKED'', item_id = %L', pg_temp.c('i_wardrobe')), 'q3', 'rows=0');
SELECT pg_temp.upd('qr: the server key can update a code', 'service_role', NULL, 'qr_codes',
  'status = ''INVALID'', invalidated_at = now()', 'q4', 'rows=1');

-- ===========================================================================
-- market_enrollments (guard)
-- ===========================================================================
SELECT pg_temp.attempt('enrolment: seller inserts a PENDING enrolment with approved_at set', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.market_enrollments (market_id, seller_id, status, approved_at) VALUES (%L, %L, %L, now())',
         pg_temp.c('m2'), pg_temp.c('a'), 'PENDING'), 'rows=1');
SELECT pg_temp.chk('enrolment: approved_at stayed empty on the seller insert',
  (SELECT approved_at IS NULL FROM public.market_enrollments WHERE market_id = pg_temp.u('m2') AND seller_id = pg_temp.u('a')));
SELECT pg_temp.attempt('enrolment: seller sets approved_at on own PENDING enrolment', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET approved_at = now() WHERE market_id = %L AND seller_id = %L', pg_temp.c('m2'), pg_temp.c('a')), 'rows=1');
SELECT pg_temp.chk('enrolment: approved_at stayed empty on the seller update',
  (SELECT approved_at IS NULL FROM public.market_enrollments WHERE market_id = pg_temp.u('m2') AND seller_id = pg_temp.u('a')));
SELECT pg_temp.attempt('enrolment: seller cannot move own PENDING enrolment to another market', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET market_id = %L WHERE market_id = %L AND seller_id = %L', pg_temp.c('m3'), pg_temp.c('m2'), pg_temp.c('a')),
  '42501:may not change');
SELECT pg_temp.attempt('enrolment: seller can edit the application of own PENDING enrolment', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET wants_to_volunteer = true WHERE market_id = %L AND seller_id = %L', pg_temp.c('m2'), pg_temp.c('a')), 'rows=1');
SELECT pg_temp.attempt('enrolment: an admin approves (status and approved_at are saved)', 'authenticated', pg_temp.u('admin'),
  format('UPDATE public.market_enrollments SET status = %L, approved_at = now() WHERE market_id = %L AND seller_id = %L', 'APPROVED', pg_temp.c('m2'), pg_temp.c('a')), 'rows=1');
SELECT pg_temp.chk('enrolment: approved_at is set after the admin approval',
  (SELECT approved_at IS NOT NULL AND status = 'APPROVED' FROM public.market_enrollments WHERE market_id = pg_temp.u('m2') AND seller_id = pg_temp.u('a')));
SELECT pg_temp.attempt('enrolment: an admin can move an enrolment to another market', 'authenticated', pg_temp.u('admin'),
  format('UPDATE public.market_enrollments SET market_id = %L WHERE market_id = %L AND seller_id = %L', pg_temp.c('m3'), pg_temp.c('m2'), pg_temp.c('a')), 'rows=1');

-- a rejected seller can still resubmit
INSERT INTO public.market_enrollments (market_id, seller_id, status) VALUES (pg_temp.u('m2'), pg_temp.u('b'), 'REJECTED');
SELECT pg_temp.attempt('enrolment: a rejected seller resubmits (REJECTED > PENDING)', 'authenticated', pg_temp.u('b'),
  format('UPDATE public.market_enrollments SET status = %L, item_count = 3 WHERE market_id = %L AND seller_id = %L', 'PENDING', pg_temp.c('m2'), pg_temp.c('b')), 'rows=1');

-- ===========================================================================
-- grants and function settings
-- ===========================================================================
SELECT pg_temp.chk('anon has no INSERT/UPDATE/DELETE/TRUNCATE on items and qr_codes',
  NOT EXISTS (SELECT 1 FROM unnest(ARRAY['public.items', 'public.qr_codes']) t, unnest(ARRAY['INSERT', 'UPDATE', 'DELETE', 'TRUNCATE']) p
              WHERE has_table_privilege('anon', t, p)));
SELECT pg_temp.chk('the three guard functions run with the caller''s rights (not SECURITY DEFINER)',
  (SELECT count(*) = 3 AND bool_and(NOT prosecdef) FROM pg_proc
   WHERE pronamespace = 'public'::regnamespace
     AND proname IN ('guard_items_update', 'guard_qr_codes_update', 'guard_market_enrollments_write')));
SELECT pg_temp.chk('triggers are installed on items, qr_codes and market_enrollments',
  (SELECT count(*) = 3 FROM pg_trigger WHERE NOT tgisinternal
   AND tgname IN ('guard_items_update', 'guard_qr_codes_update', 'guard_market_enrollments_write')));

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
