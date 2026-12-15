import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextRequest } from "next/server";

const { mockCreateClient } = vi.hoisted(() => ({ mockCreateClient: vi.fn() }));
vi.mock("@/lib/supabase/server", () => ({ createClient: mockCreateClient }));

import { DELETE, PUT } from "./route";

const ID = "11111111-1111-4111-8111-111111111111";
const params = { params: Promise.resolve({ id: ID }) };

function mockRpc(result: unknown) {
  const single = vi.fn().mockResolvedValue(result);
  const rpc = vi.fn().mockReturnValue({ single, then: (r: (v: unknown) => void) => r(result) });
  mockCreateClient.mockResolvedValue({
    auth: { getUser: vi.fn().mockResolvedValue({ data: { user: { id: "user-1" } } }) },
    rpc,
  });
  return rpc;
}

const put = () =>
  new NextRequest("http://localhost/api/hanger-rentals/x", {
    method: "PUT",
    body: JSON.stringify({ hangerCount: 3 }),
  });

beforeEach(() => vi.clearAllMocks());

describe("hanger rental [id] route", () => {
  it("PUT calls the RPC without a seller id", async () => {
    const rpc = mockRpc({ data: { id: ID }, error: null });
    const res = await PUT(put(), params);
    expect(res.status).toBe(200);
    expect(rpc).toHaveBeenCalledWith("rpc_update_hanger_rental_quantity", { p_rental: ID, p_new_count: 3 });
  });

  it("PUT maps SQLSTATE 42501 to 403", async () => {
    mockRpc({ data: null, error: { code: "42501", message: "Not signed in" } });
    const res = await PUT(put(), params);
    expect(res.status).toBe(403);
  });

  it("DELETE calls the RPC without a seller id", async () => {
    const rpc = mockRpc({ error: null });
    const res = await DELETE(new NextRequest("http://localhost/x", { method: "DELETE" }), params);
    expect(res.status).toBe(200);
    expect(rpc).toHaveBeenCalledWith("rpc_cancel_hanger_rental", { p_rental: ID });
  });

  it("DELETE maps SQLSTATE 42501 to 403", async () => {
    mockRpc({ error: { code: "42501", message: "Not signed in" } });
    const res = await DELETE(new NextRequest("http://localhost/x", { method: "DELETE" }), params);
    expect(res.status).toBe(403);
  });
});
