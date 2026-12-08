import { describe, expect, it } from "vitest";
import { GUARD_REFUSED_MESSAGE, isGuardRefusal, writeErrorMessage } from "./guard-error";

describe("guard-error", () => {
  it("recognises SQLSTATE 42501 only", () => {
    expect(isGuardRefusal({ code: "42501" })).toBe(true);
    expect(isGuardRefusal({ code: "23505" })).toBe(false);
    expect(isGuardRefusal(null)).toBe(false);
  });

  it("maps a refusal to the friendly message and keeps other messages", () => {
    expect(writeErrorMessage({ code: "42501", message: "items: ..." }, "fallback")).toBe(GUARD_REFUSED_MESSAGE);
    expect(writeErrorMessage({ code: "23505", message: "duplicate" }, "fallback")).toBe("duplicate");
    expect(writeErrorMessage({}, "fallback")).toBe("fallback");
  });
});
