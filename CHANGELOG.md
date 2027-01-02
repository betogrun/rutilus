# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Added build-time prerendering: `App#prerender` declares pages (literal paths or a block, including in mounted sub-apps), and `bundle exec rutilus prerender [app.rb]` (`Rutilus::Prerenderer`) renders them on native CRuby into `public/`. Rendering is audited as read-only (writes, mutating SQL, and network `fetch` without `--allow-network` abort with `Rutilus::PrerenderError`), only `200` responses are written, and a manifest in `.rutilus/` lets later runs prune stale pages without touching hand-authored files.
- Added automatic prerendering to `bundle exec rutilus build` for apps that declare pages, with `--no-prerender` and `--allow-network` flags.
- Added `bundle exec rutilus server [app.rb]`, a zero-dependency native CRuby development server (`Rutilus::LocalServer`) with live reload and `public/` static files.
- Added `Rutilus::RackAdapter` to run any Rutilus app on Rack servers.
- Added `Rutilus::LocalEffects`, which executes KV, object storage, `fetch`, D1 (stubs or optional SQLite), and `parallel` effects locally.
- Added runtime-neutral `db_all`, `db_first`, `db_run`, `storage_get`, `storage_put`, and `storage_stream` effect aliases on `Rutilus::Context`.
- Added multi-file apps on Cloudflare Workers: Ruby files under `app/**/*.rb` are bundled and mounted with `app.rb` in a virtual `/app` directory, so `require_relative`, `require`, `__FILE__`, and `__dir__` work as in CRuby. `/app` is the working directory, so relative paths such as `Dir.glob("app/routes/**/*.rb")` resolve from the app root. Symlinks are skipped, and adding or removing a file takes effect the next time `rutilus dev|build|deploy` runs.
- Added a `public/` directory and Workers static assets config to `rutilus new`. Files in `public/` are served by Cloudflare without booting Ruby WASM and are not part of the script bundle.
- Added a fallback to the `APP` constant (then `$rutilus_app`) in the Worker host when the last expression of `app.rb` is not an app.
- Added the official pure Ruby Flame SVG mark (`docs/assets/rutilus-mark.svg`) and project tagline to `README.md`.
- Added repeated query parameter access (`Request#queries`), lenient `application/x-www-form-urlencoded` body parsing (`Request#form`, `form_param`, `form_values`), and RFC 6265 cookie parsing (`Request#cookies`, `cookie`).
- Added path- and method-scoped middleware (`app.use("/admin/*", method: :post)`), including relative path matching inside mounted sub-apps (`App#route`).
- Added automatic `405 Method Not Allowed` responses with `Allow` headers (`Router#allowed_methods`, `App#method_not_allowed`) and early response termination via `Context#halt`.
- Added ERB partials (`partial(:name, locals:)`) with automatic HTML escaping and `_name` lookup convention.
- Added `App#routes` and the `bundle exec rutilus routes [app.rb]` CLI command.
- Added built-in in-memory fakes (`Rutilus::TestFakes::KV`, `R2`, `D1`, and `Fetch`) integrated into `Rutilus::TestRunner.new(app, kv:, r2:, d1:, fetch:)` with direct store inspection accessors (`runner.kv`, `runner.r2`, `runner.d1`, `runner.fetch_fake`).
- Added recorded leaf effect telemetry (`runner.leaf_effects`, `runner.reset_effects!`) and executable I/O budget / sequential N+1 assertions (`runner.assert_effects!`, `Rutilus::EffectBudgetError`, and `Rutilus::TestAssertions#assert_effects`).
- Added GitHub Actions CI workflow (`.github/workflows/ci.yml`) running native CRuby tests, strict warning-free gem load verification, TypeScript typechecking, Worker builds, and a live local `workerd` smoke test (`scripts/workerd-smoke.mjs`).

### Changed
- `Rutilus::Response` now rejects every control character except horizontal tab in header values, not only CR, LF, and NUL.
- Percent-decoded `:param` and `*wildcard` route captures per RFC 3986 (preserving `+`) using `Rutilus::Router::DecodedParam` so `Rutilus::Security.safe_path` does not double-decode route captures.
- The Cloudflare Worker now defaults to `RUBYOPT=--disable=gems,did_you_mean,error_highlight,syntax_suggest`, reducing cold boot CPU time. Bundled gems (gems that ship with Ruby but are not default gems, such as `base64` and `csv`) can no longer be required inside the Worker unless `createWorker` is given a different `rubyOpt`.
- `Rutilus::Request` and `Rutilus::Security` decode percent-encoding in pure Ruby instead of requiring `uri`, further reducing cold boot CPU time. Worker apps that use `URI` must now `require "uri"` themselves.
- `Rutilus::Template` compiles each template source once into a method and keeps up to 256 of them (least recently used are evicted), making repeated ERB rendering much faster. `Rutilus::Template.clear_cache!` empties the cache. Templates can no longer assign constants or define classes or modules.

