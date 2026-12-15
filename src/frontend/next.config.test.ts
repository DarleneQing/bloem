import { describe, expect, it } from "vitest";
// eslint-disable-next-line @typescript-eslint/no-require-imports
const config = require("./next.config.js");

describe("next.config", () => {
  it("does not inline INVITE_COOKIE_SECRET into the bundle", () => {
    expect(config.env?.INVITE_COOKIE_SECRET).toBeUndefined();
  });

  it("sets exactly these headers on every route", async () => {
    const rules = await config.headers();
    expect(rules).toHaveLength(1);
    expect(rules[0].source).toBe("/:path*");
    const { headers } = rules[0];
    const csp = headers.find((h: { key: string }) => h.key === "Content-Security-Policy-Report-Only");
    expect(csp.value).toContain("frame-src 'self' blob: https://js.stripe.com");
    expect(headers.filter((h: { key: string }) => h.key === "Content-Security-Policy")).toHaveLength(0);
    expect(csp.value).not.toMatch(/report-(uri|to)/);
    expect(headers).toEqual([
      { key: "X-Content-Type-Options", value: "nosniff" },
      { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
      { key: "X-Frame-Options", value: "DENY" },
      { key: "Strict-Transport-Security", value: "max-age=63072000; includeSubDomains" },
      // camera=(self) is required by the QR scanners
      { key: "Permissions-Policy", value: "camera=(self), microphone=(), geolocation=()" },
      { key: "Content-Security-Policy-Report-Only", value: csp.value },
    ]);
  });
});
