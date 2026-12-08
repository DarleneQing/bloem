/**
 * The database guards from migration 063 (items, qr_codes, market_enrollments)
 * refuse a change with SQLSTATE 42501. Row-level-security refusals use the same
 * code, so one message covers both.
 */
export const GUARD_REFUSED_MESSAGE =
  "This change is not allowed. An item that is in a cart or already sold can no longer be changed.";

export const isGuardRefusal = (error: { code?: string } | null | undefined): boolean =>
  error?.code === "42501";

/** User-facing text for a failed write: the guard message for 42501, else the DB message. */
export const writeErrorMessage = (
  error: { code?: string; message?: string } | null | undefined,
  fallback: string
): string => (isGuardRefusal(error) ? GUARD_REFUSED_MESSAGE : error?.message || fallback);
