-- Checks for migration 064. Run in the Supabase SQL editor (as postgres) after 064.
-- Everything runs in ONE transaction that is aborted (rolled back) by the final
-- error, so nothing is saved. Read the report in the error box: every line must
-- say PASS.
--
-- The script builds its own rows inside the transaction and does not depend on
-- any existing data. There are no SKIP paths. Before 064 the index lines (and
-- the "second row is rejected" line) say FAIL; after 064 all say PASS.

BEGIN;

CREATE TEMP TABLE _res (n serial, test text, result text);

-- Run `q` as postgres. Outcomes: 'row1' = succeeded and changed 1 row,
-- 'unique' = unique violation (SQLSTATE 23505). Any other error is a FAIL.
-- Each attempt runs in its own sub-transaction, so a rejected insert is undone
-- and later lines are unaffected.
CREATE FUNCTION pg_temp.attempt(label text, q text, expect text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := 0; got text; errmsg text; state text;
BEGIN
  BEGIN
    EXECUTE q;
    GET DIAGNOSTICS n = ROW_COUNT;
    got := 'row' || n;
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS errmsg = MESSAGE_TEXT, state = RETURNED_SQLSTATE;
    got := CASE WHEN state = '23505' THEN 'unique' ELSE 'error: ' || state || ' ' || errmsg END;
  END;
  INSERT INTO _res(test, result) VALUES (label,
    CASE WHEN got = expect THEN 'PASS' ELSE 'FAIL (got ' || got || ', want ' || expect || ')' END);
END $$;

CREATE FUNCTION pg_temp.tx_insert(kind text, pi text) RETURNS text LANGUAGE sql AS $$
  SELECT format($f$INSERT INTO public.transactions
    (type, status, total_amount, platform_fee, seller_amount, stripe_payment_intent_id, item_id)
    VALUES (%L, 'COMPLETED', 10, 10, 0, %L, NULL)$f$, kind, pi)
$$;

-- ---- the index exists ------------------------------------------------------
INSERT INTO _res(test, result)
SELECT 'unique index idx_transactions_payment_intent_rental exists',
  CASE WHEN count(*) = 1 THEN 'PASS' ELSE 'FAIL (missing)' END
FROM pg_indexes
WHERE schemaname = 'public' AND tablename = 'transactions'
  AND indexname = 'idx_transactions_payment_intent_rental'
  AND indexdef ILIKE 'CREATE UNIQUE INDEX%';

-- ---- one RENTAL row per payment ----------------------------------------------
SELECT pg_temp.attempt('first RENTAL row for a payment is accepted',
  pg_temp.tx_insert('RENTAL', 'pi_check_064_a'), 'row1');
SELECT pg_temp.attempt('second RENTAL row for the SAME payment is rejected',
  pg_temp.tx_insert('RENTAL', 'pi_check_064_a'), 'unique');
SELECT pg_temp.attempt('a RENTAL row for a DIFFERENT payment is accepted',
  pg_temp.tx_insert('RENTAL', 'pi_check_064_b'), 'row1');

-- ---- other rows are not affected -----------------------------------------------
-- A PURCHASE row whose item was deleted also has item_id NULL; it must not collide.
SELECT pg_temp.attempt('PURCHASE row with the same payment id (item gone) is still accepted',
  pg_temp.tx_insert('PURCHASE', 'pi_check_064_a'), 'row1');
SELECT pg_temp.attempt('a second PURCHASE row with the same payment id (item gone) is still accepted',
  pg_temp.tx_insert('PURCHASE', 'pi_check_064_a'), 'row1');
SELECT pg_temp.attempt('RENTAL rows without a payment id are not constrained (1st)',
  pg_temp.tx_insert('RENTAL', NULL), 'row1');
SELECT pg_temp.attempt('RENTAL rows without a payment id are not constrained (2nd)',
  pg_temp.tx_insert('RENTAL', NULL), 'row1');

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
