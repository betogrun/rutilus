import { cloudflare } from "@cloudflare/vite-plugin";
import { defineConfig } from "vite";

export default defineConfig({
  plugins: [cloudflare()],
  server: {
    fs: {
      // Allow importing Ruby sources from ../../lib and ../../examples in dev mode.
      allow: ["../.."],
    },
  },
});