## [0.3.0] - 2027-01-01

### Added
- Embedded the Cloudflare Workers TypeScript host (`lib/rutilus/cloudflare/`) directly inside the `rutilus` Ruby gem and added `Rutilus::RuntimeBuilder.prepare!` to auto-generate the gitignored `.rutilus/` runtime directory (`core-sources.ts`, `worker.ts`, `polyfills.ts`, `types.d.ts`, and `entry.ts`).
- Added `rutilus new <app-name>` (`Rutilus::Generator`) to scaffold standalone Rutilus applications requiring zero separate npm framework packages and zero manual TypeScript boilerplate.
- Extracted `Rutilus::Error` into `lib/rutilus/error.rb` so standalone CLI invocations resolve `Rutilus::Error` cleanly.
- Added automatic `HEAD` → `GET` fallback in `Rutilus::Router` with response body suppression and `R2Bucket#head` support in `worker.ts`.

### Changed
- **Breaking (`Context#erb`):** `c.erb(name)` now strictly looks up registered views and raises `Rutilus::Error` on unknown names to prevent template injection; inline ERB strings require the explicit `inline:` keyword (`c.erb(inline: "...")`).
- Normalized route responses inside the middleware chain and routed errors through middleware recovery so `Rutilus::Middleware.secure_headers` applies to both String-returning routes and `500` error pages.
- Updated `Rutilus::TestRunner` to JSON-roundtrip effect results for wire parity with Cloudflare Workers and to count leaf effects inside `parallel` batches against `max_effects`.
- Updated `Rutilus::CLI` (`dev`, `build`, `deploy`, `typecheck`) to automatically prepare `.rutilus/` from the installed gem, reject unknown `new` flags, fail explicitly on invalid `RUTILUS_WORKER_DIR`, and map signal-terminated child processes to `128 + termsig`.
- Simplified `runtime/cloudflare/` to consume `.rutilus/worker` generated from `lib/rutilus/cloudflare/` and removed legacy `site/` and root `cloudflare.config.ts` (now hosted in `betogrun/rutilus-site`).

### Fixed
- Preserved sub-app middlewares (preventing auth bypasses), error handlers, and merged/nested views when mounting sub-apps with `App#route`.
- Eliminated Fiber leaks in `App#start_json`, `resume_json`, `step_fiber`, and `dispatch` on JSON serialization failures and `ScriptError`/`SyntaxError` exceptions, and logged default `500` errors via `warn err.full_message`.
- Prevented isolate poisoning in `worker.ts` when Ruby VM boot fails (`vmPromise` is cleared on rejection and `getRubyVM()` runs inside the `try/catch` boundary) and validated `$rutilus_app`.
- Eliminated unbounded memory retention in `NoopFinalizationRegistry` (`polyfills.ts`).
- Fixed `SafeERB` compilation for postfix conditionals (`<%= "active" if current %>`), prevented `<%= h(x) %>` double-escaping, and froze `SafeString` instances against mutation.
- Fixed `worker.ts` returning `null` response bodies for `204`, `205`, `304`, and `HEAD` responses instead of throwing `TypeError` on `""`.
- Hardened `Rutilus::Request` URL/query parsing (lenient handling of malformed paths and scheme-relative URLs) and `Rutilus::Response` RFC 9110 header name validation before Unicode downcasing.
- Prioritized host-bundled `$rutilus_views` in `App.new(views: "views")` so directory-configured apps work seamlessly in both native CRuby and Cloudflare Workers WASM.
- Fixed `rutilus new` `Next steps` indentation, generated `APP.itself` to silence Ruby `-w` warnings, and pinned pre-1.0 gem requirements to patch updates (`~> 0.x.0`).

## [0.2.0] - 2026-12-31

