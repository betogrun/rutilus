# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Static landing page for `rutilus.dev` in `site/index.html`.
- Cloudflare Workers Static Assets deployment configuration in `cloudflare.config.ts` for `rutilus.dev`.
- `CHANGELOG.md` following Keep a Changelog and Conventional Commits conventions.

### Changed
- Updated examples, documentation, and unit tests to use standard web development routes (`/posts/:slug`, `/files/*path`).

## [0.1.0] - 2026-12-31

### Added
- Initial Sans-I/O Ruby web framework core (`Rutilus::App`, `Router`, `Context`, `Request`, `Response`, `Effect`).
- Fiber-based effect protocol supporting Cloudflare D1, KV, R2, `fetch`, `parallel`, and zero-copy `r2_stream` directives.
- In-memory `Rutilus::TestRunner` for fast native CRuby unit testing.
- Minimal Cloudflare Workers TypeScript host (`runtime/cloudflare/`) powered by `@ruby/3.4-wasm-wasi`.

[Unreleased]: https://github.com/betogrun/rutilus/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/betogrun/rutilus/releases/tag/v0.1.0
