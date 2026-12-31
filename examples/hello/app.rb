# frozen_string_literal: true

require "rutilus"

APP = Rutilus::App.new

# Read authenticated user identity forwarded by Cloudflare Access.
APP.use do |c, nxt|
  email = c.req.header("cf-access-authenticated-user-email") || "local-dev"
  c.set(:user, email)
  nxt.call.with_header("x-framework", "Rutilus/#{Rutilus::VERSION}")
end

APP.get "/" do |c|
  c.json({
    framework: "Rutilus",
    version: Rutilus::VERSION,
    ruby_version: RUBY_VERSION,
    user: c.get(:user)
  })
end

APP.get "/games/:slug/health/*path" do |c|
  slug = c.req.param(:slug)
  path = c.req.param(:path)
  path = "index.html" if path.empty?

  # Zero-copy stream directly from the R2 binding in the Worker host.
  c.r2_stream(:ARTIFACTS, "games/#{slug}/health/#{path}")
end

APP
