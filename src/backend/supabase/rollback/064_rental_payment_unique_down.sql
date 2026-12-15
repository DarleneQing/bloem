-- Rollback for 064. Drops the one-RENTAL-transaction-per-payment index.
-- The app keeps working: it looks the row up first and only relies on the index
-- to settle two simultaneous deliveries.
DROP INDEX IF EXISTS public.idx_transactions_payment_intent_rental;
