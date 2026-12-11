import type {
  RentalLine,
  SetBackRegistration,
  SuspensionSummary,
  UnsuspendSummary,
} from "./suspension-summary";

export interface SummaryLine {
  text: string;
  /** Where the admin goes next (the market's applications page). */
  href?: string;
}

export interface SummarySection {
  key: string;
  title: string;
  lines: SummaryLine[];
}

export interface SummaryView {
  sections: SummarySection[];
  /** Set only when there is nothing to list: one plain sentence instead of empty tables. */
  plainLine: string | null;
}

const chf = (n: number) => `CHF ${n.toFixed(2)}`;
const day = (iso: string) => iso.slice(0, 10);
const dates = (r: { startDate: string; endDate: string }) =>
  day(r.startDate) === day(r.endDate) ? day(r.startDate) : `${day(r.startDate)} to ${day(r.endDate)}`;
const applicationsHref = (marketId: string) => `/admin/markets/${marketId}/applications`;

const registrationLine = (r: SetBackRegistration): SummaryLine => ({
  text: `${r.marketName} (${dates(r)})`,
  href: applicationsHref(r.marketId),
});

const rentalLine = (r: RentalLine): SummaryLine => ({
  text: `${r.marketName}: ${r.hangerCount} hanger${r.hangerCount === 1 ? "" : "s"}, ${chf(r.totalPrice)}`,
});

function section(key: string, title: string, lines: SummaryLine[]): SummarySection[] {
  return lines.length > 0 ? [{ key, title, lines }] : [];
}

/** What the admin sees right after pressing Suspend: only the parts that exist. */
export function suspendSummaryView(s: SuspensionSummary): SummaryView {
  const owedLines: SummaryLine[] =
    s.owed === null
      ? [{ text: "The amounts owed could not be read. Check the payouts list." }]
      : s.owed.map((o) => ({ text: `${o.marketName}: ${chf(o.amount)}` }));

  const sections = [
    ...section(
      "cart",
      "Cart emptied",
      s.itemsReturnedFromCart > 0
        ? [{ text: `${s.itemsReturnedFromCart} item${s.itemsReturnedFromCart === 1 ? "" : "s"} back on sale` }]
        : []
    ),
    ...section("registrations", "Registrations set back to waiting for approval", s.registrationsSetBack.map(registrationLine)),
    ...section("unpaid", "Unpaid hanger rentals cancelled", s.unpaidRentalsCancelled.map(rentalLine)),
    ...section("paid", "Paid hanger rentals left in place (refund in Stripe if needed)", s.paidRentalsLeft.map(rentalLine)),
    ...section("owed", "Money currently owed to them", owedLines),
  ];

  return {
    sections,
    plainLine:
      sections.length === 0
        ? "Nothing else was affected: no cart items, registrations, hanger rentals or money owed."
        : null,
  };
}

/** After Unsuspend: the registrations that still wait for the admin's approval. */
export function unsuspendSummaryView(s: UnsuspendSummary): SummaryView {
  if (s.registrationsAwaitingApproval === null) {
    return {
      sections: [],
      plainLine: "Their registrations could not be read. Check the markets' applications pages.",
    };
  }
  const sections = section(
    "awaiting",
    "Registrations still waiting for your approval",
    s.registrationsAwaitingApproval.map(registrationLine)
  );
  return {
    sections,
    plainLine: sections.length === 0 ? "No registrations are waiting for approval." : null,
  };
}
