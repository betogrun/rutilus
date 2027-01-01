# frozen_string_literal: true

require "rutilus"

APP = Rutilus::App.new

# Apply standard HTTP security headers by default.
APP.use(&Rutilus::Middleware.secure_headers)

# Attach request identity via onion middleware.
APP.use do |c, nxt|
  email = c.req.header("x-user-email") || "guest"
  c.set(:user, email)
  nxt.call
end

APP.get "/" do |c|
  c.json({
    framework: "Rutilus",
    version: Rutilus::VERSION,
    ruby_version: RUBY_VERSION,
    user: c.get(:user)
  })
end

# Exercises safe-by-default ERB rendering (HTML-escaped automatically).
APP.get "/hello/:name" do |c|
  c.erb(
    inline: "<h1>Hello, <%= name %>!</h1><p>Ruby <%= ruby_version %></p>",
    locals: { name: c.req.param(:name), ruby_version: RUBY_VERSION }
  )
end

# Exercises Fiber.yield + resume across the JS/WASM boundary with a real HTTP fetch effect.
APP.get "/effect/fetch" do |c|
  upstream = c.fetch("https://rutilus.dev/", method: "HEAD")
  c.json({
    effect: "fetch",
    upstream_status: upstream["status"],
    ruby_version: RUBY_VERSION
  })
end

# Exercises Effect.parallel (JS Promise.all) resuming a single Ruby Fiber.
APP.get "/effect/parallel" do |c|
  results = c.parallel({
    home: Rutilus::Effect.fetch(url: "https://rutilus.dev/", method: "HEAD"),
    missing: Rutilus::Effect.fetch(url: "https://rutilus.dev/nonexistent-check", method: "HEAD")
  })
  c.json({
    effect: "parallel",
    home_status: results["home"]["status"],
    missing_status: results["missing"]["status"]
  })
end

APP.get "/posts/:slug" do |c|
  post = c.d1_first(:DB, "SELECT * FROM posts WHERE slug = ?", [c.req.param(:slug)])
  next c.not_found("Post not found") unless post

  c.json(post)
end

APP.get "/files/*path" do |c|
  path = c.req.param(:path)
  path = "index.html" if path.empty?
  key = c.safe_path("public", path)
  next c.not_found unless key

  # Zero-copy stream directly from the R2 binding in the Worker host.
  c.r2_stream(:ASSETS, key)
end

APP
