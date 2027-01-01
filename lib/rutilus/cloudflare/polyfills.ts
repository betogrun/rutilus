// Minimal polyfills required for @ruby/wasm-wasi inside Cloudflare Workers (workerd).

if (typeof globalThis.FinalizationRegistry === "undefined") {
  // Intentionally retains nothing: keeping references to registered targets or held
  // values would leak memory across every request served by the isolate.
  class NoopFinalizationRegistry<T> {
    constructor(_cleanup: (heldValue: T) => void) {}

    register(_target: object, _heldValue: T, _unregisterToken?: object): void {}

    unregister(_unregisterToken: object): boolean {
      return false;
    }
  }

  (globalThis as Record<string, unknown>).FinalizationRegistry = NoopFinalizationRegistry;
}

// Cloudflare Workers forbids dynamic code generation via `new Function(...)`.
// The bundled `js` gem in @ruby/wasm-wasi only uses a tiny set of constant
// return bodies during initialization; stub those safely without eval.
const SAFE_FUNCTION_BODIES = new Map<string, (...args: unknown[]) => unknown>([
  ["return undefined", () => undefined],
  ["return null", () => null],
  ["return true", () => true],
  ["return false", () => false],
  ["return []", () => []],
  ["return {}", () => ({})],
]);

if (typeof globalThis.Function === "function") {
  const OriginalFunction = globalThis.Function;

  const FunctionStub = function (...args: string[]): (...fnArgs: unknown[]) => unknown {
    if (args.length > 0) {
      const body = args[args.length - 1].trim().replace(/;$/, "");
      const handler = SAFE_FUNCTION_BODIES.get(body);
      if (handler) {
        return handler;
      }
    }
    throw new Error("Dynamic code generation is not permitted");
  };

  Object.setPrototypeOf(FunctionStub, OriginalFunction);
  FunctionStub.prototype = OriginalFunction.prototype;
  (globalThis as Record<string, unknown>).Function = FunctionStub;
}
