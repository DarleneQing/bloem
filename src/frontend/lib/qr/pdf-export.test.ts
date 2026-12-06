import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { generateQRCodePDF } from "./pdf-export";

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
});
