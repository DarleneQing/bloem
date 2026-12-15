-- Checks for migration 062. Run in the Supabase SQL editor (as postgres) after 062.
-- Everything runs in ONE transaction that is aborted (rolled back) by the final
-- error, so nothing is saved. Read the report in the error box: every line must
-- say PASS.
--
-- The script builds its own data (users, markets, an item, a cart) inside the
-- transaction and does not depend on any existing row. There are no SKIP paths.
-- Expected outcomes are exact: 'rows=N' (the statement ran and touched N rows; an
-- UPDATE/DELETE that a rule filters out reports rows=0) or '<sqlstate>:<text in the
-- message>' for an error, so a test cannot pass on an unrelated error.

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
GRANT ALL ON _ctx, _res, _res_n_seq TO anon, authenticated;

-- ---- own test data (as postgres; the profile trigger creates the profiles) ----
INSERT INTO _ctx VALUES ('a', gen_random_uuid()), ('b', gen_random_uuid()), ('buyer', gen_random_uuid()),
                        ('buyer2', gen_random_uuid()), ('admin', gen_random_uuid()),
                        ('m1', gen_random_uuid()), ('m2', gen_random_uuid()),
                        ('item', gen_random_uuid()), ('item2', gen_random_uuid());

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-062-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('a', 'b', 'buyer', 'buyer2', 'admin');

-- a and b are active sellers; admin has the ADMIN role (set before any JWT claim exists).
UPDATE public.profiles SET stripe_payouts_enabled = true
WHERE id IN (SELECT v FROM _ctx WHERE k IN ('a', 'b'));
UPDATE public.profiles SET role = 'ADMIN' WHERE id = (SELECT v FROM _ctx WHERE k = 'admin');

-- m1: active market where a and b are approved (rentals). m2: nobody enrolled yet (enrolments).
INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by, status, max_hangers)
SELECT v, 'check-062-' || k, 'check', 'check', now(), now() + interval '1 day', 10, 1,
       (SELECT v FROM _ctx WHERE k = 'admin'), 'ACTIVE', 50
FROM _ctx WHERE k IN ('m1', 'm2');

INSERT INTO public.market_enrollments (market_id, seller_id, status)
SELECT (SELECT v FROM _ctx WHERE k = 'm1'), v, 'APPROVED' FROM _ctx WHERE k IN ('a', 'b');

-- Two items of seller a on the rack; one cart for each buyer.
INSERT INTO public.items (id, owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price)
SELECT v, (SELECT v FROM _ctx WHERE k = 'a'), 'check-062 ' || k, 'TOPS', 'GOOD', ARRAY['x'], 'x', 'RACK', 5
FROM _ctx WHERE k IN ('item', 'item2');
INSERT INTO public.carts (user_id) SELECT v FROM _ctx WHERE k IN ('buyer', 'buyer2');

INSERT INTO public.notifications (user_id, type, title, message)
SELECT (SELECT v FROM _ctx WHERE k = 'a'), (SELECT enumlabel::text FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid
                                            WHERE t.typname = 'notification_type' ORDER BY e.enumsortorder LIMIT 1)::notification_type,
       'check-062', 'check-062';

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

-- ===========================================================================
-- hanger_rentals
-- ===========================================================================
SELECT pg_temp.attempt('rental: seller a creates a rental through the function', 'authenticated', pg_temp.u('a'),
  format('SELECT * FROM public.rpc_create_hanger_rental(%L, 2)', pg_temp.c('m1')), 'rows=1');
INSERT INTO _ctx SELECT 'rental', id FROM public.hanger_rentals
WHERE seller_id = pg_temp.u('a') AND market_id = pg_temp.u('m1') LIMIT 1;

SELECT pg_temp.attempt('rental: seller cannot insert a CONFIRMED rental directly', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.hanger_rentals (market_id, seller_id, hanger_count, total_price, status) VALUES (%L, %L, 1, 0, %L)',
         pg_temp.c('m1'), pg_temp.c('a'), 'CONFIRMED'), '42501:row-level security');
