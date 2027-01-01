# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "stringio"
require "tmpdir"
require_relative "test_helper"
require "rutilus/generator"

class GeneratorTest < Minitest::Test
  def test_generates_complete_standalone_app_and_executes_routes
    Dir.mktmpdir do |dir|
      app_dir = File.join(dir, "My_Site")
      out = StringIO.new

      Rutilus::Generator.new(app_dir, stdout: out).create

      %w[
        .gitignore
        .ruby-version
        Gemfile
        Rakefile
        package.json
        cloudflare.config.ts
        vite.config.ts
        tsconfig.json
        app.rb
        views/index.html.erb
        public/robots.txt
        test/app_test.rb
        .rutilus/core-sources.ts
        .rutilus/polyfills.ts
        .rutilus/types.d.ts
        .rutilus/worker.ts
        .rutilus/entry.ts
      ].each do |rel|
        assert File.file?(File.join(app_dir, rel)), "Expected generated file: #{rel}"
      end

      assert_equal "#{RUBY_VERSION}\n", File.read(File.join(app_dir, ".ruby-version"))

      pkg = JSON.parse(File.read(File.join(app_dir, "package.json")))
      assert_equal "my-site", pkg["name"]
      assert pkg.dig("dependencies", "@ruby/3.4-wasm-wasi")
      refute pkg.dig("dependencies", "@rutilus/cloudflare")

      cf_config = File.read(File.join(app_dir, "cloudflare.config.ts"))
      assert_includes cf_config, 'entrypoint: "./.rutilus/entry.ts"'
      assert_includes cf_config, 'name: "my-site"'
      assert_includes cf_config, "runWorkerFirst: false"

      # Static assets must never be embedded in the Worker bundle.
      refute_includes File.read(File.join(app_dir, ".rutilus", "entry.ts")), "robots.txt"

      # Load the generated app.rb in an isolated module and test its routes via TestRunner.
      sandbox = Module.new
      app = sandbox.module_eval(File.read(File.join(app_dir, "app.rb")), File.join(app_dir, "app.rb"))
      runner = Rutilus::TestRunner.new(app)

      home = runner.get("/")
      assert_equal 200, home[:status]
      assert_equal "text/html; charset=utf-8", home[:headers]["content-type"]
      assert_equal "nosniff", home[:headers]["x-content-type-options"]
      assert_includes home[:body], "my-site"

      status = runner.get("/status")
      assert_equal 200, status[:status]
      parsed = JSON.parse(status[:body])
      assert_equal "my-site", parsed["app"]
      assert_equal "Rutilus", parsed["framework"]
    end
  end

  def test_generated_app_tests_run_without_warnings
    Dir.mktmpdir do |dir|
      app_dir = File.join(dir, "quiet-app")
      Rutilus::Generator.new(app_dir, stdout: StringIO.new).create

      lib = File.expand_path("../lib", __dir__)
      out, err, status = Open3.capture3(RbConfig.ruby, "-w", "-I", lib, File.join(app_dir, "test", "app_test.rb"))

      assert status.success?, out + err
      refute_includes err, "useless use of a constant"
    end
  end

  def test_gem_requirement_allows_only_patch_updates_before_1_0
    generator = Rutilus::Generator.new("app", stdout: StringIO.new)

    assert_equal "~> 0.2.0", generator.send(:gem_requirement, "0.2.3")
    assert_equal "~> 1.4", generator.send(:gem_requirement, "1.4.2")
  end

  def test_runtime_bundles_error_right_after_version
    assert_equal %w[version.rb error.rb], Rutilus::RuntimeBuilder::CORE_FILES.first(2)
  end

  def test_refuses_to_overwrite_non_empty_directory
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "existing.txt"), "keep")

      err = assert_raises(Rutilus::Error) do
        Rutilus::Generator.new(dir, stdout: StringIO.new).create
      end
      assert_includes err.message, "already exists and is not empty"
    end
  end
end
