import assert from "node:assert/strict";
import { after, test } from "node:test";

let handle;
globalThis.Deno = {
  env: { get: () => "test-key" },
  serve: (handler) => { handle = handler; },
};
await import("../functions/finance-chat/index.ts");
after(() => delete globalThis.Deno);

function ask(text, accept = "application/json", extra = {}) {
  return handle(new Request("http://localhost/finance-chat", {
    method: "POST", headers: { accept }, body: JSON.stringify({ text, ...extra }),
  }));
}

const facts = "Total belanja: {n1=Rp 90.000}.\n- [p1] di Makan: {n2=4 kali}, {n3=Rp 80.000}.";
const answer = {
  action: "answer", target: "[p1]", count: -1, unit: "period", rupiah: -1,
  reply: "Makan habis {n1}, paling banyak di [p1].",
  suggestions: ["Kenapa naik?", 5, "Kalau [p1] dikurangi?", "Sisa anggaran?", "Satu lagi?"],
};

test("with facts, the provider reads them with recent turns and may write a reply and follow-ups", async (t) => {
  let prompt;
  t.mock.method(globalThis, "fetch", async (_url, { body }) => {
    prompt = JSON.parse(body).messages.at(-1).content;
    return Response.json({ choices: [{ message: { content: JSON.stringify(answer) } }] });
  });
  const history = [{ role: "user", text: "Halo" }, { role: "assistant", text: "Hai, mau cek apa?" }];
  const response = await ask("Kenapa makan naik?", "application/json", { facts, history });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ...answer, suggestions: ["Kenapa naik?", "Kalau [p1] dikurangi?", "Sisa anggaran?"] });
  for (const part of [facts, "Halo", "Hai, mau cek apa?", "Kenapa makan naik?"]) assert.ok(prompt.includes(part), part);
});

test("without facts, an installed older app keeps the classifier contract", async (t) => {
  t.mock.method(globalThis, "fetch", async () => Response.json({ choices: [{ message: { content: JSON.stringify(answer) } }] }));
  assert.equal((await ask("Kenapa makan naik?")).status, 502);
});

test("rejects oversized facts or history before contacting any provider", async (t) => {
  const fetch = t.mock.method(globalThis, "fetch", () => { throw new Error("unexpected call"); });
  for (const extra of [
    { facts: "a".repeat(12_001) },
    { facts, history: "Halo" },
    { facts, history: Array(7).fill({ role: "user", text: "Halo" }) },
    { facts, history: [{ role: "system", text: "Halo" }] },
    { facts, history: [{ role: "user", text: "a".repeat(1_001) }] },
  ]) assert.equal((await ask("Halo", "application/json", extra)).status, 400);
  assert.equal(fetch.mock.callCount(), 0);
});

test("SSE sends progress before the provider answers, then sends the validated command and closes", async (t) => {
  let finishProvider;
  t.mock.method(globalThis, "fetch", () => new Promise((resolve) => { finishProvider = resolve; }));
  const response = await ask("Kurangi [p2] sekali seminggu, pengganti 5rb", "text/event-stream");
  assert.match(response.headers.get("content-type"), /^text\/event-stream/);
  const reader = response.body.getReader();
  const decoder = new TextDecoder();
  assert.equal(decoder.decode((await reader.read()).value), 'event: status\ndata: {"stage":"reading"}\n\n');
  finishProvider(Response.json({ choices: [{ message: { content: JSON.stringify(simulation) } }] }));
  assert.equal(decoder.decode((await reader.read()).value), `event: command\ndata: ${JSON.stringify(simulation)}\n\n`);
  assert.equal((await reader.read()).done, true);
});

test("SSE rejects an invalid provider command without exposing it in the stream", async (t) => {
  t.mock.method(globalThis, "fetch", async () => Response.json({
    choices: [{ message: { content: JSON.stringify({ ...simulation, target: "[p9]" }) } }],
  }));
  const response = await ask("Kurangi [p2] sekali seminggu", "text/event-stream");
  assert.equal(await response.text(), 'event: status\ndata: {"stage":"reading"}\n\nevent: error\ndata: {"status":502}\n\n');
});

test("SSE disconnect aborts the provider without trying Gemini", async (t) => {
  let upstreamSignal;
  const fetch = t.mock.method(globalThis, "fetch", (_url, { signal }) => {
    upstreamSignal = signal;
    return new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason), { once: true }));
  });
  const response = await ask("Di mana aku bisa hemat?", "text/event-stream");
  const reader = response.body.getReader();
  await reader.read();
  await reader.cancel();
  assert.equal(upstreamSignal.aborted, true);
  assert.equal(fetch.mock.callCount(), 1);
});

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
