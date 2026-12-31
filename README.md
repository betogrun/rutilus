# Rutilus

> *From Latin **rutilus** — glowing red, fiery red.*

**Rutilus** is a lightweight, Hono-inspired Ruby web framework built on a **Sans-I/O Fiber effect architecture** for **Cloudflare Workers** (via `ruby.wasm`).

## Why Sans-I/O + Fibers?

Instead of coupling Ruby application code directly to JavaScript bridges or platform-specific I/O:

- **Your Ruby code is the brain:** routing, onion middleware, auth, validation, and rendering run as pure Ruby inside a `Fiber`.
- **I/O is yielded as pure effect descriptors:** helpers like `c.d1_first(...)`, `c.kv_get(...)`, `c.fetch(...)`, and `c.parallel(...)` pause the Fiber with `Fiber.yield(effect)`.
- **A thin host executes the I/O natively:** in production, a small TypeScript Cloudflare Worker runs `await env.DB`, `await env.KV`, `await env.ARTIFACTS`, and `Promise.all(...)`, then resumes the Fiber.
- **Zero-copy R2 streaming:** returning `c.r2_stream(:ARTIFACTS, key)` streams large objects directly from Cloudflare R2 to the browser without copying bytes into WASM memory.
- **Millisecond local tests:** `Rutilus::TestRunner` runs the exact same app in native CRuby with in-memory effect handlers — no Node, no WASM, no Wrangler needed.

## Quick Example

```ruby
require "rutilus"

app = Rutilus::App.new

app.use do |c, nxt|
  c.set(:user, c.req.header("cf-access-authenticated-user-email") || "guest")
  nxt.call.with_header("x-powered-by", "Rutilus")
end

app.get "/" do |c|
  c.json({ framework: "Rutilus", user: c.get(:user) })
end

app.get "/games/:slug" do |c|
  game = c.d1_first(:DB, "SELECT * FROM games WHERE slug = ?", [c.req.param(:slug)])
  c.json(game)
end

app.get "/games/:slug/health/*path" do |c|
  path = c.req.param(:path)
  path = "index.html" if path.empty?
  c.r2_stream(:ARTIFACTS, "games/#{c.req.param(:slug)}/health/#{path}")
end
```

## Local Development & Tests

```bash
bundle install
bundle exec rake test
```

## Cloudflare Workers Runtime

See [`runtime/cloudflare/`](runtime/cloudflare/) for the thin TypeScript Worker host powered by `@ruby/3.4-wasm-wasi` and Wrangler.

## License

MIT — see [LICENSE](LICENSE).
