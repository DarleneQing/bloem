-- Checks for migration 066 (account suspension). Run in the Supabase SQL editor (as
-- postgres), once BEFORE 066 (the suspension lines must say FAIL) and once AFTER (all
-- PASS). Same harness as checks/065: ONE transaction, aborted by the final error so
-- nothing is saved; read the report in the error box. Own data, no SKIP paths.
-- Expected outcomes: 'rows=N' or '<sqlstate>:<text in the message>'.
--
-- Story: seller `s` is a normal seller first (phase 1: normal flows still work, and
-- the tag rule), is then suspended by an admin (phase 2: the summary, what changed,
-- what is untouched, and every refusal), then unsuspended (phase 3).

BEGIN;

CREATE TEMP TABLE _ctx (k text PRIMARY KEY, v uuid);
CREATE TEMP TABLE _res (n serial, test text, result text);
CREATE TEMP TABLE _sum (j jsonb);
GRANT ALL ON _ctx, _res, _res_n_seq, _sum TO anon, authenticated, service_role;

INSERT INTO _ctx SELECT k, gen_random_uuid() FROM unnest(ARRAY[
  's','n','o','admin','admin2',
  'm_up','m_up2','m_past','m_pend','m_rej',
  'b_up','b_pend','b_rej',
  'i_w','i_w2','i_w3','i_w4','i_rack','i_inb','i_o','i_o2','i_x','i_new',
  'q_link','q_link2','q_pend','q_rej','q_rack','q_inb','q_link4',
  'e_up','e_up2','e_past','e_pend','e_rej',
  'r_up','r_up2','r_past'
]) AS k;

INSERT INTO auth.users (id, instance_id, aud, role, email)
SELECT v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
       k || '-066-' || v || '@example.invalid'
FROM _ctx WHERE k IN ('s', 'n', 'o', 'admin', 'admin2');
UPDATE public.profiles SET stripe_payouts_enabled = true, wardrobe_status = 'PUBLIC'
WHERE id IN (SELECT v FROM _ctx WHERE k IN ('s', 'o'));
UPDATE public.profiles SET role = 'ADMIN' WHERE id IN (SELECT v FROM _ctx WHERE k IN ('admin', 'admin2'));

-- markets: m_up, m_up2, m_pend, m_rej have not ended; m_past has
INSERT INTO public.markets (id, name, location_name, location_address, start_date, end_date,
                            max_vendors, hanger_price, created_by, status, max_hangers)
SELECT v, 'check-066-' || k, 'check', 'check',
       CASE WHEN k = 'm_past' THEN now() - interval '2 days' ELSE now() END,
       CASE WHEN k = 'm_past' THEN now() - interval '1 day' ELSE now() + interval '1 day' END,
       10, 1, (SELECT v FROM _ctx WHERE k = 'admin'), 'ACTIVE', 50
FROM _ctx WHERE k LIKE 'm\_%';

INSERT INTO public.qr_batches (id, name, prefix, market_id, code_count, created_by)
SELECT b.v, 'check-066-' || b.k, 'C066', (SELECT m.v FROM _ctx m WHERE m.k = 'm_' || substr(b.k, 3)),
       40, (SELECT v FROM _ctx WHERE k = 'admin')
FROM _ctx b WHERE b.k LIKE 'b\_%';

INSERT INTO public.qr_codes (id, code, batch_id, prefix, status)
SELECT q.v, 'BLOEM-C066-' || q.k,
       (SELECT b.v FROM _ctx b WHERE b.k = CASE q.k WHEN 'q_pend' THEN 'b_pend' WHEN 'q_rej' THEN 'b_rej' ELSE 'b_up' END),
       'C066', 'UNUSED'
FROM _ctx q WHERE q.k LIKE 'q\_%';

