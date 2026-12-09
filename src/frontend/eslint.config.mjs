import { dirname } from "node:path";
import { fileURLToPath } from "node:url";
import { FlatCompat } from "@eslint/eslintrc";

const compat = new FlatCompat({ baseDirectory: dirname(fileURLToPath(import.meta.url)) });

// Test files are validated by Vitest, not by lint. Linting them previously broke a Vercel
// build over an eslint-disable comment naming a rule that isn't configured here.
const config = [
  {
    ignores: [
      "**/*.test.ts",
      "**/*.test.tsx",
      "**/*.spec.ts",
      "**/*.spec.tsx",
      ".agents/**",
      ".qoder/**",
      ".next/**",
      "node_modules/**",
      "coverage/**",
    ],
  },
  ...compat.extends("next/core-web-vitals"),
];

export default config;
