import assert from "node:assert/strict";
import { afterEach, test } from "node:test";
import { askGemini } from "../functions/_shared/gemini.ts";

const schema = { type: "object", properties: { amount: { type: "integer" } }, required: ["amount"] };
const answer = { amount: 12000 };
const coarena = "coarena.ai";
const gemini = "generativelanguage.googleapis.com";

afterEach(() => delete globalThis.Deno);

function mockProviders(t, primary, { configured = true, fallbackStatus = 200 } = {}) {
  globalThis.Deno = { env: { get: (key) => key === "COARENA_API_KEY" && !configured ? undefined : "test-key" } };
  const calls = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    const host = new URL(url).host;
    calls.push({ host, body: JSON.parse(options.body) });
    if (host === coarena) return primary(options.signal);
    assert.equal(host, gemini);
    return Response.json({ candidates: [{ content: { parts: [{ text: JSON.stringify(answer) }] } }] },
      { status: fallbackStatus });
  });
  return calls;
}

const completion = (content) => Response.json({ choices: [{ message: { content } }] });

test("a successful primary answer needs only one request", async (t) => {
  const calls = mockProviders(t, () => completion(JSON.stringify(answer)));
  const response = await askGemini("Parse", "kopi 12rb", schema);
  assert.deepEqual(await response.json(), answer);
  assert.deepEqual(calls.map((call) => call.host), [coarena]);
});

for (const [name, primary] of [
  ["network failure", () => { throw new TypeError("fetch failed"); }],
  ["HTTP error", () => new Response(null, { status: 503 })],
  ["unreadable response", () => new Response("upstream error")],
  ["missing answer", () => completion("")],
  ["invalid answer JSON", () => completion("{")],
]) {
  test(`Gemini receives the original receipt and schema after a primary ${name}`, async (t) => {
    const calls = mockProviders(t, primary);
    const parts = [{ inlineData: { mimeType: "image/jpeg", data: "AA==" } }, { text: "Read this receipt." }];
    const response = await askGemini("Parse", parts, schema);
    assert.deepEqual(await response.json(), answer);
    assert.deepEqual(calls.map((call) => call.host), [coarena, gemini]);
    assert.deepEqual(calls[1].body.contents[0].parts, parts);
    assert.deepEqual(calls[1].body.generationConfig.responseJsonSchema, schema);
  });
}

// Coarena request req_p6CpXOqDB2JE0M4kKmEu86uu was still writing when finance-chat's 25 s
// budget ran out, so Gemini never got a turn and the app showed no answer.
test("a primary still writing at its own deadline leaves the caller's budget to Gemini", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const calls = mockProviders(t, (signal) =>
    new Promise((_, reject) => signal.addEventListener("abort", () => reject(signal.reason), { once: true })));
  const caller = new AbortController();
  t.after(() => caller.abort());
  const pending = askGemini("Parse", "kopi 12rb", schema, caller.signal);
  pending.catch(() => {});
  await new Promise(setImmediate);
  t.mock.timers.tick(15_000);
  await new Promise(setImmediate);
  assert.deepEqual(calls.map((call) => call.host), [coarena, gemini]);
  assert.deepEqual(await (await pending).json(), answer);
  assert.ok(calls[0].body.max_tokens > 0, "a runaway answer is capped");
});

test("a Gemini-only installation still receives Gemini's rate-limit status", async (t) => {
  const calls = mockProviders(t, undefined, { configured: false, fallbackStatus: 429 });
  const response = await askGemini("Parse", "kopi 12rb", schema);
  assert.equal(response.status, 429);
  assert.deepEqual(calls.map((call) => call.host), [gemini]);
});