-- items: s owns i_w..i_w4 (wardrobe), i_rack and i_inb (on the rack at m_up, tagged); o owns i_o, i_o2, i_x
INSERT INTO public.items (id, owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price, market_id)
SELECT c.v, (SELECT o.v FROM _ctx o WHERE o.k = CASE WHEN c.k IN ('i_o','i_o2','i_x') THEN 'o' ELSE 's' END),
       'check-066 ' || c.k, 'TOPS', 'GOOD', ARRAY['x'], 'x',
       CASE WHEN c.k IN ('i_rack','i_inb','i_o','i_o2','i_x') THEN 'RACK' ELSE 'WARDROBE' END::item_status,
       5, CASE WHEN c.k IN ('i_rack','i_inb') THEN (SELECT v FROM _ctx WHERE k = 'm_up') END
FROM _ctx c WHERE c.k LIKE 'i\_%' AND c.k <> 'i_new';
UPDATE public.qr_codes SET status = 'LINKED', linked_at = now(),
  item_id = (SELECT v FROM _ctx WHERE k = CASE id WHEN (SELECT v FROM _ctx WHERE k='q_rack') THEN 'i_rack' ELSE 'i_inb' END)
WHERE id IN (SELECT v FROM _ctx WHERE k IN ('q_rack', 'q_inb'));

-- registrations of s: two approved for upcoming markets, one approved for the past market,
-- one waiting, one rejected. The application answers (item_count 7) must survive.
INSERT INTO public.market_enrollments (id, market_id, seller_id, status, approved_at, item_count)
SELECT (SELECT v FROM _ctx WHERE k = e.k), (SELECT v FROM _ctx WHERE k = e.m), (SELECT v FROM _ctx WHERE k = 's'),
       e.st::market_enrollment_status, CASE WHEN e.st = 'APPROVED' THEN now() END, 7
FROM (VALUES ('e_up','m_up','APPROVED'), ('e_up2','m_up2','APPROVED'), ('e_past','m_past','APPROVED'),
             ('e_pend','m_pend','PENDING'), ('e_rej','m_rej','REJECTED')) e(k, m, st);
-- rentals of s: paid at m_up, unpaid at m_up2 and at the past market
INSERT INTO public.hanger_rentals (id, market_id, seller_id, hanger_count, total_price, status)
SELECT (SELECT v FROM _ctx WHERE k = r.k), (SELECT v FROM _ctx WHERE k = r.m), (SELECT v FROM _ctx WHERE k = 's'),
       r.h, r.h, r.st
FROM (VALUES ('r_up','m_up',3,'CONFIRMED'), ('r_up2','m_up2',2,'PENDING'), ('r_past','m_past',1,'PENDING')) r(k, m, h, st);

INSERT INTO public.notifications (user_id, type, title, message)
SELECT (SELECT v FROM _ctx WHERE k = 's'),
       (SELECT enumlabel::text FROM pg_enum e JOIN pg_type t ON t.oid = e.enumtypid
         WHERE t.typname = 'notification_type' ORDER BY e.enumsortorder LIMIT 1)::notification_type,
       'check-066', 'check-066';
INSERT INTO public.favorites (user_id, market_id)
VALUES ((SELECT v FROM _ctx WHERE k = 's'), (SELECT v FROM _ctx WHERE k = 'm_up'));
INSERT INTO public.transactions (type, status, buyer_id, seller_id, total_amount, platform_fee, seller_amount, market_id)
VALUES ('PURCHASE', 'COMPLETED', (SELECT v FROM _ctx WHERE k = 'n'), (SELECT v FROM _ctx WHERE k = 's'),
        100, 10, 90, (SELECT v FROM _ctx WHERE k = 'm_up'));
INSERT INTO public.payouts (seller_id, market_id, amount, status, iban, bank_name, account_holder_name)
VALUES ((SELECT v FROM _ctx WHERE k = 's'), (SELECT v FROM _ctx WHERE k = 'm_up'), 20, 'COMPLETED', 'STRIPE', 'Stripe Connect', 'check');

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
  INSERT INTO _res(test, result) VALUES (label, CASE WHEN COALESCE(ok, false) THEN 'PASS' ELSE 'FAIL' END)
