import { describe, expect, it } from "vitest";
// eslint-disable-next-line @typescript-eslint/no-require-imports
const config = require("./next.config.js");

describe("next.config", () => {
  it("does not inline INVITE_COOKIE_SECRET into the bundle", () => {
    expect(config.env?.INVITE_COOKIE_SECRET).toBeUndefined();
  });

  it("sets security headers on every route", async () => {
    const rules = await config.headers();
    const keys = rules[0].headers.map((h: { key: string }) => h.key);
    expect(rules[0].source).toBe("/:path*");
    expect(keys).toEqual(
      expect.arrayContaining([
        "X-Content-Type-Options",
        "Referrer-Policy",
        "X-Frame-Options",
        "Strict-Transport-Security",
        "Permissions-Policy",
      ])
    );
  });
});
