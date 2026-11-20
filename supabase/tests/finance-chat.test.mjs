import assert from "node:assert/strict";
import { after, test } from "node:test";

let handle;
globalThis.Deno = {
  env: { get: () => "test-key" },
  serve: (handler) => { handle = handler; },
};
await import("../functions/finance-chat/index.ts");
after(() => delete globalThis.Deno);

function ask(text) {
  return handle(new Request("http://localhost/finance-chat", {
    method: "POST", body: JSON.stringify({ text }),
  }));
}

const simulation = { action: "simulate", target: "[p2]", count: 1, unit: "week", rupiah: 5000 };

test("rejects empty and oversized questions before contacting any provider", async (t) => {
  const fetch = t.mock.method(globalThis, "fetch", () => { throw new Error("unexpected call"); });
  for (const text of [" ", null, "a".repeat(501)]) assert.equal((await ask(text)).status, 400);
  assert.equal(fetch.mock.callCount(), 0);
});

for (const [label, command, status] of [
  ["simulation", simulation, 200],
  ["fabricated target", { ...simulation, target: "[p4]" }, 502],
  ["unknown action", { ...simulation, action: "delete" }, 502],
  ["negative cost", { ...simulation, rupiah: -2 }, 502],
  ["fractional count", { ...simulation, count: 0.5 }, 502],
]) {
  test(label, async (t) => {
    t.mock.method(globalThis, "fetch", async () => Response.json({
      choices: [{ message: { content: JSON.stringify({ ...command, comment: "ignored" }) } }],
    }));
    const response = await ask("Kurangi [p2] sekali seminggu, pengganti 5rb");
    assert.equal(response.status, status);
    if (status === 200) assert.deepEqual(await response.json(), simulation);
  });
}