$$;
-- {key} in a statement becomes that key's id, quoted
CREATE FUNCTION pg_temp.sub(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
  FOR r IN SELECT k, v FROM _ctx LOOP
    q := replace(q, '{' || r.k || '}', quote_literal(r.v::text));
  END LOOP;
  RETURN q;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.sub(text) TO anon, authenticated, service_role;
-- t(label, role, user key or NULL, statement with {keys}, expected)
CREATE FUNCTION pg_temp.t(label text, who text, ukey text, q text, expect text)
RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.attempt(label, who, CASE WHEN ukey IS NULL THEN NULL ELSE pg_temp.u(ukey) END, pg_temp.sub(q), expect)
$$;
GRANT EXECUTE ON FUNCTION pg_temp.t(text, text, text, text, text) TO anon, authenticated, service_role;
-- statement text from postgres' point of view (for state checks)
CREATE FUNCTION pg_temp.q1(q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r text;
BEGIN EXECUTE pg_temp.sub(q) INTO r; RETURN r; END $$;

-- ===========================================================================
-- Phase 1: s is NOT suspended. Everything normal still works.
-- ===========================================================================
SELECT pg_temp.t('normal: seller edits own item', 'authenticated', 's',
  $q$UPDATE public.items SET title = 'edited' WHERE id = {i_w}$q$, 'rows=1');
SELECT pg_temp.t('normal: seller adds an item to the wardrobe', 'authenticated', 's',
  $q$INSERT INTO public.items (id, owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price)
     VALUES ({i_new}, {s}, 'new', 'TOPS', 'GOOD', ARRAY['x'], 'x', 'WARDROBE', 5)$q$, 'rows=1');
SELECT pg_temp.t('normal: approved seller links a tag', 'authenticated', 's',
  $q$SELECT public.link_qr_code_to_item({q_link}, {i_w})$q$, 'rows=1');
SELECT pg_temp.t('normal: link refused when the registration is PENDING (own message)', 'authenticated', 's',
  $q$SELECT public.link_qr_code_to_item({q_pend}, {i_w2})$q$, '42501:not approved');
SELECT pg_temp.t('normal: link refused when the registration is REJECTED (own message)', 'authenticated', 's',
  $q$SELECT public.link_qr_code_to_item({q_rej}, {i_w2})$q$, '42501:not approved');
SELECT pg_temp.t('normal: buyer puts a seller item in the cart', 'authenticated', 'n',
  $q$SELECT * FROM public.rpc_reserve_cart_item({i_inb})$q$, 'rows=1');
SELECT pg_temp.t('normal: seller puts someone else''s item in the cart', 'authenticated', 's',
  $q$SELECT * FROM public.rpc_reserve_cart_item({i_o})$q$, 'rows=1');
SELECT pg_temp.t('normal: buyer reserves then removes an item from the cart', 'authenticated', 'n',
  $q$SELECT * FROM public.rpc_reserve_cart_item({i_x})$q$, 'rows=1');
SELECT pg_temp.t('normal: buyer removes from own cart', 'authenticated', 'n',
  $q$DELETE FROM public.cart_items WHERE item_id = {i_x}$q$, 'rows=1');
SELECT pg_temp.chk('normal: the removed item is back on the rack',
  pg_temp.q1($q$SELECT status::text FROM public.items WHERE id = {i_x}$q$) = 'RACK');
SELECT pg_temp.t('normal: expired-cart clean-up with the server key', 'service_role', NULL,
  $q$SELECT public.cleanup_expired_cart_items()$q$, 'rows=1');
SELECT pg_temp.t('normal: admin edits any item', 'authenticated', 'admin',
  $q$UPDATE public.items SET title = 'admin edit' WHERE id = {i_rack}$q$, 'rows=1');
SELECT pg_temp.t('normal: server key edits an item (webhook path)', 'service_role', NULL,
  $q$UPDATE public.items SET title = 'webhook edit' WHERE id = {i_o2}$q$, 'rows=1');
SELECT pg_temp.t('normal: a buyer sees a seller''s rack item', 'authenticated', 'n',
  $q$SELECT * FROM public.items WHERE id = {i_rack}$q$, 'rows=1');
SELECT pg_temp.t('normal: a visitor sees a rack item', 'anon', NULL,
  $q$SELECT * FROM public.items WHERE id = {i_rack}$q$, 'rows=1');
SELECT pg_temp.t('normal: a visitor looks up a tag (QR scan)', 'anon', NULL,
  $q$SELECT * FROM public.qr_codes WHERE id = {q_rack}$q$, 'rows=1');
SELECT pg_temp.t('normal: a visitor sees the public wardrobe owner', 'anon', NULL,
  $q$SELECT * FROM public.public_profiles WHERE id = {s}$q$, 'rows=1');
SELECT pg_temp.t('normal: seller reads own cart and rentals', 'authenticated', 's',
  $q$SELECT * FROM public.hanger_rentals WHERE seller_id = {s}$q$, 'rows=3');

-- ===========================================================================
-- Phase 2a: the suspension function. Refusals, and nothing changes when it fails.
-- ===========================================================================
SELECT pg_temp.t('suspend: refused for a normal signed-in user', 'authenticated', 'n',
  $q$SELECT public.admin_suspend_account({s})$q$, '42501:Admin required');
SELECT pg_temp.t('suspend: refused for a visitor', 'anon', NULL,
  $q$SELECT public.admin_suspend_account({s})$q$, '42501:permission denied');
SELECT pg_temp.t('suspend: refused for a seller on their own account', 'authenticated', 's',
  $q$SELECT public.admin_suspend_account({s})$q$, '42501:Admin required');
SELECT pg_temp.t('suspend: refuses an admin as target', 'authenticated', 'admin',
  $q$SELECT public.admin_suspend_account({admin2})$q$, '22023:Admin accounts');
SELECT pg_temp.t('suspend: refuses the caller''s own id', 'authenticated', 'admin',
  $q$SELECT public.admin_suspend_account({admin})$q$, '22023:own account');
SELECT pg_temp.t('suspend: unknown user', 'authenticated', 'admin',
  $q$SELECT public.admin_suspend_account(gen_random_uuid())$q$, 'P0002:User not found');

-- a failure part-way (a trigger that refuses the rental update, which is step 4)
-- must leave NOTHING changed: not the date, not the cart, not the registrations
CREATE FUNCTION public._chk066_fail() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN RAISE EXCEPTION 'chk066 forced failure' USING ERRCODE = 'P0001'; END $$;
CREATE TRIGGER _chk066_fail BEFORE UPDATE ON public.hanger_rentals
  FOR EACH ROW EXECUTE FUNCTION public._chk066_fail();
SELECT pg_temp.t('suspend: fails part-way when a step fails', 'authenticated', 'admin',
  $q$SELECT public.admin_suspend_account({s})$q$, 'P0001:forced failure');
DROP TRIGGER _chk066_fail ON public.hanger_rentals;
DROP FUNCTION public._chk066_fail();
SELECT pg_temp.chk('suspend: after the failure nothing changed (date, cart, registrations)',
  pg_temp.q1($q$SELECT suspended_at::text FROM public.profiles WHERE id = {s}$q$) IS NULL
  AND (SELECT count(*) FROM public.cart_items ci JOIN public.carts c ON c.id = ci.cart_id
        WHERE c.user_id = pg_temp.u('s')) = 1
  AND pg_temp.q1($q$SELECT status::text FROM public.market_enrollments WHERE id = {e_up}$q$) = 'APPROVED'
  AND pg_temp.q1($q$SELECT status FROM public.hanger_rentals WHERE id = {r_up2}$q$) = 'PENDING');

SELECT pg_temp.chk('before: m_up2 counts one vendor',
  pg_temp.q1($q$SELECT current_vendors::text FROM public.markets WHERE id = {m_up2}$q$) = '1');

-- ===========================================================================
-- Phase 2b: the real suspension, by an admin
-- ===========================================================================
CREATE FUNCTION pg_temp.run_suspend() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.u('admin'), 'role', 'authenticated')::text, true);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.u('admin')::text, true);
  PERFORM set_config('request.jwt.claim.role', 'authenticated', true);
  BEGIN
    SET LOCAL ROLE authenticated;
    INSERT INTO _sum SELECT public.admin_suspend_account(pg_temp.u('s'));
  EXCEPTION WHEN OTHERS THEN
    INSERT INTO _res(test, result) VALUES ('suspend: admin call worked', 'FAIL (' || SQLSTATE || ': ' || SQLERRM || ')');
  END;
  RESET ROLE;
  PERFORM set_config('request.jwt.claims', '', true);
  PERFORM set_config('request.jwt.claim.sub', '', true);
  PERFORM set_config('request.jwt.claim.role', '', true);
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.run_suspend() TO authenticated, service_role;
SELECT pg_temp.run_suspend();

