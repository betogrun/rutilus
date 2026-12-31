import "./polyfills";

import { DefaultRubyVM } from "@ruby/wasm-wasi/dist/browser";
import rubyWasmModule from "@ruby/3.4-wasm-wasi/dist/ruby+stdlib.wasm?module";

import versionRb from "../../../lib/rutilus/version.rb?raw";
import securityRb from "../../../lib/rutilus/security.rb?raw";
import effectRb from "../../../lib/rutilus/effect.rb?raw";
import requestRb from "../../../lib/rutilus/request.rb?raw";
import responseRb from "../../../lib/rutilus/response.rb?raw";
import routerRb from "../../../lib/rutilus/router.rb?raw";
import contextRb from "../../../lib/rutilus/context.rb?raw";
import appRb from "../../../lib/rutilus/app.rb?raw";
import helloAppRb from "../../../examples/hello/app.rb?raw";

const DEFAULT_MAX_BODY_BYTES = 1024 * 1024; // 1 MiB
const DEFAULT_MAX_EFFECTS = 64;

type EffectStep = {
  type: "effect";
  fiber_id: string;
  op: string;
  payload: Record<string, unknown>;
};

type ResponseStep = {
  type: "response";
  status: number;
  headers: Record<string, string>;
  body: string;
};

type R2StreamStep = {
  type: "r2_stream";
  binding: string;
  key: string;
  status: number;
  headers: Record<string, string>;
};

type Step = EffectStep | ResponseStep | R2StreamStep;

type RubyVMHandle = {
  eval: (code: string) => { toString(): string };
};

class PayloadTooLargeError extends Error {
  constructor(limit: number) {
    super(`Request body exceeded maximum size of ${limit} bytes`);
    this.name = "PayloadTooLargeError";
  }
}

function toRubyString(value: string): string {
  // Single-quoted Ruby strings never perform `#{...}` interpolation, preventing
  // accidental syntax errors and injection when passing arbitrary payloads/source.
  return `'${value.replace(/\\/g, "\\\\").replace(/'/g, "\\'")}'`;
}

let vmPromise: Promise<{ vm: RubyVMHandle; bootMs: number }> | null = null;

// Initialize the Ruby VM lazily on the first request inside the isolate.
// CRuby calls WASI `random_get` during VM initialization to seed hash tables,
// which Cloudflare Workers forbids in top-level global scope.
async function getRubyVM(): Promise<{ vm: RubyVMHandle; bootMs: number; coldStart: boolean }> {
  const coldStart = vmPromise === null;
  if (!vmPromise) {
    vmPromise = (async () => {
      const t0 = Date.now();
      const { vm } = await DefaultRubyVM(rubyWasmModule, {
        consolePrint: true,
        env: {
          RUBYOPT: "--disable-did_you_mean",
        },
      });

      // Load core Rutilus modules into the VM without relying on filesystem paths.
      vm.eval("module Rutilus; class Error < StandardError; end; end");
      for (const src of [
        versionRb,
        securityRb,
        effectRb,
        requestRb,
        responseRb,
        routerRb,
        contextRb,
        appRb,
      ]) {
        vm.eval(src);
      }

      // Mark "rutilus" as loaded so user apps can write `require "rutilus"`.
      vm.eval('$LOADED_FEATURES << "rutilus.rb"');
      vm.eval(`$rutilus_app = eval(${toRubyString(helloAppRb)}, TOPLEVEL_BINDING, "examples/hello/app.rb")`);

      const bootMs = Date.now() - t0;
      return { vm: vm as RubyVMHandle, bootMs };
    })();
  }
  const { vm, bootMs } = await vmPromise;
  return { vm, bootMs, coldStart };
}

function headersToRecord(headers: Headers): Record<string, string> {
  const out: Record<string, string> = {};
  headers.forEach((value, key) => {
    out[key] = value;
  });
  return out;
}

function parsePositiveInt(value: unknown, fallback: number): number {
  const parsed = Number(value);
  return Number.isInteger(parsed) && parsed > 0 ? parsed : fallback;
}