### Added
- `exe/rutilus` CLI (`Rutilus::CLI`) exposing `bundle exec rutilus dev`, `build`, `deploy`, `test`, `typecheck`, `version`, and `help` with automatic Worker project directory detection.
- Safe-by-default ERB template rendering (`Rutilus::Template` and `Context#erb`) with automatic HTML escaping for `<%= ... %>`, explicit `raw(...)` helper, layout support, and directory/hash view loading (`App.new(views: ...)`).
- Reusable `@rutilus/cloudflare` Worker factory (`createWorker({ appSource, views, extraSources, ... })`) with bundled core Ruby sources (`scripts/sync-core.mjs`) so external apps can consume the Rutilus Cloudflare runtime cleanly.
- `SECURITY.md` documenting vulnerability reporting (GitHub Security Advisories), supported versions, shared responsibility, and MIT "AS IS" liability notice.
- `Rutilus::Security.safe_path` and `Context#safe_path` helpers to prevent path traversal when mapping wildcard routes to storage keys (e.g. R2).
- `Rutilus::Middleware.secure_headers` built-in middleware for standard HTTP security headers (`X-Content-Type-Options`, `X-Frame-Options`, `Referrer-Policy`, optional `Content-Security-Policy`).
- `App#cancel`, `App#cancel_json`, and `App#active_fibers_count` to release suspended request Fibers when a host aborts an effect.
- Bounded request body reading (`RUTILUS_MAX_BODY_BYTES`, default `1 MiB` -> `413 Payload Too Large`) and per-request effect limits (`RUTILUS_MAX_EFFECTS`, default `64`) in the Cloudflare Worker host and `TestRunner`.
- Cloudflare Workers runtime powered by `cf` (`cloudflare.config.ts`), Vite 8, `@cloudflare/vite-plugin`, and `@ruby/3.4-wasm-wasi` (`2.11.2`).
- Minimal `workerd` polyfills (`FinalizationRegistry` and safe `Function` stub) and opt-in diagnostic timing headers (`RUTILUS_DEBUG=1`) in `runtime/cloudflare/src/`.
- Live Fiber effect routes (`/effect/fetch` and `/effect/parallel`) in `examples/hello/app.rb` verified on both local `cf dev` and Cloudflare Workers Free tier.
- Static landing page for `rutilus.dev` in `site/index.html`.
- Cloudflare Workers Static Assets deployment configuration in `cloudflare.config.ts` for `rutilus.dev`.
- `CHANGELOG.md` following Keep a Changelog and Conventional Commits conventions.

### Changed
- Changed the default `Rutilus::App` error handler to return a generic `500 Internal Server Error` without exposing exception messages to clients.
- Made `x-rutilus-*` diagnostic headers opt-in (`RUTILUS_DEBUG=1`) and ensured unhandled Worker host errors return a generic `500` response.
- Migrated `runtime/cloudflare/` from `wrangler.jsonc` to `cf` (`cloudflare.config.ts` + `vite.config.ts`), removing the Wrangler dependency.
- Updated examples, documentation, and unit tests to use standard web development routes (`/posts/:slug`, `/files/*path`).

### Fixed
- Handled `Interrupt` (`Ctrl+C`) cleanly in `Rutilus::CLI` and `exe/rutilus` (exiting with status `130` instead of printing a Ruby stack trace).
- Prevented CRLF and NUL header injection in `Rutilus::Response` by rejecting `\r`, `\n`, and `\0` in header names and values.
- Prevented Fiber memory leaks in the Cloudflare Worker host by cancelling suspended Fibers in a `finally` block when an effect throws or exceeds the effect budget.
- Escaped Ruby strings passed across the JS/WASM boundary using single-quoted Ruby literals (`toRubyString`) to prevent `#{...}` interpolation bugs and injection in request payloads and loaded Ruby sources.
- Defined `Rutilus::Error` in the WASM VM bootstrap alongside core modules.

## [0.1.0] - 2026-12-31

### Added
- Initial Sans-I/O Ruby web framework core (`Rutilus::App`, `Router`, `Context`, `Request`, `Response`, `Effect`).
- Fiber-based effect protocol supporting Cloudflare D1, KV, R2, `fetch`, `parallel`, and zero-copy `r2_stream` directives.
- In-memory `Rutilus::TestRunner` for fast native CRuby unit testing.
- Minimal Cloudflare Workers TypeScript host (`runtime/cloudflare/`) powered by `@ruby/3.4-wasm-wasi`.

[Unreleased]: https://github.com/betogrun/rutilus/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/betogrun/rutilus/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/betogrun/rutilus/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/betogrun/rutilus/releases/tag/v0.1.0
