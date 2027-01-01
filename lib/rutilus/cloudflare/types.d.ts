declare module "*.wasm" {
  const wasmModule: WebAssembly.Module;
  export default wasmModule;
}

declare module "*.wasm?module" {
  const wasmModule: WebAssembly.Module;
  export default wasmModule;
}

declare module "*.rb" {
  const source: string;
  export default source;
}

declare module "*.rb?raw" {
  const source: string;
  export default source;
}

declare module "*.erb?raw" {
  const source: string;
  export default source;
}
