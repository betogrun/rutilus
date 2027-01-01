<p align="center">
  <a href="https://rutilus.dev">
    <img src="docs/assets/rutilus-mark.svg" alt="Rutilus" width="76" height="76" />
  </a>
</p>

<h1 align="center">Rutilus</h1>

<p align="center">
  <strong>Ruby logic. Native edge I/O.</strong><br />
  <em>From Latin <strong>rutilus</strong> — glowing red, fiery red.</em>
</p>

<p align="center">
  <a href="https://rutilus.dev">Website</a> &middot;
  <a href="https://rubygems.org/gems/rutilus">RubyGems</a> &middot;
  <a href="CHANGELOG.md">Changelog</a> &middot;
  <a href="SECURITY.md">Security</a>
</p>

**Rutilus** is a lightweight, Hono-inspired Ruby web framework built on a **Sans-I/O Fiber effect architecture** for **Cloudflare Workers** (via `ruby.wasm`).

## Why Sans-I/O + Fibers?

Instead of coupling Ruby application code directly to JavaScript bridges or platform-specific I/O:

- **Your Ruby code is the brain:** routing, onion middleware, auth, validation, and rendering run as pure Ruby inside a `Fiber`.
- **I/O is yielded as pure effect descriptors:** helpers like `c.d1_first(...)`, `c.kv_get(...)`, `c.fetch(...)`, and `c.parallel(...)` pause the Fiber with `Fiber.yield(effect)`.
- **A thin host executes the I/O natively:** in production, a small TypeScript Cloudflare Worker runs `await env.DB`, `await env.KV`, `await env.ASSETS`, and `Promise.all(...)`, then resumes the Fiber.
- **Zero-copy R2 streaming:** returning `c.r2_stream(:ASSETS, key)` streams large objects directly from Cloudflare R2 to the browser without copying bytes into WASM memory.
- **Millisecond local tests:** `Rutilus::TestRunner` runs the exact same app in native CRuby with in-memory effect handlers — no Node, no WASM, no Wrangler needed.

## Quick Example

```ruby
require "rutilus"

app = Rutilus::App.new

app.use do |c, nxt|
  c.set(:user, c.req.header("x-user-email") || "guest")
  nxt.call.with_header("x-powered-by", "Rutilus")
end

app.get "/" do |c|
  c.json({ framework: "Rutilus", user: c.get(:user) })
end

app.get "/posts/:slug" do |c|
  post = c.d1_first(:DB, "SELECT * FROM posts WHERE slug = ?", [c.req.param(:slug)])
  next c.not_found("Post not found") unless post

  c.json(post)
end

app.get "/files/*path" do |c|
  path = c.req.param(:path)
  path = "index.html" if path.empty?
  c.r2_stream(:ASSETS, "public/#{path}")
end
```

## Quick Start

```bash
gem install rutilus
rutilus new my-app
cd my-app
bundle install
npm install

bundle exec rutilus test       # native CRuby unit tests (milliseconds)
bundle exec rutilus dev        # local Cloudflare workerd server (cf dev)
bundle exec rutilus build      # production bundle (cf build)
bundle exec rutilus deploy     # deploy to Cloudflare Workers (cf deploy)
bundle exec rutilus typecheck  # TypeScript check on the Worker host
```

## How the Cloudflare Runtime Works

The `rutilus` gem embeds the thin Cloudflare Workers TypeScript host (`lib/rutilus/cloudflare/`) alongside the Ruby core (`lib/rutilus/*.rb`). Whenever you run `bundle exec rutilus dev`, `build`, `deploy`, or `typecheck`, Rutilus automatically synthesizes the gitignored `.rutilus/` directory from the installed gem — zero separate npm framework package required, and zero manual TypeScript needed for standard apps.

See [`runtime/cloudflare/`](runtime/cloudflare/) for the repository's example Worker setup.

## Versioning & Changelog

This project follows [Conventional Commits](https://www.conventionalcommits.org/) and maintains a [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) in [CHANGELOG.md](CHANGELOG.md).

## Security

See [SECURITY.md](SECURITY.md) for vulnerability reporting instructions and the shared security responsibility model.

## License

MIT — see [LICENSE](LICENSE).
