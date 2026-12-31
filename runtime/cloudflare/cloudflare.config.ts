import { defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: "rutilus-hello",
    entrypoint: "./src/index.ts",
    compatibilityDate: "2026-12-01",
  },
});
