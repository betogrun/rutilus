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
    assert_includes out.string, "bundle exec rutilus <command>"
  end

  def test_unknown_command_returns_error
    out = StringIO.new
    err = StringIO.new
    cli = Rutilus::CLI.new(stdout: out, stderr: err)

    assert_equal 1, cli.run(["nope"])
    assert_includes err.string, "Unknown command: nope"
  end

  def test_standalone_worker_project_detection_and_arg_forwarding
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package.json"), JSON.generate({ name: "my-app", scripts: {} }))
      File.write(File.join(dir, "cloudflare.config.ts"), "export default {};")
      FileUtils.mkdir_p(File.join(dir, "node_modules"))

      calls = []
      runner = lambda do |target_dir, cmd|
        calls << [target_dir, cmd]
        0
      end

      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: StringIO.new, runner: runner)
      assert_equal 0, cli.run(["dev", "--port", "8789"])
      assert_equal [[dir, ["npx", "cf", "dev", "--port", "8789"]]], calls
    end
  end

  def test_nested_runtime_dir_runs_sync_core_before_cf
    Dir.mktmpdir do |dir|
      nested = File.join(dir, "runtime", "cloudflare")
      FileUtils.mkdir_p(File.join(nested, "node_modules"))
      File.write(
        File.join(nested, "package.json"),
        JSON.generate({ name: "@rutilus/cloudflare", scripts: { "sync-core" => "node scripts/sync-core.mjs" } })
      )
      File.write(File.join(nested, "cloudflare.config.ts"), "export default {};")

      calls = []
      runner = lambda do |target_dir, cmd|
        calls << [target_dir, cmd]
        0
      end

      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: StringIO.new, runner: runner)
      assert_equal 0, cli.run(["build"])
      assert_equal(
        [
          [nested, ["npm", "run", "sync-core"]],
          [nested, ["npx", "cf", "build"]]
        ],
        calls
      )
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
end