async function readBoundedTextBody(request: Request, maxBytes: number): Promise<string | null> {
  if (request.method === "GET" || request.method === "HEAD") {
    return null;
  }

  const contentLength = request.headers.get("content-length");
  if (contentLength !== null) {
    const declared = Number(contentLength);
    if (Number.isFinite(declared) && declared > maxBytes) {
      throw new PayloadTooLargeError(maxBytes);
    }
  }

  if (!request.body) {
    return null;
  }

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let totalBytes = 0;

  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;

      totalBytes += value.byteLength;
      if (totalBytes > maxBytes) {
        await reader.cancel();
        throw new PayloadTooLargeError(maxBytes);
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  const merged = new Uint8Array(totalBytes);
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(merged);
}

async function executeEffect(
  op: string,
  payload: Record<string, unknown>,
  env: Record<string, unknown>
): Promise<unknown> {
  switch (op) {
    case "parallel": {
      const effects = payload.effects;
      if (Array.isArray(effects)) {
        return Promise.all(
          effects.map((e: EffectStep) => executeEffect(e.op, e.payload, env))
        );
      }
      const entries = Object.entries(effects as Record<string, EffectStep>);
      const results = await Promise.all(
        entries.map(async ([k, e]) => [k, await executeEffect(e.op, e.payload, env)] as const)
      );
      return Object.fromEntries(results);
    }

    case "d1_all":
    case "d1_first":
    case "d1_run": {
      const db = env[String(payload.binding)] as D1Database | undefined;
      if (!db) throw new Error(`Missing D1 binding: ${String(payload.binding)}`);
      const params = (payload.params as unknown[]) ?? [];
      const stmt = db.prepare(String(payload.sql)).bind(...params);
      if (op === "d1_first") return stmt.first();
      if (op === "d1_all") return (await stmt.all()).results;
      return stmt.run();
    }

    case "kv_get": {
      const kv = env[String(payload.binding)] as KVNamespace | undefined;
      if (!kv) throw new Error(`Missing KV binding: ${String(payload.binding)}`);
      const format = String(payload.format ?? "text");
      if (format === "json") return kv.get(String(payload.key), "json");
      return kv.get(String(payload.key), "text");
    }

    case "kv_put": {
      const kv = env[String(payload.binding)] as KVNamespace | undefined;
      if (!kv) throw new Error(`Missing KV binding: ${String(payload.binding)}`);
      const opts = payload.ttl ? { expirationTtl: Number(payload.ttl) } : undefined;
      await kv.put(String(payload.key), String(payload.value), opts);
      return true;
    }

    case "r2_get": {
      const bucket = env[String(payload.binding)] as R2Bucket | undefined;
      if (!bucket) throw new Error(`Missing R2 binding: ${String(payload.binding)}`);
      const obj = await bucket.get(String(payload.key));
      return obj ? obj.text() : null;
    }

    case "r2_put": {
      const bucket = env[String(payload.binding)] as R2Bucket | undefined;
      if (!bucket) throw new Error(`Missing R2 binding: ${String(payload.binding)}`);
      const httpMetadata = payload.content_type
        ? { contentType: String(payload.content_type) }
        : undefined;
      await bucket.put(String(payload.key), String(payload.value), { httpMetadata });
      return true;
    }

    case "fetch": {
      const res = await fetch(String(payload.url), {
        method: String(payload.method ?? "GET"),
        headers: (payload.headers as Record<string, string>) ?? {},
        body: payload.body != null ? String(payload.body) : undefined,
      });
      const text = await res.text();
      return {
        status: res.status,
        headers: headersToRecord(res.headers),
        body: text,
      };
    }

    default:
      throw new Error(`Unsupported Rutilus effect: ${op}`);
  }
}

async function buildHttpResponse(
  step: ResponseStep | R2StreamStep,
  env: Record<string, unknown>,
  diagnostics: Record<string, string> | null
): Promise<Response> {
  if (step.type === "r2_stream") {
    const bucket = env[step.binding] as R2Bucket | undefined;
    if (!bucket) {
      console.error(`Missing R2 binding: ${step.binding}`);
      return new Response("Internal Server Error", { status: 500 });
    }
    const obj = await bucket.get(step.key);
    if (!obj) {
      return new Response("Not Found", { status: 404 });
    }
    const headers = new Headers(step.headers);
    if (!headers.has("content-type") && obj.httpMetadata?.contentType) {
      headers.set("content-type", obj.httpMetadata.contentType);
    }
    if (diagnostics) {
      for (const [k, v] of Object.entries(diagnostics)) {
        headers.set(k, v);
      }
    }
    return new Response(obj.body, { status: step.status, headers });
  }

  const headers = new Headers(step.headers);
  if (diagnostics) {
    for (const [k, v] of Object.entries(diagnostics)) {
      headers.set(k, v);
    }
  }
  return new Response(step.body, {
    status: step.status,
    headers,
  });
}

export default {
  async fetch(request: Request, env: Record<string, unknown>): Promise<Response> {
    const reqStart = Date.now();
    const maxBodyBytes = parsePositiveInt(env.RUTILUS_MAX_BODY_BYTES, DEFAULT_MAX_BODY_BYTES);
    const maxEffects = parsePositiveInt(env.RUTILUS_MAX_EFFECTS, DEFAULT_MAX_EFFECTS);
    const debugHeadersEnabled = String(env.RUTILUS_DEBUG ?? "") === "1";

    let body: string | null;
    try {
      body = await readBoundedTextBody(request, maxBodyBytes);
    } catch (err) {
      if (err instanceof PayloadTooLargeError) {
        return new Response("Payload Too Large", { status: 413 });
      }
      throw err;
    }

    const { vm, bootMs, coldStart } = await getRubyVM();
    const rubyStart = Date.now();
    const url = new URL(request.url);

    const reqPayload = JSON.stringify({
      method: request.method,
      url: request.url,
      path: url.pathname,
      headers: headersToRecord(request.headers),
      body,
    });

    let activeFiberId: string | null = null;
    let effectCount = 0;

    try {
      let step: Step = JSON.parse(
        vm.eval(`$rutilus_app.start_json(${toRubyString(reqPayload)})`).toString()
      );

      while (step.type === "effect") {
        activeFiberId = step.fiber_id;
        effectCount += 1;
        if (effectCount > maxEffects) {
          throw new Error(`Effect limit exceeded (${maxEffects} effects per request)`);
        }

        const result = await executeEffect(step.op, step.payload, env);
        const resultJson = JSON.stringify(result ?? null);
        step = JSON.parse(
          vm
            .eval(
              `$rutilus_app.resume_json(${toRubyString(activeFiberId)}, ${toRubyString(resultJson)})`
            )
            .toString()
        );
        if (step.type !== "effect") {
          activeFiberId = null;
        }
      }

      const diagnostics = debugHeadersEnabled
        ? {
            "x-rutilus-cold-start": String(coldStart),
            "x-rutilus-boot-ms": String(bootMs),
            "x-rutilus-handle-ms": String(Date.now() - rubyStart),
            "x-rutilus-total-ms": String(Date.now() - reqStart),
            "x-rutilus-effects": String(effectCount),
          }
        : null;

      return await buildHttpResponse(step, env, diagnostics);
    } catch (err) {
      console.error("[rutilus] Unhandled Worker error:", err);
      return new Response("Internal Server Error", {
        status: 500,
        headers: { "content-type": "text/plain; charset=utf-8" },
      });
    } finally {
      if (activeFiberId !== null) {
        try {
          vm.eval(`$rutilus_app.cancel_json(${toRubyString(activeFiberId)})`);
        } catch (cancelErr) {
          console.error("[rutilus] Failed to cancel suspended Fiber:", cancelErr);
        }
      }
    }
  },
};