SELECT pg_temp.attempt('rental: seller cannot insert a PENDING rental directly', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.hanger_rentals (market_id, seller_id, hanger_count, total_price, status) VALUES (%L, %L, 1, 0, %L)',
         pg_temp.c('m1'), pg_temp.c('a'), 'PENDING'), '42501:row-level security');
SELECT pg_temp.attempt('rental: seller cannot confirm own rental directly', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.hanger_rentals SET status = %L, payment_confirmed_at = now() WHERE id = %L', 'CONFIRMED', pg_temp.c('rental')), 'rows=0');
SELECT pg_temp.attempt('rental: seller cannot change count or price directly', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.hanger_rentals SET hanger_count = 40, total_price = 0 WHERE id = %L', pg_temp.c('rental')), 'rows=0');
SELECT pg_temp.attempt('rental: seller cannot delete own rental directly', 'authenticated', pg_temp.u('a'),
  format('DELETE FROM public.hanger_rentals WHERE id = %L', pg_temp.c('rental')), 'rows=0');
INSERT INTO _res(test, result)
SELECT 'rental: the rental is untouched after the direct attempts',
  CASE WHEN status = 'PENDING' AND hanger_count = 2 AND total_price = 2 THEN 'PASS' ELSE 'FAIL (' || status || ', ' || hanger_count || ')' END
FROM public.hanger_rentals WHERE id = pg_temp.u('rental');

SELECT pg_temp.attempt('rental: seller b cannot update a''s rental directly', 'authenticated', pg_temp.u('b'),
  format('UPDATE public.hanger_rentals SET hanger_count = 1 WHERE id = %L', pg_temp.c('rental')), 'rows=0');
SELECT pg_temp.attempt('rental: seller b cannot delete a''s rental directly', 'authenticated', pg_temp.u('b'),
  format('DELETE FROM public.hanger_rentals WHERE id = %L', pg_temp.c('rental')), 'rows=0');
SELECT pg_temp.attempt('rental: seller b cannot change a''s rental through the function', 'authenticated', pg_temp.u('b'),
  format('SELECT * FROM public.rpc_update_hanger_rental_quantity(%L, 3)', pg_temp.c('rental')), '40401:not editable');
SELECT pg_temp.attempt('rental: seller b cannot cancel a''s rental through the function', 'authenticated', pg_temp.u('b'),
  format('SELECT public.rpc_cancel_hanger_rental(%L)', pg_temp.c('rental')), '40401:not cancellable');

SELECT pg_temp.attempt('rental: seller a changes the quantity through the function', 'authenticated', pg_temp.u('a'),
  format('SELECT * FROM public.rpc_update_hanger_rental_quantity(%L, 3)', pg_temp.c('rental')), 'rows=1');
INSERT INTO _res(test, result)
SELECT 'rental: the quantity is 3 and the price 3',
  CASE WHEN hanger_count = 3 AND total_price = 3 AND status = 'PENDING' THEN 'PASS' ELSE 'FAIL' END
FROM public.hanger_rentals WHERE id = pg_temp.u('rental');

SELECT pg_temp.attempt('rental: seller a cancels through the function', 'authenticated', pg_temp.u('a'),
  format('SELECT public.rpc_cancel_hanger_rental(%L)', pg_temp.c('rental')), 'rows=1');
INSERT INTO _res(test, result)
SELECT 'rental: the rental is CANCELLED',
  CASE WHEN status = 'CANCELLED' THEN 'PASS' ELSE 'FAIL' END
FROM public.hanger_rentals WHERE id = pg_temp.u('rental');
-- cancelling takes the seller off the market's vendor count (the count trigger now
-- runs with the function's rights; before 062 it ran as the seller and was refused silently)
INSERT INTO _res(test, result)
SELECT 'rental: market vendor count is back to 0 after create + cancel',
  CASE WHEN current_vendors = 0 THEN 'PASS' ELSE 'FAIL (current_vendors = ' || current_vendors || ')' END
FROM public.markets WHERE id = pg_temp.u('m1');

SELECT pg_temp.attempt('rental: seller a creates a second rental', 'authenticated', pg_temp.u('a'),
  format('SELECT * FROM public.rpc_create_hanger_rental(%L, 1)', pg_temp.c('m1')), 'rows=1');
INSERT INTO _ctx SELECT 'rental2', id FROM public.hanger_rentals
WHERE seller_id = pg_temp.u('a') AND market_id = pg_temp.u('m1') AND status = 'PENDING' LIMIT 1;
SELECT pg_temp.attempt('rental: an admin can still confirm a rental (admin rules unchanged)', 'authenticated', pg_temp.u('admin'),
  format('UPDATE public.hanger_rentals SET status = %L, payment_confirmed_at = now() WHERE id = %L', 'CONFIRMED', pg_temp.c('rental2')), 'rows=1');
SELECT pg_temp.attempt('rental: seller a still reads own rentals', 'authenticated', pg_temp.u('a'),
  'SELECT * FROM public.hanger_rentals WHERE seller_id = auth.uid()', 'rows=2');

INSERT INTO _res(test, result)
SELECT 'rental: update and cancel functions are SECURITY DEFINER with search_path public, extensions; grants as 061 set them',
  CASE WHEN count(*) = 3 AND bool_and(prosecdef) AND bool_and(proconfig = ARRAY['search_path=public, extensions'])
        AND bool_and(has_function_privilege('authenticated', oid, 'EXECUTE'))
        AND bool_and(NOT has_function_privilege('anon', oid, 'EXECUTE'))
       THEN 'PASS' ELSE 'FAIL' END
FROM pg_proc WHERE pronamespace = 'public'::regnamespace
  AND proname IN ('rpc_create_hanger_rental', 'rpc_update_hanger_rental_quantity', 'rpc_cancel_hanger_rental');

-- ===========================================================================
-- market_enrollments (market m2)
-- ===========================================================================
SELECT pg_temp.attempt('enrolment: seller cannot insert an APPROVED enrolment', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.market_enrollments (market_id, seller_id, status) VALUES (%L, %L, %L)', pg_temp.c('m2'), pg_temp.c('a'), 'APPROVED'),
  '42501:row-level security');
SELECT pg_temp.attempt('enrolment: seller cannot insert a REJECTED enrolment', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.market_enrollments (market_id, seller_id, status) VALUES (%L, %L, %L)', pg_temp.c('m2'), pg_temp.c('a'), 'REJECTED'),
  '42501:row-level security');
SELECT pg_temp.attempt('enrolment: seller cannot insert an enrolment for someone else', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.market_enrollments (market_id, seller_id, status) VALUES (%L, %L, %L)', pg_temp.c('m2'), pg_temp.c('b'), 'PENDING'),
  '42501:row-level security');
SELECT pg_temp.attempt('enrolment: seller can insert a PENDING enrolment', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO public.market_enrollments (market_id, seller_id, status) VALUES (%L, %L, %L)', pg_temp.c('m2'), pg_temp.c('a'), 'PENDING'),
  'rows=1');
SELECT pg_temp.attempt('enrolment: an insert without a status gets the PENDING default', 'authenticated', pg_temp.u('b'),
  format('INSERT INTO public.market_enrollments (market_id, seller_id) VALUES (%L, %L)', pg_temp.c('m2'), pg_temp.c('b')),
  'rows=1');
SELECT pg_temp.attempt('enrolment: seller cannot approve own PENDING enrolment', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET status = %L WHERE market_id = %L AND seller_id = %L', 'APPROVED', pg_temp.c('m2'), pg_temp.c('a')),
  '42501:row-level security');
SELECT pg_temp.attempt('enrolment: seller can edit own PENDING application (stays PENDING)', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET item_count = 7, status = %L WHERE market_id = %L AND seller_id = %L', 'PENDING', pg_temp.c('m2'), pg_temp.c('a')),
  'rows=1');
SELECT pg_temp.attempt('enrolment: an admin can approve (admin rules unchanged)', 'authenticated', pg_temp.u('admin'),
  format('UPDATE public.market_enrollments SET status = %L WHERE market_id = %L AND seller_id = %L', 'APPROVED', pg_temp.c('m2'), pg_temp.c('a')),
  'rows=1');
SELECT pg_temp.attempt('enrolment: an approved seller cannot edit the row', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET item_count = 9 WHERE market_id = %L AND seller_id = %L', pg_temp.c('m2'), pg_temp.c('a')),
  'rows=0');
SELECT pg_temp.attempt('enrolment: an approved seller cannot set it back to PENDING', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.market_enrollments SET status = %L WHERE market_id = %L AND seller_id = %L', 'PENDING', pg_temp.c('m2'), pg_temp.c('a')),
  'rows=0');
INSERT INTO _res(test, result)
SELECT 'enrolment: a''s enrolment is still APPROVED with item_count 7',
  CASE WHEN status = 'APPROVED' AND item_count = 7 THEN 'PASS' ELSE 'FAIL' END
FROM public.market_enrollments WHERE market_id = pg_temp.u('m2') AND seller_id = pg_temp.u('a');

SELECT pg_temp.attempt('enrolment: an admin can reject', 'authenticated', pg_temp.u('admin'),
  format('UPDATE public.market_enrollments SET status = %L WHERE market_id = %L AND seller_id = %L', 'REJECTED', pg_temp.c('m2'), pg_temp.c('b')),
  'rows=1');
SELECT pg_temp.attempt('enrolment: a rejected seller cannot jump to APPROVED', 'authenticated', pg_temp.u('b'),
  format('UPDATE public.market_enrollments SET status = %L WHERE market_id = %L AND seller_id = %L', 'APPROVED', pg_temp.c('m2'), pg_temp.c('b')),
  '42501:row-level security');
SELECT pg_temp.attempt('enrolment: a rejected seller can resubmit as PENDING', 'authenticated', pg_temp.u('b'),
  format('UPDATE public.market_enrollments SET status = %L WHERE market_id = %L AND seller_id = %L', 'PENDING', pg_temp.c('m2'), pg_temp.c('b')),
  'rows=1');
SELECT pg_temp.attempt('enrolment: a seller can still delete own enrolment', 'authenticated', pg_temp.u('b'),
  format('DELETE FROM public.market_enrollments WHERE market_id = %L AND seller_id = %L', pg_temp.c('m2'), pg_temp.c('b')),
  'rows=1');

-- ===========================================================================
-- cart_items
-- ===========================================================================
SELECT pg_temp.attempt('cart: buyer cannot insert a cart row directly', 'authenticated', pg_temp.u('buyer'),
  format('INSERT INTO public.cart_items (cart_id, item_id, expires_at) SELECT id, %L, now() + interval %L FROM public.carts WHERE user_id = %L',
         pg_temp.c('item2'), '10 minutes', pg_temp.c('buyer')),
  '42501:');
SELECT pg_temp.attempt('cart: buyer reserves an item through the function', 'authenticated', pg_temp.u('buyer'),
  format('SELECT * FROM public.rpc_reserve_cart_item(%L)', pg_temp.c('item')), 'rows=1');
INSERT INTO _ctx SELECT 'cart_item', id FROM public.cart_items WHERE item_id = pg_temp.u('item');

SELECT pg_temp.attempt('cart: buyer cannot change reserved_at', 'authenticated', pg_temp.u('buyer'),
  format('UPDATE public.cart_items SET reserved_at = now() + interval %L, expires_at = now() + interval %L WHERE id = %L',
         '30 minutes', '60 minutes', pg_temp.c('cart_item')), '42501:permission denied');
SELECT pg_temp.attempt('cart: buyer cannot change item_id', 'authenticated', pg_temp.u('buyer'),
  format('UPDATE public.cart_items SET item_id = %L WHERE id = %L', pg_temp.c('item2'), pg_temp.c('cart_item')), '42501:permission denied');
SELECT pg_temp.attempt('cart: buyer cannot change cart_id', 'authenticated', pg_temp.u('buyer'),
  format('UPDATE public.cart_items SET cart_id = (SELECT id FROM public.carts WHERE user_id = %L) WHERE id = %L',
         pg_temp.c('buyer2'), pg_temp.c('cart_item')), '42501:permission denied');
SELECT pg_temp.attempt('cart: buyer extends (the three columns the extend route writes)', 'authenticated', pg_temp.u('buyer'),
  format('UPDATE public.cart_items SET expires_at = reserved_at + interval %L, reservation_count = 2, last_extended_at = now() WHERE id = %L',
         '30 minutes', pg_temp.c('cart_item')), 'rows=1');
SELECT pg_temp.attempt('cart: the 1-hour cap holds', 'authenticated', pg_temp.u('buyer'),
  format('UPDATE public.cart_items SET expires_at = reserved_at + interval %L WHERE id = %L', '2 hours', pg_temp.c('cart_item')),
  'P0001:cannot exceed 1 hour');
SELECT pg_temp.attempt('cart: another buyer cannot extend this row', 'authenticated', pg_temp.u('buyer2'),
  format('UPDATE public.cart_items SET expires_at = reserved_at + interval %L WHERE id = %L', '40 minutes', pg_temp.c('cart_item')), 'rows=0');
SELECT pg_temp.attempt('cart: another buyer cannot remove this row', 'authenticated', pg_temp.u('buyer2'),
  format('DELETE FROM public.cart_items WHERE id = %L', pg_temp.c('cart_item')), 'rows=0');
SELECT pg_temp.attempt('cart: buyer removes the row', 'authenticated', pg_temp.u('buyer'),
  format('DELETE FROM public.cart_items WHERE id = %L', pg_temp.c('cart_item')), 'rows=1');
INSERT INTO _res(test, result)
SELECT 'cart: removing the row returned the item to the rack',
  CASE WHEN status = 'RACK' THEN 'PASS' ELSE 'FAIL (' || status || ')' END
FROM public.items WHERE id = pg_temp.u('item');
SELECT pg_temp.attempt('cart: buyer can reserve again after removing', 'authenticated', pg_temp.u('buyer'),
  format('SELECT * FROM public.rpc_reserve_cart_item(%L)', pg_temp.c('item')), 'rows=1');

-- ===========================================================================
-- notifications
-- ===========================================================================
SELECT pg_temp.attempt('notification: user cannot reassign own notification', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.notifications SET user_id = %L WHERE user_id = %L', pg_temp.c('b'), pg_temp.c('a')), '42501:row-level security');
SELECT pg_temp.attempt('notification: user can still mark own notification read', 'authenticated', pg_temp.u('a'),
  format('UPDATE public.notifications SET read = true WHERE user_id = %L', pg_temp.c('a')), 'rows=1');
SELECT pg_temp.attempt('notification: another user cannot update it', 'authenticated', pg_temp.u('b'),
  format('UPDATE public.notifications SET read = false WHERE user_id = %L', pg_temp.c('a')), 'rows=0');
INSERT INTO _res(test, result)
SELECT 'notification: the update rule has an explicit WITH CHECK',
  CASE WHEN count(*) = 1 AND bool_and(with_check IS NOT NULL) THEN 'PASS' ELSE 'FAIL' END
FROM pg_policies WHERE schemaname = 'public' AND tablename = 'notifications' AND cmd = 'UPDATE';

-- ===========================================================================
-- market-images bucket (storage.objects)
-- ===========================================================================
SELECT pg_temp.attempt('market-images: a non-admin cannot upload', 'authenticated', pg_temp.u('a'),
  format('INSERT INTO storage.objects (bucket_id, name, owner) VALUES (%L, %L, %L)', 'market-images', 'check-062-a.png', pg_temp.c('a')),
  '42501:row-level security');
SELECT pg_temp.attempt('market-images: a visitor who is not signed in cannot upload', 'anon', NULL,
  format('INSERT INTO storage.objects (bucket_id, name) VALUES (%L, %L)', 'market-images', 'check-062-anon.png'), '42501:');
SELECT pg_temp.attempt('market-images: an admin can upload', 'authenticated', pg_temp.u('admin'),
  format('INSERT INTO storage.objects (bucket_id, name, owner) VALUES (%L, %L, %L)', 'market-images', 'check-062-admin.png', pg_temp.c('admin')),
  'rows=1');
SELECT pg_temp.attempt('market-images: a non-admin cannot replace an image', 'authenticated', pg_temp.u('a'),
  format('UPDATE storage.objects SET name = %L WHERE bucket_id = %L AND name = %L', 'check-062-hijack.png', 'market-images', 'check-062-admin.png'), 'rows=0');
SELECT pg_temp.attempt('market-images: an admin can replace an image', 'authenticated', pg_temp.u('admin'),
  format('UPDATE storage.objects SET name = %L WHERE bucket_id = %L AND name = %L', 'check-062-admin2.png', 'market-images', 'check-062-admin.png'), 'rows=1');
SELECT pg_temp.attempt('market-images: an admin cannot move an image to another bucket', 'authenticated', pg_temp.u('admin'),
  format('UPDATE storage.objects SET bucket_id = %L WHERE bucket_id = %L AND name = %L', 'items-images-full', 'market-images', 'check-062-admin2.png'), '42501:row-level security');
-- Only this script's own object: the production bucket holds real images.
SELECT pg_temp.attempt('market-images: anyone can still read', 'anon', NULL,
  format('SELECT * FROM storage.objects WHERE bucket_id = %L AND name = %L', 'market-images', 'check-062-admin2.png'), 'rows=1');
-- Production blocks direct DELETE on storage tables (protect_delete trigger: use the
-- Storage API), so a delete cannot be tried here. Check the rule itself instead:
-- exactly one DELETE rule for the bucket and it requires is_admin().
INSERT INTO _res(test, result)
SELECT 'market-images: the only DELETE rule for the bucket is admin-only',
  CASE WHEN count(*) = 1 AND bool_and(qual ILIKE '%is_admin()%') THEN 'PASS' ELSE 'FAIL (' || count(*) || ' rule(s))' END
FROM pg_policies
WHERE schemaname = 'storage' AND tablename = 'objects' AND cmd IN ('DELETE', 'ALL')
  AND qual ILIKE '%market-images%';

-- ===========================================================================
-- anon holds no write right on the four tables
-- ===========================================================================
INSERT INTO _res(test, result)
SELECT 'anon has no ' || p || ' on ' || t,
  CASE WHEN NOT has_table_privilege('anon', 'public.' || t, p) THEN 'PASS' ELSE 'FAIL' END
FROM (VALUES ('hanger_rentals'), ('market_enrollments'), ('cart_items'), ('notifications')) AS tt(t)
CROSS JOIN (VALUES ('INSERT'), ('UPDATE'), ('DELETE'), ('TRUNCATE')) AS pp(p);
SELECT pg_temp.attempt('anon cannot insert a notification', 'anon', NULL,
  format('INSERT INTO public.notifications (user_id, type, title, message) VALUES (%L, (SELECT enumlabel::text FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid WHERE t.typname = %L LIMIT 1)::notification_type, %L, %L)',
         pg_temp.c('a'), 'notification_type', 'x', 'x'), '42501:permission denied');
SELECT pg_temp.attempt('anon still reads nothing it did not before (rentals are signed-in only)', 'anon', NULL,
  'SELECT * FROM public.hanger_rentals', 'rows=0');

-- cart_items grants for signed-in users: UPDATE only on the three columns, no INSERT
INSERT INTO _res(test, result)
SELECT 'cart_items: authenticated can update exactly expires_at, reservation_count, last_extended_at',
  CASE WHEN (SELECT array_agg(attname::text ORDER BY attname) FROM pg_attribute
             WHERE attrelid = 'public.cart_items'::regclass AND attnum > 0 AND NOT attisdropped
               AND has_column_privilege('authenticated', 'public.cart_items', attname, 'UPDATE'))
          = ARRAY['expires_at', 'last_extended_at', 'reservation_count']
        AND NOT has_table_privilege('authenticated', 'public.cart_items', 'INSERT')
       THEN 'PASS' ELSE 'FAIL' END;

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
