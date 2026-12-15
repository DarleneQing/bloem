import { describe, expect, it } from "vitest";
import { suspendSummaryView, unsuspendSummaryView } from "./suspension-summary-view";
import type { SuspensionSummary } from "./suspension-summary";

const empty: SuspensionSummary = {
  itemsReturnedFromCart: 0,
  registrationsSetBack: [],
  unpaidRentalsCancelled: [],
  paidRentalsLeft: [],
  owed: [],
};

const registration = {
  enrollmentId: "e1",
  marketId: "m1",
  marketName: "Spring",
  startDate: "2026-12-20T09:00:00Z",
  endDate: "2026-12-21T17:00:00Z",
};
const rental = { rentalId: "r1", marketId: "m1", marketName: "Spring", hangerCount: 2, totalPrice: 20 };

describe("suspendSummaryView", () => {
  it("an account with nothing to report gets one plain line and no sections", () => {
    const view = suspendSummaryView(empty);
    expect(view.sections).toEqual([]);
    expect(view.plainLine).toMatch(/nothing else was affected/i);
  });

  it("lists only the parts that exist", () => {
    const view = suspendSummaryView({ ...empty, paidRentalsLeft: [rental] });
    expect(view.plainLine).toBeNull();
    expect(view.sections.map((s) => s.key)).toEqual(["paid"]);
    expect(view.sections[0].title).toMatch(/refund in Stripe/i);
    expect(view.sections[0].lines[0].text).toBe("Spring: 2 hangers, CHF 20.00");
  });

  it("shows every part, with the registration linked to the market's applications page", () => {
    const view = suspendSummaryView({
      itemsReturnedFromCart: 1,
      registrationsSetBack: [registration],
      unpaidRentalsCancelled: [{ ...rental, hangerCount: 1, totalPrice: 5 }],
      paidRentalsLeft: [rental],
      owed: [{ marketId: "m1", marketName: "Spring", amount: 60 }],
    });
    expect(view.sections.map((s) => s.key)).toEqual(["cart", "registrations", "unpaid", "paid", "owed"]);
    expect(view.sections[0].lines[0].text).toBe("1 item back on sale");
    expect(view.sections[1].lines[0]).toEqual({
      text: "Spring (2026-12-20 to 2026-12-21)",
      href: "/admin/markets/m1/applications",
    });
    expect(view.sections[2].lines[0].text).toBe("Spring: 1 hanger, CHF 5.00");
    expect(view.sections[4].lines[0].text).toBe("Spring: CHF 60.00");
  });

  it("says so when the owed amounts could not be read, instead of showing nothing owed", () => {
    const view = suspendSummaryView({ ...empty, owed: null });
    expect(view.plainLine).toBeNull();
    expect(view.sections[0].lines[0].text).toMatch(/could not be read/i);
  });
});

describe("unsuspendSummaryView", () => {
  it("lists the registrations still waiting, linked to the applications page", () => {
    const view = unsuspendSummaryView({ registrationsAwaitingApproval: [registration] });
    expect(view.plainLine).toBeNull();
    expect(view.sections[0].lines[0].href).toBe("/admin/markets/m1/applications");
  });

  it("one plain line when none are waiting", () => {
    expect(unsuspendSummaryView({ registrationsAwaitingApproval: [] })).toEqual({
      sections: [],
      plainLine: "No registrations are waiting for approval.",
    });
  });

  it("says so when they could not be read", () => {
    expect(unsuspendSummaryView({ registrationsAwaitingApproval: null }).plainLine).toMatch(/could not be read/i);
  });
});
