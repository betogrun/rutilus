// Minimal polyfills required for @ruby/wasm-wasi inside Cloudflare Workers (workerd).

if (typeof globalThis.FinalizationRegistry === "undefined") {
  class NoopFinalizationRegistry<T> {
    private readonly registry = new Map<T, unknown>();

    constructor(_cleanup: (heldValue: T) => void) {}

    register(target: object, heldValue: T, unregisterToken?: object): void {
      this.registry.set(heldValue, unregisterToken ?? target);
    }

    unregister(unregisterToken: object): boolean {
      for (const [heldValue, token] of this.registry.entries()) {
        if (token === unregisterToken) {
          this.registry.delete(heldValue);
          return true;
        }
      }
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
