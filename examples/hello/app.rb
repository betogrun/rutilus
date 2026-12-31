# frozen_string_literal: true

require "rutilus"

APP = Rutilus::App.new

# Attach request identity and framework header via onion middleware.
APP.use do |c, nxt|
  email = c.req.header("x-user-email") || "guest"
  c.set(:user, email)
  nxt.call.with_header("x-powered-by", "Rutilus/#{Rutilus::VERSION}")
end

APP.get "/" do |c|
  c.json({
    framework: "Rutilus",
    version: Rutilus::VERSION,
    ruby_version: RUBY_VERSION,
    user: c.get(:user)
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

  # Zero-copy stream directly from the R2 binding in the Worker host.
  c.r2_stream(:ASSETS, "public/#{path}")
end

APP
