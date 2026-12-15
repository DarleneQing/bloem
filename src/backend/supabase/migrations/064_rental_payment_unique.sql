-- 064: One RENTAL transaction per Stripe payment.
--
-- Why: the Stripe webhook records a hanger-rental payment and then confirms the
-- rental in a second write. If the confirm fails, Stripe redelivers and the old
-- code recorded the same payment again. Migration 056 only covers rows that have
-- an item (item_id IS NOT NULL); rentals have none. This index closes that gap,
-- so two simultaneous deliveries cannot both insert (the loser gets 23505 and
-- the app reuses the winner's row).
--
-- Scope: type = 'RENTAL' AND item_id IS NULL. The type filter keeps PURCHASE rows
-- whose item was later deleted (items FK is ON DELETE SET NULL) out of the index.
--
-- NO DATA IS DELETED. If duplicate rental rows already exist the migration stops
-- with an error that lists them. Resolve them by hand first (keep the row the
-- hanger_rentals.transaction_id points to), then run this again.
-- Pre-check (read-only, should return 0 rows): checks/064_rental_payment_unique_precheck.sql
--
-- Order against the app deploy does not matter (the app already tolerates both).
-- Rollback: rollback/064_rental_payment_unique_down.sql
-- Check:    checks/064_rental_payment_unique_checks.sql
--
-- NOTE: on a large live transactions table, build the index with
--   CREATE UNIQUE INDEX CONCURRENTLY ... (outside a transaction) instead.

DO $$
DECLARE dup_report text;
BEGIN
  SELECT string_agg(stripe_payment_intent_id || ' (' || n || ' rows)', ', ')
    INTO dup_report
  FROM (
    SELECT stripe_payment_intent_id, count(*) AS n
    FROM public.transactions
    WHERE type = 'RENTAL' AND item_id IS NULL AND stripe_payment_intent_id IS NOT NULL
    GROUP BY stripe_payment_intent_id
    HAVING count(*) > 1
  ) d;

  IF dup_report IS NOT NULL THEN
    RAISE EXCEPTION
      '064 aborted, nothing changed: duplicate RENTAL transactions for the same Stripe payment: %. Resolve by hand (see checks/064_rental_payment_unique_precheck.sql), then re-run.',
      dup_report;
  END IF;
END $$;

CREATE UNIQUE INDEX IF NOT EXISTS idx_transactions_payment_intent_rental
  ON public.transactions (stripe_payment_intent_id)
  WHERE type = 'RENTAL' AND item_id IS NULL AND stripe_payment_intent_id IS NOT NULL;