SELECT pg_temp.chk('suspend: suspended_at is set',
  pg_temp.q1($q$SELECT suspended_at::text FROM public.profiles WHERE id = {s}$q$) IS NOT NULL);
SELECT pg_temp.chk('suspend: the cart is empty and the item is back on RACK',
  (SELECT count(*) FROM public.cart_items ci JOIN public.carts c ON c.id = ci.cart_id WHERE c.user_id = pg_temp.u('s')) = 0
  AND pg_temp.q1($q$SELECT status::text FROM public.items WHERE id = {i_o}$q$) = 'RACK');
SELECT pg_temp.chk('suspend: APPROVED registrations for upcoming markets are PENDING, approved_at empty, answers kept',
  (SELECT count(*) = 2 AND bool_and(status = 'PENDING' AND approved_at IS NULL AND item_count = 7)
     FROM public.market_enrollments WHERE id IN (pg_temp.u('e_up'), pg_temp.u('e_up2'))));
SELECT pg_temp.chk('suspend: the unpaid rental for an upcoming market is CANCELLED, vendor count one lower',
  pg_temp.q1($q$SELECT status FROM public.hanger_rentals WHERE id = {r_up2}$q$) = 'CANCELLED'
  AND pg_temp.q1($q$SELECT current_vendors::text FROM public.markets WHERE id = {m_up2}$q$) = '0');
