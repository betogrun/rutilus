# frozen_string_literal: true

require "fileutils"
require "json"
require_relative "version"
require_relative "error"
require_relative "runtime_builder"

module Rutilus
  # Scaffolds a new standalone Rutilus application ready for native CRuby tests
  # and Cloudflare Workers deployment via `bundle exec rutilus`.
  class Generator
    def initialize(target_dir, app_name: nil, rutilus_path: nil, stdout: $stdout)
      @target_dir = File.expand_path(target_dir)
      raw_name = app_name || File.basename(@target_dir)
      @app_name = sanitize_worker_name(raw_name)
      @rutilus_path = rutilus_path
      @stdout = stdout
    end

    def create
      if Dir.exist?(@target_dir) && !(Dir.children(@target_dir) - [".git"]).empty?
        raise Error, "Target directory already exists and is not empty: #{@target_dir}"
      end

      FileUtils.mkdir_p(File.join(@target_dir, "views"))
      FileUtils.mkdir_p(File.join(@target_dir, "test"))

      write_file(".gitignore", gitignore_content)
      write_file(".ruby-version", "#{RUBY_VERSION}\n")
      write_file("Gemfile", gemfile_content)
      write_file("Rakefile", rakefile_content)
      write_file("package.json", package_json_content)
      write_file("cloudflare.config.ts", cloudflare_config_content)
      write_file("vite.config.ts", vite_config_content)
      write_file("tsconfig.json", tsconfig_content)
      write_file("app.rb", app_rb_content)
      write_file("views/index.html.erb", index_erb_content)
      write_file("public/robots.txt", robots_txt_content)
      write_file("test/app_test.rb", app_test_content)

      RuntimeBuilder.prepare!(@target_dir)
      @stdout.puts("  create  .rutilus/")
      @target_dir
    end

    private

    def sanitize_worker_name(name)
      cleaned = name.to_s.downcase.gsub(/[^a-z0-9-]+/, "-").gsub(/\A-+|-+\z/, "")
      cleaned.empty? ? "rutilus-app" : cleaned
    end

    def write_file(rel_path, content)
      full_path = File.join(@target_dir, rel_path)
      FileUtils.mkdir_p(File.dirname(full_path))
      File.write(full_path, content, encoding: "UTF-8")
      @stdout.puts("  create  #{rel_path}")
    end

    # Before 1.0 a minor release may break compatibility, so allow patch
    # updates only.
    def gem_requirement(version = Rutilus::VERSION)
      major, minor = version.split(".")
      major == "0" ? "~> #{major}.#{minor}.0" : "~> #{major}.#{minor}"
    end

    def gitignore_content
      <<~TXT
        .rutilus/
        .cloudflare/
        node_modules/
        dist/
        .bundle/
        vendor/bundle/
        .DS_Store
      TXT
    end

    def gemfile_content
      rutilus_line =
        if @rutilus_path
          %(gem "rutilus", path: #{@rutilus_path.dump})
        else
          %(gem "rutilus", "#{gem_requirement}")
        end

      <<~RUBY
        # frozen_string_literal: true

        source "https://rubygems.org"

        #{rutilus_line}

        group :development, :test do
          gem "minitest", "~> 5.25"
          gem "rake", "~> 13.2"
        end
      RUBY
    end

    def rakefile_content
      <<~RUBY
        # frozen_string_literal: true

        require "rake/testtask"

        Rake::TestTask.new(:test) do |t|
          t.libs << "test"
          t.test_files = FileList["test/**/*_test.rb"]
        end

        task default: :test
      RUBY
    end

    def package_json_content
      JSON.pretty_generate(
        {
          name: @app_name,
          version: "0.1.0",
          private: true,
          type: "module",
          scripts: {
            dev: "cf dev",
            build: "cf build",
            deploy: "cf deploy",
            typecheck: "tsc --noEmit"
          },
          dependencies: {
            "@ruby/3.4-wasm-wasi": "^2.11.2",
            "@ruby/wasm-wasi": "^2.11.2"
          },
          devDependencies: {
            "@cloudflare/vite-plugin": "^2.2.3",
            "@cloudflare/workers-types": "^4.20260101.0",
            cf: "^1.4.0",
            typescript: "^5.8.0",
            vite: "^8.4.6"
          }
        }
      ) + "\n"
    end

    def cloudflare_config_content
      <<~TS
        import { defineConfig } from "cf/config";

        export default defineConfig({
          worker: {
            name: #{JSON.generate(@app_name)},
            entrypoint: "./.rutilus/entry.ts",
            compatibilityDate: "2026-12-01",
            // Files in public/ are served by Workers Static Assets before the
            // Worker runs, so they never boot Ruby. A file there takes
            // precedence over a route with the same path.
            assets: {
              runWorkerFirst: false,
            },
          },
        });
      TS
    end

    def vite_config_content
      <<~TS
        import { cloudflare } from "@cloudflare/vite-plugin";
        import { defineConfig } from "vite";

        export default defineConfig({
          plugins: [cloudflare()],
        });
      TS
    end

    def tsconfig_content
      JSON.pretty_generate(
        {
          compilerOptions: {
            target: "ES2022",
            module: "ESNext",
            moduleResolution: "bundler",
            lib: ["ES2022", "WebWorker"],
            types: ["@cloudflare/workers-types"],
            strict: true,
            noEmit: true,
            skipLibCheck: true
          },
          include: [".rutilus/**/*", "src/**/*"]
        }
      ) + "\n"
    end

    def app_rb_content
      <<~RUBY
        # frozen_string_literal: true

        require "rutilus"

        views_dir = __dir__ ? File.expand_path("views", __dir__) : nil
        APP = Rutilus::App.new(views: views_dir && Dir.exist?(views_dir) ? views_dir : nil)

        APP.use(&Rutilus::Middleware.secure_headers)

        APP.get "/" do |c|
          c.erb(:index, locals: {
            app_name: #{JSON.generate(@app_name)},
            version: Rutilus::VERSION,
            ruby_version: RUBY_VERSION
          })
        end

        APP.get "/status" do |c|
          c.json({
            app: #{JSON.generate(@app_name)},
            framework: "Rutilus",
            version: Rutilus::VERSION,
            ruby_version: RUBY_VERSION,
            platform: RUBY_PLATFORM
          })
        end

        APP.itself
      RUBY
    end

    def index_erb_content
      <<~ERB
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8" />
          <meta name="viewport" content="width=device-width, initial-scale=1" />
          <title><%= app_name %> — Rutilus</title>
        </head>
        <body>
          <main>
            <h1><%= app_name %></h1>
            <p>Running on <strong>Rutilus <%= version %></strong> (Ruby <%= ruby_version %>).</p>
            <p><a href="/status">Check /status JSON</a></p>
          </main>
        </body>
        </html>
      ERB
    end

    def robots_txt_content
      <<~TXT
        User-agent: *
        Allow: /
      TXT
    end

    def app_test_content
      <<~RUBY
        # frozen_string_literal: true

        require "json"
        require "minitest/autorun"
        require_relative "../app"

        class AppTest < Minitest::Test
          def test_home_renders_erb_with_security_headers
            res = Rutilus::TestRunner.new(APP).get("/")

            assert_equal 200, res[:status]
            assert_equal "text/html; charset=utf-8", res[:headers]["content-type"]
            assert_equal "nosniff", res[:headers]["x-content-type-options"]
            assert_includes res[:body], #{JSON.generate(@app_name)}
          end

          def test_status_returns_json
            res = Rutilus::TestRunner.new(APP).get("/status")

            assert_equal 200, res[:status]
            body = JSON.parse(res[:body])
            assert_equal "Rutilus", body["framework"]
            assert_equal Rutilus::VERSION, body["version"]
          end
        end
      RUBY
    end
  end
end
