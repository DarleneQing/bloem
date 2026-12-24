import type { SVGProps } from "react";

// Instagram and LinkedIn logos. lucide-react 1.x dropped brand icons, so these
// are the exact paths from lucide-react 0.546.0 (ISC licence, https://lucide.dev),
// with the same defaults: 24x24 viewBox, 2px round stroke, currentColor.
export type BrandIconProps = SVGProps<SVGSVGElement> & { size?: number | string };

// lucide hides icons from assistive tech unless the caller labels them.
const hasA11yProp = (props: object) =>
  Object.keys(props).some((k) => k.startsWith("aria-") || k === "role" || k === "title");

function BrandIcon({ size = 24, children, ...props }: BrandIconProps) {
  return (
    <svg
      xmlns="http://www.w3.org/2000/svg"
      width={size}
      height={size}
      viewBox="0 0 24 24"
      fill="none"
      stroke="currentColor"
      strokeWidth={2}
      strokeLinecap="round"
      strokeLinejoin="round"
      {...(hasA11yProp(props) ? {} : { "aria-hidden": "true" })}
      {...props}
    >
      {children}
    </svg>
  );
}

export function Instagram(props: BrandIconProps) {
  return (
    <BrandIcon {...props}>
      <rect width="20" height="20" x="2" y="2" rx="5" ry="5" />
      <path d="M16 11.37A4 4 0 1 1 12.63 8 4 4 0 0 1 16 11.37z" />
      <line x1="17.5" x2="17.51" y1="6.5" y2="6.5" />
    </BrandIcon>
  );
}

export function Linkedin(props: BrandIconProps) {
  return (
    <BrandIcon {...props}>
      <path d="M16 8a6 6 0 0 1 6 6v7h-4v-7a2 2 0 0 0-2-2 2 2 0 0 0-2 2v7h-4v-7a6 6 0 0 1 6-6z" />
      <rect width="4" height="12" x="2" y="9" />
      <circle cx="4" cy="4" r="2" />
    </BrandIcon>
  );
}
