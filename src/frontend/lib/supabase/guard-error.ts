/**
 * The database guards from migration 063 (items, qr_codes, market_enrollments)
 * refuse a change with SQLSTATE 42501. Row-level-security refusals use the same
 * code, so one message covers both.
 */
export const GUARD_REFUSED_MESSAGE =
  "This change is not allowed. An item that is in a cart or already sold can no longer be changed.";

export const QR_GUARD_REFUSED_MESSAGE =
  "This QR code can't be changed this way. Voided codes and codes of other sellers can't be linked, moved or sold.";

export const isGuardRefusal = (error: { code?: string } | null | undefined): boolean =>
  error?.code === "42501";

/**
 * User-facing text for a failed write: `refused` (default: the item message) for
 * 42501, else the DB message. QR write sites pass QR_GUARD_REFUSED_MESSAGE.
 */
export const writeErrorMessage = (
  error: { code?: string; message?: string } | null | undefined,
  fallback: string,
  refused: string = GUARD_REFUSED_MESSAGE
): string => (isGuardRefusal(error) ? refused : error?.message || fallback);
