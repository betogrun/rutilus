# frozen_string_literal: true

require_relative "lib/rutilus/version"

Gem::Specification.new do |spec|
  spec.name = "rutilus"
  spec.version = Rutilus::VERSION
  spec.authors = ["Alberto Rocha"]
  spec.email = ["betogrun@gmail.com"]

  spec.summary = "A lightweight Sans-I/O Ruby web framework for Cloudflare Workers (ruby.wasm)."
  spec.description = <<~DESC
    Rutilus is a lightweight, Hono-inspired Ruby web framework built on a Sans-I/O
    Fiber effect architecture for Cloudflare Workers via ruby.wasm. Routes,
    middleware, and business logic stay pure Ruby and test locally in milliseconds,
    while a thin edge host executes Cloudflare bindings (R2, D1, KV, fetch) natively.
  DESC
  spec.homepage = "https://rutilus.dev"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3.0"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/betogrun/rutilus"
  spec.metadata["changelog_uri"] = "https://github.com/betogrun/rutilus/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.glob("{exe,lib}/**/*") + %w[CHANGELOG.md LICENSE README.md SECURITY.md]
  spec.bindir = "exe"
  spec.executables = ["rutilus"]
  spec.require_paths = ["lib"]

  spec.add_development_dependency "minitest", "~> 5.25"
  spec.add_development_dependency "rake", "~> 13.2"
end
