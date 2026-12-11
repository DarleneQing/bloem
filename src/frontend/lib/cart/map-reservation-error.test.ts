import { describe, expect, it } from "vitest";
import { mapReservationRpcError } from "./map-reservation-error";
import { ACCOUNT_SUSPENDED_MESSAGE } from "@/lib/auth/suspension";

describe("mapReservationRpcError", () => {
  it("maps reserved item conflict", () => {
    expect(
      mapReservationRpcError({
        message: "item_not_available:RESERVED",
        code: "22023",
      })
    ).toBe("This item is currently reserved by another buyer");
  });

  it("maps the database's account_suspended refusal to the shared message", () => {
    expect(mapReservationRpcError({ message: "account_suspended", code: "42501" })).toBe(
      ACCOUNT_SUSPENDED_MESSAGE
    );
  });

  it("maps unique constraint to already in cart", () => {
    expect(
      mapReservationRpcError({
        message: "duplicate key",
        code: "23505",
      })
    ).toBe("This item is already in a cart");
  });
});
