// Shared by the Edge Functions that ask an LLM for JSON.
//
// Primary:  DeepSeek V4.1 Flash via the Coarena Model API (OpenAI-compatible).
// Fallback: Gemini 3.5 Flash Lite via Google AI (the original path).
//
// Both COARENA_API_KEY and GEMINI_API_KEY are secrets set in the Supabase
// dashboard (Edge Functions > Secrets); neither ships in the app.

const COARENA_MODEL = "deepseek-v4-1-flash-1017";
const GEMINI_MODEL = "gemini-3.5-flash-lite";

// Coarena usually answers in 1-5 s, but a call can keep writing (req_p6CpXOqDB2JE0M4kKmEu86uu
// ran past finance-chat's 25 s budget). Its own deadline and output cap leave time for Gemini.
const COARENA_DEADLINE_MS = 15_000;
const COARENA_MAX_TOKENS = 4096; // reasoning included; a normal reply uses under 1,000

/** A piece of the user's turn: text, or an inline image such as a receipt photo. */
export type Part = { text: string } | { inlineData: { mimeType: string; data: string } };

// ---------------------------------------------------------------------------
// Coarena (primary) – OpenAI chat-completions format
// ---------------------------------------------------------------------------

/** Converts our Part[] to OpenAI content parts. */
function toOpenAIParts(input: Part[]): object[] {
  return input.map((p) => {
    if ("text" in p) return { type: "text", text: p.text };
    // inlineData → OpenAI image_url with a data URI
    const { mimeType, data } = p.inlineData;
    return { type: "image_url", image_url: { url: `data:${mimeType};base64,${data}` } };
  });
}

async function askCoarena(instruction: string, input: string | Part[], schema: object, signal?: AbortSignal): Promise<string | null> {
  const key = Deno.env.get("COARENA_API_KEY");
  if (!key) return null; // no key configured → skip to fallback

  const systemPrompt = `${instruction}\n\nIMPORTANT: You must output ONLY a valid JSON object matching this schema:\n${JSON.stringify(schema)}`;
  const userContent = typeof input === "string" ? input : toOpenAIParts(input);

  const deadline = new AbortController();
  const timer = setTimeout(() => deadline.abort(new Error("coarena deadline")), COARENA_DEADLINE_MS);
  try {
    const res = await fetch("https://coarena.ai/api/v1/chat/completions", {
      method: "POST",
      signal: signal ? AbortSignal.any([signal, deadline.signal]) : deadline.signal,
      headers: { "content-type": "application/json", authorization: `Bearer ${key}` },
      body: JSON.stringify({
        model: COARENA_MODEL,
        messages: [
          { role: "system", content: systemPrompt },
          { role: "user", content: userContent },
        ],
        response_format: { type: "json_object" },
        max_tokens: COARENA_MAX_TOKENS,
      }),
    });

    if (!res.ok) {
      console.error("coarena", res.status);
      return null; // any error → fall back to Gemini
    }

    const body = await res.json();
    const answer: string | undefined = body.choices?.[0]?.message?.content;
    if (typeof answer !== "string" || !answer) {
      console.error("coarena returned no answer", body.choices?.[0]?.finish_reason);
      return null;
    }

    JSON.parse(answer);
    return answer;
  } catch (error) {
    if (deadline.signal.aborted && !signal?.aborted) console.error("coarena missed its deadline");
    throw error;
  } finally {
    clearTimeout(timer);
  }
}

// ---------------------------------------------------------------------------
// Gemini (fallback) – Google AI generateContent format
// ---------------------------------------------------------------------------

async function askGeminiDirect(instruction: string, input: string | Part[], schema: object, signal?: AbortSignal): Promise<Response> {
  const gemini = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODEL}:generateContent`, {
    method: "POST",
    signal,
    headers: { "content-type": "application/json", "x-goog-api-key": Deno.env.get("GEMINI_API_KEY") ?? "" },
    body: JSON.stringify({
      systemInstruction: { parts: [{ text: instruction }] },
      contents: [{ role: "user", parts: typeof input === "string" ? [{ text: input }] : input }],
      generationConfig: { responseMimeType: "application/json", responseJsonSchema: schema },
    }),
  });
  if (!gemini.ok) {
    console.error("gemini", gemini.status);
    return Response.json({ error: "gemini unavailable" }, { status: gemini.status === 429 ? 429 : 502 });
  }

  const body = await gemini.json();
  const parts: { text?: string; thought?: boolean }[] = body.candidates?.[0]?.content?.parts ?? [];
  const answer = parts.find((p) => typeof p.text === "string" && !p.thought)?.text;
  if (!answer) {
    console.error("gemini returned no answer");
    return Response.json({ error: "gemini returned no answer" }, { status: 502 });
  }
  return new Response(answer, { headers: { "content-type": "application/json" } });
}

// ---------------------------------------------------------------------------
// Public API – unchanged signature so every Edge Function keeps working
// ---------------------------------------------------------------------------

/** Asks the LLM to answer [input] as JSON matching [schema], and returns the response to send back. */
export async function askGemini(instruction: string, input: string | Part[], schema: object, signal?: AbortSignal): Promise<Response> {
  try {
    const answer = await askCoarena(instruction, input, schema, signal);
    if (answer !== null) {
      return new Response(answer, { headers: { "content-type": "application/json" } });
    }
  } catch {
    signal?.throwIfAborted();
    console.error("coarena request failed or returned invalid JSON");
  }
  return askGeminiDirect(instruction, input, schema, signal);
}
