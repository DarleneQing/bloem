import { describe, expect, it, vi } from "vitest";
import {
  isProfileSuspended,
  isUserSuspended,
  mapSuspensionRefusal,
  ACCOUNT_SUSPENDED_MESSAGE,
} from "./suspension";

describe("isProfileSuspended", () => {
  it("returns false when profile is null/undefined", () => {
    expect(isProfileSuspended(null)).toBe(false);
    expect(isProfileSuspended(undefined)).toBe(false);
  });

  it("returns false when suspended_at is null", () => {
    expect(isProfileSuspended({ suspended_at: null })).toBe(false);
  });

  it("returns true when suspended_at is set", () => {
    expect(
      isProfileSuspended({ suspended_at: "2026-05-20T10:00:00Z" })
    ).toBe(true);
  });

  it("treats explicit undefined suspended_at as not suspended", () => {
    expect(isProfileSuspended({ suspended_at: undefined as unknown as null })).toBe(false);
  });
});

describe("ACCOUNT_SUSPENDED_MESSAGE", () => {
  it("is a non-empty user-facing string", () => {
    expect(ACCOUNT_SUSPENDED_MESSAGE).toMatch(/suspended/i);
    expect(ACCOUNT_SUSPENDED_MESSAGE.length).toBeGreaterThan(20);
  });
});

describe("isUserSuspended", () => {
  const client = (result: { data: unknown; error: unknown }) => {
    const eq = vi.fn();
    const chain = { select: vi.fn().mockReturnThis(), eq, maybeSingle: vi.fn().mockResolvedValue(result) };
    eq.mockReturnValue(chain);
    return { from: vi.fn().mockReturnValue(chain), eq };
  };

  it("reads the user's own profile row", async () => {
    const c = client({ data: { suspended_at: "2026-12-01T00:00:00Z" }, error: null });
    expect(await isUserSuspended(c as never, "u1")).toBe(true);
    expect(c.from).toHaveBeenCalledWith("profiles");
    expect(c.eq).toHaveBeenCalledWith("id", "u1");
  });

  it("is false for an active user", async () => {
    expect(await isUserSuspended(client({ data: { suspended_at: null }, error: null }) as never, "u1")).toBe(false);
  });

  it("throws on a failed read instead of treating it as not suspended", async () => {
    await expect(
      isUserSuspended(client({ data: null, error: { message: "boom" } }) as never, "u1")
    ).rejects.toThrow(/boom/);
  });
});

describe("mapSuspensionRefusal", () => {
  it("replaces the database's account_suspended refusal with the shared message", () => {
    expect(mapSuspensionRefusal("account_suspended")).toBe(ACCOUNT_SUSPENDED_MESSAGE);
  });

  it("leaves other database messages as they are", () => {
    expect(mapSuspensionRefusal("Item not found")).toBe("Item not found");
  });
});
