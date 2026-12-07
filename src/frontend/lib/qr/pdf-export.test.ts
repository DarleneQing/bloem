import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { generateQRCodePDF } from "./pdf-export";

// Labels drawn per page, recorded by the jsPDF wrapper below.
const labelRects = vi.hoisted(() => [] as number[]);
// Top edge (mm) of every label drawn, to check none reaches the page footer.
const labelYs = vi.hoisted(() => [] as number[]);

vi.mock("jspdf", async () => {
  const actual = await vi.importActual<typeof import("jspdf")>("jspdf");
  class RecordingJsPDF extends actual.jsPDF {
    constructor(...args: ConstructorParameters<typeof actual.jsPDF>) {
      super(...args);
      const rect = this.rect.bind(this);
      this.rect = ((...a: Parameters<typeof rect>) => {
        if (a[2] === 50 && a[3] === 50) {
          const page = this.getCurrentPageInfo().pageNumber - 1;
          labelRects[page] = (labelRects[page] ?? 0) + 1;
          labelYs.push(a[1] as number);
        }
        return rect(...a);
      }) as typeof this.rect;
    }
  }
  return { ...actual, jsPDF: RecordingJsPDF };
});

// 1x1 transparent PNG
const PNG =
  "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";

describe("generateQRCodePDF", () => {
  beforeEach(() => {
    // pdf-export loads images via the browser Image element; stub it for node.
    vi.stubGlobal(
      "Image",
      class {
        onload?: () => void;
        set src(_: string) {
          queueMicrotask(() => this.onload?.());
        }
      }
    );
  });
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("renders a valid multi-page PDF (21 labels -> 2 pages)", async () => {
    const codes = Array.from({ length: 21 }, (_, i) => ({
      code: `BLM-${i}`,
      qrDataUrl: PNG,
      url: `https://example.com/${i}`,
    }));
    vi.spyOn(console, "error").mockImplementation(() => {});
    // jsPDF addImage only needs a drawable in the browser; in node it is
    // rejected and the placeholder path runs, so the PDF is still produced.
    const blob = await generateQRCodePDF(codes, {
      prefix: "BLM",
      createdAt: "2026-12-04T00:00:00Z",
      codeCount: codes.length,
    });
    const text = Buffer.from(await blob.arrayBuffer()).toString("latin1");
    expect(text.startsWith("%PDF-")).toBe(true);
    expect((text.match(/\/Type\s*\/Page\b/g) ?? []).length).toBe(2);
  });

  // Label borders are the only 50x50mm rects, so counting them per page counts
  // the labels actually drawn (the overflow `continue` skips them silently).
  async function labelsPerPage(count: number, name?: string) {
    labelRects.length = 0;
    labelYs.length = 0;
    vi.spyOn(console, "error").mockImplementation(() => {});
    const codes = Array.from({ length: count }, (_, i) => ({
      code: `BLM-${i}`,
      qrDataUrl: PNG,
      url: `https://example.com/${i}`,
    }));
    await generateQRCodePDF(codes, {
      name,
      prefix: "BLM",
      createdAt: "2026-12-04T00:00:00Z",
      codeCount: count,
    });
    return [...labelRects];
  }

  it.each([
    { label: "named", name: "Spring Market", count: 20, expected: [20] },
    { label: "unnamed", name: undefined, count: 20, expected: [20] },
    { label: "named", name: "Spring Market", count: 21, expected: [20, 1] },
  ])("$label $count-code batch draws every label per page", async ({ name, count, expected }) => {
    expect(await labelsPerPage(count, name)).toEqual(expected);
    // A4 height 297 minus the 5mm bottom margin: no label may reach the footer.
    expect(labelYs.every((y) => y + 50 <= 292)).toBe(true);
  });
});
