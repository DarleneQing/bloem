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
    // Written out on purpose (not read from the config): removing any source must fail this test.
    const expectedCsp = [
      "default-src 'self'",
      "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval' https://js.stripe.com https://*.js.stripe.com https://www.instagram.com https://cdn.jsdelivr.net/npm/browser-image-compression@2.0.2/",
      "style-src 'self' 'unsafe-inline'",
      "img-src 'self' blob: data: https://tiqkyqspjnuyjkfazyzg.supabase.co https://*.stripe.com https://*.cdninstagram.com https://www.instagram.com",
      "font-src 'self' data:",
      "connect-src 'self' https://tiqkyqspjnuyjkfazyzg.supabase.co https://api.stripe.com https://*.stripe.com https://www.instagram.com https://fastly.jsdelivr.net/npm/zxing-wasm@3.1.8/",
      "frame-src 'self' blob: https://js.stripe.com https://*.js.stripe.com https://hooks.stripe.com https://checkout.stripe.com https://www.google.com https://www.instagram.com",
      "worker-src 'self' blob:",
      "object-src 'none'",
      "base-uri 'self'",
      "form-action 'self'",
      "frame-ancestors 'none'",
    ].join("; ");
    expect(expectedCsp).not.toMatch(/report-(uri|to)/);
    expect(headers).toEqual([
      { key: "X-Content-Type-Options", value: "nosniff" },
      { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
      { key: "X-Frame-Options", value: "DENY" },
      { key: "Strict-Transport-Security", value: "max-age=63072000; includeSubDomains" },
      // camera=(self) is required by the QR scanners
      { key: "Permissions-Policy", value: "camera=(self), microphone=(), geolocation=()" },
      { key: "Content-Security-Policy-Report-Only", value: expectedCsp },
    ]);
  });
});
