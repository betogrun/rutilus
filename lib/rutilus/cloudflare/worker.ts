import "./polyfills";

import { DefaultRubyVM } from "@ruby/wasm-wasi/dist/browser";
import defaultRubyWasmModule from "@ruby/3.4-wasm-wasi/dist/ruby+stdlib.wasm?module";
import { CORE_RUBY_SOURCES } from "./core-sources";

const DEFAULT_MAX_BODY_BYTES = 1024 * 1024; // 1 MiB
const DEFAULT_MAX_EFFECTS = 64;

// Virtual directory that mirrors the application root when `appFiles` is given.
const APP_ROOT = "/app";

// Statuses for which the Fetch API forbids a response body, even an empty one.
const NULL_BODY_STATUSES: ReadonlySet<number> = new Set([204, 205, 304]);

export interface ExtraRubySource {
  filename: string;
  source: string;
}

export interface CreateWorkerOptions {
  /** Ruby source code that evaluates to a Rutilus::App instance. */
  appSource: string;
  /** Virtual filename shown in Ruby backtraces for appSource. */
  appFilename?: string;
  /**
   * Other Ruby files of the application, keyed by POSIX path relative to the app
   * root (e.g. `app/routes/greet.rb`). When present, they are written with
   * `appSource` into a virtual `/app` directory so that `require_relative`,
   * `require`, `__FILE__`, and `__dir__` behave as they do in native CRuby.
   * `/app` is also the working directory, so relative paths resolve from it.
   */
  appFiles?: Record<string, string>;
  /** Additional Ruby files evaluated after core Rutilus modules and before appSource. */
  extraSources?: ExtraRubySource[];
  /** Named ERB view templates exposed to Rutilus::App automatically via `$rutilus_views`. */
  views?: Record<string, string>;
  /** Default maximum request body size in bytes (overridable via `env.RUTILUS_MAX_BODY_BYTES`). */
  maxBodyBytes?: number;
  /** Default maximum effects per request (overridable via `env.RUTILUS_MAX_EFFECTS`). */
  maxEffects?: number;
  /**
   * RUBYOPT value passed to the Ruby WASM VM. The default skips RubyGems and
   * diagnostic extensions to reduce cold boot CPU time, so gems that ship with
   * Ruby but are not default gems cannot be required.
   */
  rubyOpt?: string;
  /** Optional custom compiled WebAssembly.Module (defaults to `@ruby/3.4-wasm-wasi/dist/ruby+stdlib.wasm`). */
  wasmModule?: WebAssembly.Module;
}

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

export function toRubyString(value: string): string {
  // Single-quoted Ruby strings never perform `#{...}` interpolation, preventing
  // accidental syntax errors and injection when passing arbitrary payloads/source.
  return `'${value.replace(/\\/g, "\\\\").replace(/'/g, "\\'")}'`;
}

// Reject anything that could resolve outside APP_ROOT or alias another entry.
function assertSafeAppPath(path: string): void {
  const safe =
    path.endsWith(".rb") &&
    !/[\\\0]/.test(path) &&
    path.split("/").every((part) => part !== "" && part !== "." && part !== "..");
  if (!safe) {
    throw new Error(`Invalid Ruby app file path: ${JSON.stringify(path)}`);
  }
}

// Validate the application files, returning them with the entry file first.
function collectAppSources(
  entryName: string,
  entrySource: string,
  appFiles: Record<string, string>
): [string, string][] {
  const files = Object.entries(appFiles);
  if (files.length === 0) return [];

  const sources: [string, string][] = [[entryName, entrySource], ...files];
  for (const [path] of sources) {
    assertSafeAppPath(path);
  }
  if (Object.prototype.hasOwnProperty.call(appFiles, entryName)) {
    throw new Error(`appFiles must not redefine the entry file ${entryName}`);
  }
  return sources;
}

// Write the application into the VM's in-memory WASI filesystem.
function mountAppSources(vm: RubyVMHandle, sources: [string, string][]): void {
  const directories = new Set<string>([APP_ROOT]);
  for (const [path] of sources) {
    const parts = path.split("/").slice(0, -1);
    parts.forEach((_, i) => directories.add(`${APP_ROOT}/${parts.slice(0, i + 1).join("/")}`));
  }
  // Insertion order guarantees that parents are created before their children.
  for (const directory of directories) {
    const name = toRubyString(directory);
    vm.eval(`Dir.mkdir(${name}) unless Dir.exist?(${name})`);
  }
  for (const [path, source] of sources) {
    vm.eval(`File.binwrite(${toRubyString(`${APP_ROOT}/${path}`)}, ${toRubyString(source)})`);
  }
  vm.eval(`$LOAD_PATH << ${toRubyString(APP_ROOT)}`);
  // WASI starts in `/`. Relative paths such as `Dir.glob("app/routes/**/*.rb")`
  // must resolve from the app root, as they do under `rutilus routes`.
  vm.eval(`Dir.chdir(${toRubyString(APP_ROOT)})`);
}

