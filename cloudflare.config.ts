// Cloudflare Workers Static Assets configuration for rutilus.dev.
// When Rutilus WASM dogfooding is ready, add `main` to serve dynamic routes
// alongside static assets on the same Worker and custom domain.
export default {
  worker: {
    name: "rutilus-site",
    compatibilityDate: "2026-12-01",
    assets: {
      htmlHandling: "auto-trailing-slash",
      notFoundHandling: "404-page",
    },
    domains: ["rutilus.dev"],
  },
};