SELECT pg_temp.chk('suspend: untouched: paid rental, past market registration and rental, PENDING and REJECTED registrations',
  pg_temp.q1($q$SELECT status FROM public.hanger_rentals WHERE id = {r_up}$q$) = 'CONFIRMED'
  AND pg_temp.q1($q$SELECT status FROM public.hanger_rentals WHERE id = {r_past}$q$) = 'PENDING'
  AND pg_temp.q1($q$SELECT status::text FROM public.market_enrollments WHERE id = {e_past}$q$) = 'APPROVED'
  AND pg_temp.q1($q$SELECT status::text FROM public.market_enrollments WHERE id = {e_pend}$q$) = 'PENDING'
  AND pg_temp.q1($q$SELECT status::text FROM public.market_enrollments WHERE id = {e_rej}$q$) = 'REJECTED');
SELECT pg_temp.chk('suspend: untouched: items and tags',
  pg_temp.q1($q$SELECT status::text FROM public.items WHERE id = {i_rack}$q$) = 'RACK'
  AND pg_temp.q1($q$SELECT status::text FROM public.qr_codes WHERE id = {q_rack}$q$) = 'LINKED');
SELECT pg_temp.chk('suspend: the summary says what was touched',
  (SELECT (j->>'items_returned_from_cart')::int = 1
      AND jsonb_array_length(j->'registrations_set_back') = 2
      AND jsonb_array_length(j->'unpaid_rentals_cancelled') = 1
      AND jsonb_array_length(j->'paid_rentals_left') = 1
      AND (j->'paid_rentals_left'->0->>'hanger_count')::int = 3
      AND j->'registrations_set_back'->0 ? 'market_name'
    FROM _sum));
