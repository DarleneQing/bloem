import nextCoreWebVitals from "eslint-config-next/core-web-vitals";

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
  ...nextCoreWebVitals,
  {
    // eslint-plugin-react-hooks 7 (bundled with eslint-config-next 16) adds React Compiler rules.
    // They flag 31 existing spots (24 + 3 + 4). Off here to keep the upgrade PR focused; fixing them is a follow-up.
    rules: {
      "react-hooks/set-state-in-effect": "off",
      "react-hooks/immutability": "off",
      "react-hooks/refs": "off",
    },
  },
];

export default config;
