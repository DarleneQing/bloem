-- Rollback for 060. Restores the two self-service INSERT rules exactly as they
-- were in production (031 and 002) and drops the one-REQUESTED-payout index.
-- Row security stays on (it was on before 060).

DROP INDEX IF EXISTS public.payouts_one_requested_per_seller_market;

DROP POLICY IF EXISTS "Buyers can create own transactions" ON public.transactions;
CREATE POLICY "Buyers can create own transactions"
  ON public.transactions FOR INSERT TO authenticated
  WITH CHECK (auth.uid() = buyer_id);

DROP POLICY IF EXISTS "Active sellers can request payouts" ON public.payouts;
CREATE POLICY "Active sellers can request payouts"
  ON public.payouts FOR INSERT
  WITH CHECK (
    auth.uid() = seller_id AND
    current_user_is_active_seller()
  );
