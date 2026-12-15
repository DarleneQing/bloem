/** @type {import('next').NextConfig} */
const SUPABASE_HOST = "tiqkyqspjnuyjkfazyzg.supabase.co";

// Content-Security-Policy in REPORT-ONLY mode: nothing is blocked; violations show in the
// browser console. No report-uri/report-to on purpose (no collection service yet).
// Enforcing (`Content-Security-Policy`) is a later owner decision.
// Inline script/style stay allowed: Next injects inline bootstrap scripts and we have no nonce setup.
const csp = [
  "default-src 'self'",
  // Stripe.js (lib/stripe/client.ts); Instagram embed.js (components/about/instagram-embed.tsx);
  // 'wasm-unsafe-eval' for the QR scanner's WASM decoder (@yudiel/react-qr-scanner).
  // Vercel Analytics/SpeedInsights load from /_vercel/ (same origin).
  "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval' https://js.stripe.com https://www.instagram.com",
  // Tailwind/Next inline styles, Stripe Elements, Instagram embed styles.
  "style-src 'self' 'unsafe-inline'",
  // Supabase storage images (images.remotePatterns); blob:/data: for upload previews, crops, QR codes;
  // Stripe and Instagram embed assets.
  `img-src 'self' blob: data: https://${SUPABASE_HOST} https://*.stripe.com https://*.cdninstagram.com https://www.instagram.com`,
  // Fonts are self-hosted via next/font/local; data: for inlined font bits.
  "font-src 'self' data:",
  // Supabase REST/auth/storage (no realtime used); Stripe API and telemetry;
  // fastly.jsdelivr.net serves the QR scanner WASM decoder (zxing-wasm default).
  `connect-src 'self' https://${SUPABASE_HOST} https://api.stripe.com https://*.stripe.com https://www.instagram.com https://fastly.jsdelivr.net`,
  // Stripe Elements/embedded checkout/3DS; Google Maps embed (via /api/maps/embed redirect);
  // Instagram embeds on /about; blob: for the hidden print iframe (lib/qr/pdf-export.ts printPDF).
  "frame-src 'self' blob: https://js.stripe.com https://hooks.stripe.com https://checkout.stripe.com https://www.google.com https://www.instagram.com",
  "object-src 'none'",
  "base-uri 'self'",
  "form-action 'self'",
  "frame-ancestors 'none'",
].join("; ");

// Basic hardening headers.
const securityHeaders = [
  { key: "X-Content-Type-Options", value: "nosniff" },
  { key: "Referrer-Policy", value: "strict-origin-when-cross-origin" },
  { key: "X-Frame-Options", value: "DENY" },
  { key: "Strict-Transport-Security", value: "max-age=63072000; includeSubDomains" },
  { key: "Permissions-Policy", value: "camera=(self), microphone=(), geolocation=()" },
  { key: "Content-Security-Policy-Report-Only", value: csp },
];

const nextConfig = {
  async headers() {
    return [
      {
        source: "/:path*",
        headers: securityHeaders,
      },
    ];
  },
  async redirects() {
    return [
      {
        source: "/explore",
        destination: "/home",
        permanent: true,
      },
    ];
  },
  images: {
    remotePatterns: [
      {
        protocol: 'https',
        hostname: 'tiqkyqspjnuyjkfazyzg.supabase.co',
        port: '',
        pathname: '/storage/v1/object/**',
      },
    ],
  },
}

module.exports = nextConfig