SELECT pg_temp.t('suspend: a second call is refused', 'authenticated', 'admin',
  $q$SELECT public.admin_suspend_account({s})$q$, '22023:already suspended');

-- ===========================================================================
-- Phase 2c: the suspended seller is locked out
-- ===========================================================================
SELECT pg_temp.t('locked: own profile is still readable', 'authenticated', 's',
  $q$SELECT * FROM public.profiles WHERE id = {s}$q$, 'rows=1');
SELECT pg_temp.t('locked: cannot read own items', 'authenticated', 's',
  $q$SELECT * FROM public.items WHERE owner_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own rentals', 'authenticated', 's',
  $q$SELECT * FROM public.hanger_rentals WHERE seller_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own registrations', 'authenticated', 's',
  $q$SELECT * FROM public.market_enrollments WHERE seller_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own cart', 'authenticated', 's',
  $q$SELECT * FROM public.carts WHERE user_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own notifications', 'authenticated', 's',
  $q$SELECT * FROM public.notifications WHERE user_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own favourites', 'authenticated', 's',
  $q$SELECT * FROM public.favorites WHERE user_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own orders', 'authenticated', 's',
  $q$SELECT * FROM public.transactions WHERE seller_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read own payouts', 'authenticated', 's',
  $q$SELECT * FROM public.payouts WHERE seller_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot read tags', 'authenticated', 's',
  $q$SELECT * FROM public.qr_codes WHERE id = {q_rack}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot edit an item', 'authenticated', 's',
  $q$UPDATE public.items SET title = 'x' WHERE id = {i_w2}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot delete an item', 'authenticated', 's',
  $q$DELETE FROM public.items WHERE id = {i_w2}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot add an item', 'authenticated', 's',
  $q$INSERT INTO public.items (owner_id, title, category, condition, image_urls, thumbnail_url, status, selling_price)
     VALUES ({s}, 'x', 'TOPS', 'GOOD', ARRAY['x'], 'x', 'WARDROBE', 5)$q$, '42501:row-level security');
SELECT pg_temp.t('locked: cannot register for a market', 'authenticated', 's',
  $q$INSERT INTO public.market_enrollments (market_id, seller_id, status)
     VALUES ({m_up2}, {s}, 'PENDING') ON CONFLICT DO NOTHING$q$, '42501:row-level security');
SELECT pg_temp.t('locked: cannot add a favourite', 'authenticated', 's',
  $q$INSERT INTO public.favorites (user_id, market_id) VALUES ({s}, {m_up2})$q$, '42501:row-level security');
SELECT pg_temp.t('locked: cannot change the own profile', 'authenticated', 's',
  $q$UPDATE public.profiles SET first_name = 'x' WHERE id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: cannot mark notifications read', 'authenticated', 's',
  $q$UPDATE public.notifications SET read = true WHERE user_id = {s}$q$, 'rows=0');
SELECT pg_temp.t('locked: reserve refused', 'authenticated', 's',
  $q$SELECT * FROM public.rpc_reserve_cart_item({i_o2})$q$, '42501:account_suspended');
SELECT pg_temp.t('locked: create rental refused', 'authenticated', 's',
  $q$SELECT * FROM public.rpc_create_hanger_rental({m_up2}, 1)$q$, '42501:account_suspended');
SELECT pg_temp.t('locked: change rental quantity refused', 'authenticated', 's',
  $q$SELECT * FROM public.rpc_update_hanger_rental_quantity({r_past}, 2)$q$, '42501:account_suspended');
SELECT pg_temp.t('locked: cancel rental refused', 'authenticated', 's',
  $q$SELECT public.rpc_cancel_hanger_rental({r_past})$q$, '42501:account_suspended');
SELECT pg_temp.t('locked: link a tag refused', 'authenticated', 's',
  $q$SELECT public.link_qr_code_to_item({q_link2}, {i_w2})$q$, '42501:account_suspended');
