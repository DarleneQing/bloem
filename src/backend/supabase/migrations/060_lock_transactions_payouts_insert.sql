-- 060: Only the server (service role) and admins may create sales and payout rows.
--
-- 1. Row security is switched on again for transactions and payouts (no-op if on).
-- 2. The two self-service INSERT rules are removed:
--      "Buyers can create own transactions"   (transactions, from 031)
--      "Active sellers can request payouts"   (payouts, from 002)
--    The app never uses them: sales are written by the Stripe webhook (service
--    role) and payout rows by the admin payout route (admin rule).
--    The admin "manage" rules and the SELECT rules are not touched.
-- 3. At most one payout per seller and market may be REQUESTED at a time.
--    Only REQUESTED is covered: a payout moves on to PROCESSING once the
--    transfer is sent, and later payouts for the same market must still work.
--
-- Order against the app deploy does not matter. Rollback: rollback/060_*_down.sql
-- Check:    checks/060_transactions_payouts_checks.sql

ALTER TABLE public.transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payouts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Buyers can create own transactions" ON public.transactions;
DROP POLICY IF EXISTS "Active sellers can request payouts" ON public.payouts;

DO $$
DECLARE n bigint;
BEGIN
  SELECT count(*) INTO n FROM (
    SELECT seller_id, market_id FROM public.payouts
    WHERE status = 'REQUESTED'
    GROUP BY seller_id, market_id HAVING count(*) > 1
  ) d;
  IF n > 0 THEN
    RAISE EXCEPTION '060: % seller/market pair(s) have more than one REQUESTED payout. Resolve them (set each to PROCESSING or FAILED after checking Stripe) and run this again.', n;
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS payouts_one_requested_per_seller_market
  ON public.payouts (seller_id, market_id)
  WHERE status = 'REQUESTED';
