# frozen_string_literal: true

require "fileutils"
require "stringio"
require "tmpdir"
require_relative "test_helper"
require "rutilus/cli"

class CLITest < Minitest::Test
  def test_version_and_help
    out = StringIO.new
    err = StringIO.new
    cli = Rutilus::CLI.new(stdout: out, stderr: err)

    assert_equal 0, cli.run(["version"])
    assert_includes out.string, "rutilus #{Rutilus::VERSION}"
    assert_empty err.string

    out.reopen
    assert_equal 0, cli.run(["help"])
    assert_includes out.string, "rutilus <command>"
    assert_includes out.string, "new <app-name>"
  end

  def test_unknown_command_returns_error
    out = StringIO.new
    err = StringIO.new
    cli = Rutilus::CLI.new(stdout: out, stderr: err)

    assert_equal 1, cli.run(["nope"])
    assert_includes err.string, "Unknown command: nope"
  end

  def test_standalone_worker_project_prepares_runtime_and_forwards_args
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package.json"), JSON.generate({ name: "my-app", scripts: {} }))
      File.write(File.join(dir, "cloudflare.config.ts"), "export default {};")
      File.write(File.join(dir, "app.rb"), "Rutilus::App.new")
      FileUtils.mkdir_p(File.join(dir, "node_modules"))

      calls = []
      runner = lambda do |target_dir, cmd|
        calls << [target_dir, cmd]
        0
      end

      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: StringIO.new, runner: runner)
      assert_equal 0, cli.run(["dev", "--port", "8789"])
      assert_equal [[dir, ["npx", "cf", "dev", "--port", "8789"]]], calls

      assert File.file?(File.join(dir, ".rutilus", "worker.ts"))
      assert File.file?(File.join(dir, ".rutilus", "core-sources.ts"))
      assert File.file?(File.join(dir, ".rutilus", "entry.ts"))
    end
  end

  def test_nested_runtime_dir_prepares_runtime_before_cf
    Dir.mktmpdir do |dir|
      nested = File.join(dir, "runtime", "cloudflare")
      FileUtils.mkdir_p(File.join(nested, "node_modules"))
      File.write(File.join(nested, "package.json"), JSON.generate({ name: "example" }))
      File.write(File.join(nested, "cloudflare.config.ts"), "export default {};")

      calls = []
      runner = lambda do |target_dir, cmd|
        calls << [target_dir, cmd]
        0
      end

      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: StringIO.new, runner: runner)
      assert_equal 0, cli.run(["build"])
      assert_equal [[nested, ["npx", "cf", "build"]]], calls
      assert File.file?(File.join(nested, ".rutilus", "core-sources.ts"))
      refute File.file?(File.join(nested, ".rutilus", "entry.ts"))
    end
  end

  def test_missing_node_modules_reports_helpful_error
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package.json"), "{}")
      File.write(File.join(dir, "cloudflare.config.ts"), "export default {};")

      err = StringIO.new
      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: err)
      assert_equal 1, cli.run(["deploy"])
      assert_includes err.string, "Missing node_modules"
    end
  end

  def test_test_command_delegates_to_rake_test
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "Rakefile"), "")

      calls = []
      runner = lambda do |target_dir, cmd|
        calls << [target_dir, cmd]
        0
      end

      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: StringIO.new, runner: runner)
      assert_equal 0, cli.run(["test"])
      assert_equal [[dir, ["bundle", "exec", "rake", "test"]]], calls
    end
  end

  def test_run_command_handles_ctrl_c_interrupt_cleanly
    cli = Rutilus::CLI.new(stdout: StringIO.new, stderr: StringIO.new)
    cli.define_singleton_method(:system) { |*_args| raise Interrupt }

    assert_equal 130, cli.send(:run_command, Dir.pwd, ["true"])
  end

  def test_new_command_scaffolds_application
    Dir.mktmpdir do |dir|
      out = StringIO.new
      err = StringIO.new
      cli = Rutilus::CLI.new(cwd: dir, stdout: out, stderr: err)

      assert_equal 0, cli.run(["new", "my-demo"])
      assert_empty err.string
      assert_includes out.string, "Created Rutilus app"
      assert File.file?(File.join(dir, "my-demo", "app.rb"))
      assert File.file?(File.join(dir, "my-demo", ".rutilus", "entry.ts"))
    end
  end
end