SELECT pg_temp.t('locked: cannot upload an item photo', 'authenticated', 's',
  $q$INSERT INTO storage.objects (bucket_id, name, owner) VALUES ('items-images-full', {s} || '/x.jpg', {s})$q$,
  '42501:row-level security');
SELECT pg_temp.t('control: a normal user can upload an item photo', 'authenticated', 'n',
  $q$INSERT INTO storage.objects (bucket_id, name, owner) VALUES ('items-images-full', {n} || '/x.jpg', {n})$q$,
  'rows=1');

-- their items are hidden from everyone else (3b) ...
SELECT pg_temp.t('hidden: another user does not see the rack item', 'authenticated', 'n',
  $q$SELECT * FROM public.items WHERE id = {i_rack}$q$, 'rows=0');
SELECT pg_temp.t('hidden: a visitor does not see the rack item', 'anon', NULL,
  $q$SELECT * FROM public.items WHERE id = {i_rack}$q$, 'rows=0');
SELECT pg_temp.t('hidden: the wardrobe item is hidden too', 'authenticated', 'n',
  $q$SELECT * FROM public.items WHERE id = {i_w2}$q$, 'rows=0');
SELECT pg_temp.t('hidden: a QR scan finds nothing', 'anon', NULL,
  $q$SELECT * FROM public.qr_codes WHERE id = {q_rack}$q$, 'rows=0');
SELECT pg_temp.t('hidden: not on the public wardrobe list', 'anon', NULL,
  $q$SELECT * FROM public.public_profiles WHERE id = {s}$q$, 'rows=0');
SELECT pg_temp.t('hidden: cannot be put in a cart', 'authenticated', 'n',
  $q$SELECT * FROM public.rpc_reserve_cart_item({i_rack})$q$, 'P0002:item_not_found');
SELECT pg_temp.t('hidden: an admin still sees it', 'authenticated', 'admin',
  $q$SELECT * FROM public.items WHERE id = {i_rack}$q$, 'rows=1');
SELECT pg_temp.t('control: other sellers'' items are visible', 'authenticated', 'n',
  $q$SELECT * FROM public.items WHERE id = {i_o}$q$, 'rows=1');
