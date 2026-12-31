import "./polyfills";

import { DefaultRubyVM } from "@ruby/wasm-wasi/dist/browser";
import rubyWasmModule from "@ruby/3.4-wasm-wasi/dist/ruby+stdlib.wasm?module";

import versionRb from "../../../lib/rutilus/version.rb?raw";
import effectRb from "../../../lib/rutilus/effect.rb?raw";
import requestRb from "../../../lib/rutilus/request.rb?raw";
import responseRb from "../../../lib/rutilus/response.rb?raw";
import routerRb from "../../../lib/rutilus/router.rb?raw";
import contextRb from "../../../lib/rutilus/context.rb?raw";
import appRb from "../../../lib/rutilus/app.rb?raw";
import helloAppRb from "../../../examples/hello/app.rb?raw";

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
  diagnostics: Record<string, string>
): Promise<Response> {
  if (step.type === "r2_stream") {
    const bucket = env[step.binding] as R2Bucket | undefined;
    if (!bucket) {
      return new Response(`Missing R2 binding: ${step.binding}`, { status: 500 });
    }
    const obj = await bucket.get(step.key);
    if (!obj) {
      return new Response("Not Found", { status: 404 });
    }
    const headers = new Headers(step.headers);
    if (!headers.has("content-type") && obj.httpMetadata?.contentType) {
      headers.set("content-type", obj.httpMetadata.contentType);
    }
    for (const [k, v] of Object.entries(diagnostics)) {
      headers.set(k, v);
    }
    return new Response(obj.body, { status: step.status, headers });
  }

  const headers = new Headers(step.headers);
  for (const [k, v] of Object.entries(diagnostics)) {
    headers.set(k, v);
  }
  return new Response(step.body, {
    status: step.status,
    headers,
  });
}

export default {
  async fetch(request: Request, env: Record<string, unknown>): Promise<Response> {
    const reqStart = Date.now();
    const { vm, bootMs, coldStart } = await getRubyVM();
    const rubyStart = Date.now();

    const url = new URL(request.url);
    const hasBody = request.method !== "GET" && request.method !== "HEAD";
    const body = hasBody ? await request.text() : null;

    const reqPayload = JSON.stringify({
      method: request.method,
      url: request.url,
      path: url.pathname,
      headers: headersToRecord(request.headers),
      body,
    });

    let step: Step = JSON.parse(
      vm.eval(`$rutilus_app.start_json(${toRubyString(reqPayload)})`).toString()
    );

    let effectCount = 0;
    while (step.type === "effect") {
      effectCount += 1;
      const result = await executeEffect(step.op, step.payload, env);
      const resultJson = JSON.stringify(result ?? null);
      step = JSON.parse(
        vm
          .eval(
            `$rutilus_app.resume_json(${toRubyString(step.fiber_id)}, ${toRubyString(resultJson)})`
          )
          .toString()
      );
    }

    const totalMs = Date.now() - reqStart;
    const handleMs = Date.now() - rubyStart;

    return buildHttpResponse(step, env, {
      "x-rutilus-cold-start": String(coldStart),
      "x-rutilus-boot-ms": String(bootMs),
      "x-rutilus-handle-ms": String(handleMs),
      "x-rutilus-total-ms": String(totalMs),
      "x-rutilus-effects": String(effectCount),
    });
  },
};