function normalizeViewKey(rawKey: string): string {
  return rawKey.replace(/^\.?\//, "").replace(/^views\//, "");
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

// Count leaf effects so a `parallel` batch cannot bypass the effect limit. An
// empty batch counts as one effect; otherwise looping over it would never stop.
function countEffects(op: string, payload: Record<string, unknown>): number {
  if (op !== "parallel") return 1;

  const nested = Object.values(payload.effects as Record<string, EffectStep> | EffectStep[]);
  const total = nested.reduce((sum, e) => sum + countEffects(e.op, e.payload), 0);
  return Math.max(1, total);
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

function plainTextResponse(body: string, status: number, method: string): Response {
  return new Response(method === "HEAD" ? null : body, {
    status,
    headers: { "content-type": "text/plain; charset=utf-8" },
  });
}

async function buildHttpResponse(
  step: ResponseStep | R2StreamStep,
  env: Record<string, unknown>,
  diagnostics: Record<string, string> | null,
  method: string
): Promise<Response> {
  const bodyless = method === "HEAD" || NULL_BODY_STATUSES.has(step.status);

  if (step.type === "r2_stream") {
    const bucket = env[step.binding] as R2Bucket | undefined;
    if (!bucket) {
      console.error(`Missing R2 binding: ${step.binding}`);
      return plainTextResponse("Internal Server Error", 500, method);
    }
    // Only fetch object metadata when no body will be sent.
    let obj: R2Object | null;
    let objBody: ReadableStream | null = null;
    if (bodyless) {
      obj = await bucket.head(step.key);
    } else {
      const stored = await bucket.get(step.key);
      obj = stored;
      objBody = stored?.body ?? null;
    }
    if (!obj) {
      return plainTextResponse("Not Found", 404, method);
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
    return new Response(objBody, { status: step.status, headers });
  }

  const headers = new Headers(step.headers);
  if (diagnostics) {
    for (const [k, v] of Object.entries(diagnostics)) {
      headers.set(k, v);
    }
  }
  return new Response(bodyless ? null : step.body, {
    status: step.status,
    headers,
  });
}

/**
 * Create a Cloudflare Workers fetch handler backed by a Rutilus Ruby application.
 */
export function createWorker(options: CreateWorkerOptions): {
  fetch(request: Request, env: Record<string, unknown>): Promise<Response>;
} {
  const {
    appSource,
    appFilename = "app.rb",
    appFiles = {},
    extraSources = [],
    views = {},
    maxBodyBytes: defaultMaxBodyBytes = DEFAULT_MAX_BODY_BYTES,
    maxEffects: defaultMaxEffects = DEFAULT_MAX_EFFECTS,
    rubyOpt = "--disable=gems,did_you_mean,error_highlight,syntax_suggest",
    wasmModule = defaultRubyWasmModule,
  } = options;

  // Validated eagerly so that a bad path fails at startup, not on a request.
  const appSources = collectAppSources(appFilename, appSource, appFiles);

  let vmPromise: Promise<{ vm: RubyVMHandle; bootMs: number }> | null = null;

  // Initialize the Ruby VM lazily on the first request inside the isolate.
  // CRuby calls WASI `random_get` during VM initialization to seed hash tables,
  // which Cloudflare Workers forbids in top-level global scope.
  async function getRubyVM(): Promise<{ vm: RubyVMHandle; bootMs: number; coldStart: boolean }> {
    const coldStart = vmPromise === null;
    if (!vmPromise) {
      vmPromise = (async () => {
        const t0 = Date.now();
        const { vm } = await DefaultRubyVM(wasmModule, {
          consolePrint: true,
          env: {
            RUBYOPT: rubyOpt,
          },
        });

        // Load core Rutilus modules into the VM without relying on filesystem paths.
        vm.eval("module Rutilus; class Error < StandardError; end; end");
        for (const entry of CORE_RUBY_SOURCES) {
          vm.eval(
            `eval(${toRubyString(entry.source)}, TOPLEVEL_BINDING, ${toRubyString(entry.filename)})`
          );
        }

        // Mark "rutilus" as loaded so user apps can write `require "rutilus"`.
        vm.eval('$LOADED_FEATURES << "rutilus.rb"');

        // Register bundled ERB views before evaluating the user application.
        const normalizedViews: Record<string, string> = {};
        for (const [key, src] of Object.entries(views)) {
          normalizedViews[normalizeViewKey(key)] = src;
        }
        vm.eval(`$rutilus_views = JSON.parse(${toRubyString(JSON.stringify(normalizedViews))})`);

        for (const extra of extraSources) {
          vm.eval(
            `eval(${toRubyString(extra.source)}, TOPLEVEL_BINDING, ${toRubyString(extra.filename)})`
          );
        }

        let loadApp = `eval(${toRubyString(appSource)}, TOPLEVEL_BINDING, ${toRubyString(appFilename)})`;
        if (appSources.length > 0) {
          mountAppSources(vm, appSources);
          const entryPath = toRubyString(`${APP_ROOT}/${appFilename}`);
          // Keep a nested `require_relative` of the entry from evaluating it twice.
          vm.eval(`$LOADED_FEATURES << ${entryPath}`);
          // Unlike `eval`, this keeps the last value and resolves `require_relative`.
          loadApp = `RubyVM::InstructionSequence.compile_file(${entryPath}).eval`;
        }

        // Same resolution as `rutilus routes`: the last expression, else APP.
        // A `$rutilus_app` assigned by the app itself is the final fallback.
        vm.eval(
          `result = ${loadApp}\n` +
            "$rutilus_app = [result, (::APP if defined?(::APP)), $rutilus_app]" +
            ".find { |app| app.respond_to?(:start_json) } || result"
        );
        if (vm.eval("$rutilus_app.respond_to?(:start_json)").toString() !== "true") {
          const actual = vm.eval("$rutilus_app.class").toString();
          throw new Error(
            `${appFilename} must evaluate to a Rutilus::App instance (got ${actual}). ` +
              "Make the app the last expression in the file or assign it to APP."
          );
        }

        const bootMs = Date.now() - t0;
        return { vm: vm as RubyVMHandle, bootMs };
      })();
    }

    const pending = vmPromise;
    try {
      const { vm, bootMs } = await pending;
      return { vm, bootMs, coldStart };
    } catch (err) {
      // Let the next request retry instead of caching the failure for the lifetime
      // of the isolate. The identity check protects a retry already in progress.
      if (vmPromise === pending) {
        vmPromise = null;
      }
      throw err;
    }
  }

  return {
    async fetch(request: Request, env: Record<string, unknown>): Promise<Response> {
      const reqStart = Date.now();
      const maxBodyBytes = parsePositiveInt(env.RUTILUS_MAX_BODY_BYTES, defaultMaxBodyBytes);
      const maxEffects = parsePositiveInt(env.RUTILUS_MAX_EFFECTS, defaultMaxEffects);
      const debugHeadersEnabled = String(env.RUTILUS_DEBUG ?? "") === "1";

      let vm: RubyVMHandle | null = null;
      let activeFiberId: string | null = null;
      let effectCount = 0;

      try {
        const body = await readBoundedTextBody(request, maxBodyBytes);
        const boot = await getRubyVM();
        vm = boot.vm;

        const rubyStart = Date.now();
        const url = new URL(request.url);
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

        while (step.type === "effect") {
          activeFiberId = step.fiber_id;
          effectCount += countEffects(step.op, step.payload);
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
              "x-rutilus-cold-start": String(boot.coldStart),
              "x-rutilus-boot-ms": String(boot.bootMs),
              "x-rutilus-handle-ms": String(Date.now() - rubyStart),
              "x-rutilus-total-ms": String(Date.now() - reqStart),
              "x-rutilus-effects": String(effectCount),
            }
          : null;

        return await buildHttpResponse(step, env, diagnostics, request.method);
      } catch (err) {
        if (err instanceof PayloadTooLargeError) {
          return plainTextResponse("Payload Too Large", 413, request.method);
        }
        console.error("[rutilus] Unhandled Worker error:", err);
        return plainTextResponse("Internal Server Error", 500, request.method);
      } finally {
        if (vm !== null && activeFiberId !== null) {
          try {
            vm.eval(`$rutilus_app.cancel_json(${toRubyString(activeFiberId)})`);
          } catch (cancelErr) {
            console.error("[rutilus] Failed to cancel suspended Fiber:", cancelErr);
          }
        }
      }
    },
  };
}
