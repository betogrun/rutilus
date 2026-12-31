# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Cloudflare Workers runtime powered by `cf` (`cloudflare.config.ts`), Vite 8, `@cloudflare/vite-plugin`, and `@ruby/3.4-wasm-wasi` (`2.11.2`).
- Minimal `workerd` polyfills (`FinalizationRegistry` and safe `Function` stub) and diagnostic timing headers (`x-rutilus-*`) in `runtime/cloudflare/src/`.
- Live Fiber effect routes (`/effect/fetch` and `/effect/parallel`) in `examples/hello/app.rb` verified on both local `cf dev` and Cloudflare Workers Free tier.
- Static landing page for `rutilus.dev` in `site/index.html`.
- Cloudflare Workers Static Assets deployment configuration in `cloudflare.config.ts` for `rutilus.dev`.
- `CHANGELOG.md` following Keep a Changelog and Conventional Commits conventions.

### Changed
- Migrated `runtime/cloudflare/` from `wrangler.jsonc` to `cf` (`cloudflare.config.ts` + `vite.config.ts`), removing the Wrangler dependency.
- Updated examples, documentation, and unit tests to use standard web development routes (`/posts/:slug`, `/files/*path`).

### Fixed
- Escaped Ruby strings passed across the JS/WASM boundary using single-quoted Ruby literals (`toRubyString`) to prevent `#{...}` interpolation bugs and injection in request payloads and loaded Ruby sources.
- Defined `Rutilus::Error` in the WASM VM bootstrap alongside core modules.

## [0.1.0] - 2026-12-31

### Added
- Initial Sans-I/O Ruby web framework core (`Rutilus::App`, `Router`, `Context`, `Request`, `Response`, `Effect`).
- Fiber-based effect protocol supporting Cloudflare D1, KV, R2, `fetch`, `parallel`, and zero-copy `r2_stream` directives.
- In-memory `Rutilus::TestRunner` for fast native CRuby unit testing.
- Minimal Cloudflare Workers TypeScript host (`runtime/cloudflare/`) powered by `@ruby/3.4-wasm-wasi`.

[Unreleased]: https://github.com/betogrun/rutilus/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/betogrun/rutilus/releases/tag/v0.1.0