-- ... except an item already in a buyer's cart (3c), whose purchase can finish
-- (Whether a buyer can read a RESERVED item at all is decided by the existing item
-- rules, not by 066; 066's hide rule must simply not hide it from that buyer.)
SELECT pg_temp.t('3c: the hide rule lets the buyer''s own cart item through', 'authenticated', 'n',
  $q$SELECT 1 WHERE NOT public.suspended_owner_hides_item({i_inb})$q$, 'rows=1');
SELECT pg_temp.t('3c: but it still hides that item from everyone else', 'authenticated', 'o',
  $q$SELECT 1 WHERE public.suspended_owner_hides_item({i_inb})$q$, 'rows=1');
SELECT pg_temp.t('3c: the buyer''s checkout can finish (server key marks it sold)', 'service_role', NULL,
  $q$UPDATE public.items SET status = 'SOLD', sold_at = now() WHERE id = {i_inb}$q$, 'rows=1');

-- ===========================================================================
-- Function settings
-- ===========================================================================
SELECT pg_temp.chk('suspension function: SECURITY DEFINER, search_path set, not executable by visitors',
  CASE WHEN to_regprocedure('public.admin_suspend_account(uuid)') IS NULL THEN false ELSE
    (SELECT p.prosecdef AND p.proconfig::text LIKE '%search_path=public%'
       FROM pg_proc p WHERE p.oid = to_regprocedure('public.admin_suspend_account(uuid)'))
    AND has_function_privilege('authenticated', 'public.admin_suspend_account(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.admin_suspend_account(uuid)', 'EXECUTE')
  END);
SELECT pg_temp.chk('helpers: SECURITY DEFINER with a fixed search_path',
  (SELECT count(*) = 4 AND bool_and(prosecdef AND proconfig::text LIKE '%search_path=public%')
     FROM pg_proc WHERE pronamespace = 'public'::regnamespace
      AND proname IN ('is_user_suspended', 'current_user_is_suspended', 'suspended_user_ids',
                      'suspended_owner_hides_item')));
SELECT pg_temp.chk('is_user_suspended() is not callable by visitors or signed-in users; the rule helpers are',
  -- to_regprocedure first: before 066 the functions do not exist and this must say FAIL, not error
  CASE WHEN to_regprocedure('public.is_user_suspended(uuid)') IS NULL
         OR to_regprocedure('public.suspended_user_ids()') IS NULL
         OR to_regprocedure('public.current_user_is_suspended()') IS NULL THEN false ELSE
    NOT has_function_privilege('anon', 'public.is_user_suspended(uuid)', 'EXECUTE')
    AND NOT has_function_privilege('authenticated', 'public.is_user_suspended(uuid)', 'EXECUTE')
    AND has_function_privilege('anon', 'public.suspended_user_ids()', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.current_user_is_suspended()', 'EXECUTE')
  END);

-- ===========================================================================
-- Phase 3: unsuspend (an admin clears the date); nothing to repair by hand
-- ===========================================================================
SELECT pg_temp.t('unsuspend: admin clears suspended_at', 'authenticated', 'admin',
  $q$UPDATE public.profiles SET suspended_at = NULL WHERE id = {s}$q$, 'rows=1');
SELECT pg_temp.t('unsuspended: reads own items again', 'authenticated', 's',
  $q$SELECT * FROM public.items WHERE owner_id = {s}$q$, 'rows=7');
SELECT pg_temp.t('unsuspended: edits an item again', 'authenticated', 's',
  $q$UPDATE public.items SET title = 'back' WHERE id = {i_w2}$q$, 'rows=1');
SELECT pg_temp.t('unsuspended: the listing is visible again, tag intact', 'authenticated', 'n',
  $q$SELECT * FROM public.items WHERE id = {i_rack}$q$, 'rows=1');
SELECT pg_temp.t('unsuspended: a QR scan works again', 'anon', NULL,
  $q$SELECT * FROM public.qr_codes WHERE id = {q_rack}$q$, 'rows=1');
SELECT pg_temp.t('unsuspended: back on the public wardrobe list', 'anon', NULL,
  $q$SELECT * FROM public.public_profiles WHERE id = {s}$q$, 'rows=1');
SELECT pg_temp.chk('unsuspended: the set-back registration is still waiting for approval',
  pg_temp.q1($q$SELECT status::text FROM public.market_enrollments WHERE id = {e_up}$q$) = 'PENDING');
SELECT pg_temp.t('unsuspended: linking is refused until the registration is approved again', 'authenticated', 's',
  $q$SELECT public.link_qr_code_to_item({q_link2}, {i_w2})$q$, '42501:not approved');
SELECT pg_temp.t('admin approves the registration again (existing Approve step)', 'authenticated', 'admin',
  $q$UPDATE public.market_enrollments SET status = 'APPROVED', approved_at = now() WHERE id IN ({e_up}, {e_up2})$q$, 'rows=2');
SELECT pg_temp.t('after approval: the seller links a tag again', 'authenticated', 's',
  $q$SELECT public.link_qr_code_to_item({q_link2}, {i_w2})$q$, 'rows=1');
SELECT pg_temp.t('after approval: the seller rents hangers again', 'authenticated', 's',
  $q$SELECT * FROM public.rpc_create_hanger_rental({m_up2}, 1)$q$, 'rows=1');

-- ---- result: every row must say PASS ------------------------------------
DO $$
DECLARE report text;
BEGIN
  SELECT string_agg(test || '  ->  ' || result, chr(10) ORDER BY n) INTO report FROM _res;
  RAISE EXCEPTION 'RESULTS (rolled back on purpose):%', chr(10) || report;
END $$;
