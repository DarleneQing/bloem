"use client";

import Link from "next/link";
import { Button } from "@/components/ui/button";
import type { SummaryView } from "@/lib/admin/suspension-summary-view";

interface SuspensionSummaryPanelProps {
  title: string;
  view: SummaryView;
  onDismiss: () => void;
}

/** One-time report after Suspend / Unsuspend. Nothing here is stored. */
export function SuspensionSummaryPanel({ title, view, onDismiss }: SuspensionSummaryPanelProps) {
  return (
    <section
      aria-label="Suspension summary"
      className="mb-4 rounded-xl border border-border bg-card p-4 text-sm shadow-sm"
    >
      <div className="mb-2 flex items-start justify-between gap-2">
        <h2 className="font-semibold text-brand-purple">{title}</h2>
        <Button type="button" variant="ghost" size="sm" onClick={onDismiss}>
          Dismiss
        </Button>
      </div>
      {view.plainLine && <p className="text-muted-foreground">{view.plainLine}</p>}
      {view.sections.map((section) => (
        <div key={section.key} className="mt-3">
          <h3 className="font-medium">{section.title}</h3>
          <ul className="mt-1 list-disc pl-5 text-muted-foreground">
            {section.lines.map((line) => (
              <li key={line.text}>
                {line.href ? (
                  <Link href={line.href} className="text-brand-purple underline">
                    {line.text}
                  </Link>
                ) : (
                  line.text
                )}
              </li>
            ))}
          </ul>
        </div>
      ))}
    </section>
  );
}
