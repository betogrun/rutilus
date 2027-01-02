# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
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

  def test_executable_reports_non_empty_target_without_name_error
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "existing.txt"), "keep")
      root = File.expand_path("..", __dir__)

      _out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "exe/rutilus", "new", dir, chdir: root)

      assert_equal 1, status.exitstatus
      assert_includes err, "already exists and is not empty"
      refute_includes err, "NameError"
    end
  end

  def test_new_prints_aligned_next_steps
    Dir.mktmpdir do |dir|
      out = StringIO.new
      cli = Rutilus::CLI.new(cwd: dir, stdout: out, stderr: StringIO.new)

      assert_equal 0, cli.run(["new", "my-demo"])
      assert_includes out.string, <<~STEPS
        Next steps:
          cd my-demo
          bundle install
          npm install
      STEPS

      out.reopen(+"")
      Dir.mkdir(File.join(dir, "here"))
      cli = Rutilus::CLI.new(cwd: File.join(dir, "here"), stdout: out, stderr: StringIO.new)

      assert_equal 0, cli.run(["new", "."])
      assert_includes out.string, "Next steps:\n  bundle install\n"
    end
  end

  def test_new_handles_help_and_rejects_bad_options
    Dir.mktmpdir do |dir|
      out = StringIO.new
      err = StringIO.new
      cli = Rutilus::CLI.new(cwd: dir, stdout: out, stderr: err)

      assert_equal 0, cli.run(["new", "--help"])
      assert_equal 0, cli.run(["new", "-h"])
      assert_includes out.string, "rutilus <command>"

      assert_equal 1, cli.run(["new", "--bad"])
      assert_equal 1, cli.run(["new", "app", "-x"])
      assert_equal 1, cli.run(["new", "app", "--rutilus-path"])
      assert_includes err.string, "Unknown option for 'new': --bad"
      assert_includes err.string, "Missing value for --rutilus-path"
      assert_empty Dir.children(dir)
    end
  end

  def test_new_expands_relative_rutilus_path_from_cwd
    Dir.mktmpdir do |dir|
      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: StringIO.new)

      assert_equal 0, cli.run(["new", "nested/app", "--rutilus-path", "vendor/rutilus"])

      gemfile = File.read(File.join(dir, "nested", "app", "Gemfile"))
      assert_includes gemfile, %(path: "#{File.join(dir, "vendor", "rutilus")}")
    end
  end

  def test_missing_worker_dir_override_fails_instead_of_falling_back
    previous = ENV["RUTILUS_WORKER_DIR"]
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "package.json"), "{}")
      File.write(File.join(dir, "cloudflare.config.ts"), "export default {};")
      ENV["RUTILUS_WORKER_DIR"] = "missing"

      calls = []
      err = StringIO.new
      runner = ->(*call) { calls << call }
      cli = Rutilus::CLI.new(cwd: dir, stdout: StringIO.new, stderr: err, runner: runner)

      assert_equal 1, cli.run(["deploy"])
      assert_equal 1, cli.run(["typecheck"])
      assert_includes err.string, "RUTILUS_WORKER_DIR does not exist"
      assert_includes err.string, File.join(dir, "missing")
      assert_empty calls
    end
  ensure
    ENV["RUTILUS_WORKER_DIR"] = previous
  end

  def test_run_command_maps_signal_termination_to_shell_exit_code
    cli = Rutilus::CLI.new(stdout: StringIO.new, stderr: StringIO.new)

    code = cli.send(:run_command, Dir.pwd, [RbConfig.ruby, "-e", "Process.kill(:TERM, Process.pid)"])

    assert_equal 128 + Signal.list.fetch("TERM"), code
  end

  def run_routes(dir, *args)
    out = StringIO.new
    err = StringIO.new
    code = Rutilus::CLI.new(cwd: dir, stdout: out, stderr: err).run(["routes", *args])
    [code, out.string, err.string]
  end

  def test_routes_prints_an_aligned_table
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "handlers.rb"), "ROUTE_PATH = '/posts/:id'\n")
      File.write(File.join(dir, "app.rb"), <<~APP_RB)
        require "rutilus"
        require_relative "handlers"
        app = Rutilus::App.new
        app.get("/") { "ok" }
        app.delete(ROUTE_PATH) { "ok" }
      APP_RB

      code, out, err = run_routes(dir)
      assert_equal 0, code, err
      assert_equal "METHOD  PATTERN\nGET     /\nDELETE  /posts/:id\n", out
      assert_includes run_routes(dir, "--help")[1], "routes [app.rb]"
    end
  end

  # Runs in a subprocess so the top-level APP constant does not leak into tests.
  def test_routes_loads_apps_that_require_from_the_app_root
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "app", "routes"))
      File.write(File.join(dir, "app", "routes", "greet.rb"), "CLI_GREET_PATH = '/greet'\n")
      File.write(File.join(dir, "app.rb"), <<~APP_RB)
        require "app/routes/greet"
        app = Rutilus::App.new
        app.get(CLI_GREET_PATH) { "hi" }
        app.itself
      APP_RB
      load_path = $LOAD_PATH.dup

      code, out, err = run_routes(dir)

      assert_equal 0, code, err
      assert_includes out, "/greet"
      assert_equal load_path, $LOAD_PATH
    end
  end

  def test_routes_executable_finds_the_app_constant
    Dir.mktmpdir do |dir|
      path = File.join(dir, "server.rb")
      File.write(path, "APP = Rutilus::App.new\nAPP.post('/hook') { 'ok' }\nnil\n")
      root = File.expand_path("..", __dir__)

      out, err, status = Open3.capture3(RbConfig.ruby, "-Ilib", "exe/rutilus", "routes", path, chdir: root)

      assert_equal 0, status.exitstatus, err
      assert_equal "METHOD  PATTERN\nPOST    /hook\n", out
    end
  end

  def test_routes_reports_errors
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "none.rb"), "Object.new\n")
      File.write(File.join(dir, "broken.rb"), "def (\n")
      File.write(File.join(dir, "empty.rb"), "Rutilus::App.new\n")

      {
        [] => "App file not found",
        ["none.rb"] => "No Rutilus::App found",
        ["broken.rb"] => "SyntaxError",
        ["a.rb", "b.rb"] => "Usage: rutilus routes"
      }.each do |args, message|
        code, _out, err = run_routes(dir, *args)
        assert_equal 1, code
        assert_includes err, message
      end

      assert_equal "No routes registered.\n", run_routes(dir, "empty.rb")[1]
    end
  end

  def server_cli(dir, calls, err: StringIO.new, out: StringIO.new)
    runner = lambda do |options|
      calls << options
      0
    end
    Rutilus::CLI.new(cwd: dir, stdout: out, stderr: err, server_runner: runner)
  end

  def test_server_command_defaults_and_options
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "app.rb"), "")
      File.write(File.join(dir, "other.rb"), "")
      Dir.mkdir(File.join(dir, "static"))
      calls = []
      cli = server_cli(dir, calls)

      assert_equal 0, cli.run(["server"])
      assert_equal 0, cli.run(["server", "other.rb", "-p", "4000", "-H", "0.0.0.0", "--no-reload",
                               "--public-dir", "static", "--storage-dir", "data"])

      assert_equal({ host: "127.0.0.1", port: 3000, reload: true, app_path: File.join(dir, "app.rb") }, calls[0])
      assert_equal({ host: "0.0.0.0", port: 4000, reload: false, app_path: File.join(dir, "other.rb"),
                     public_dir: File.join(dir, "static"), storage_dir: File.join(dir, "data") }, calls[1])
    end
  end

  def test_server_command_rejects_invalid_arguments
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "app.rb"), "")
      {
        ["--bogus"] => "Unknown option",
        ["--port"] => "Missing value",
        ["-p", "abc"] => "Invalid port",
        ["-p", "70000"] => "Invalid port",
        ["--public-dir", "nope"] => "Public directory not found",
        ["a.rb", "b.rb"] => "Too many arguments",
        ["missing.rb"] => "App file not found"
      }.each do |args, message|
        calls = []
        err = StringIO.new

        assert_equal 1, server_cli(dir, calls, err: err).run(["server", *args])
        assert_includes err.string, message
        assert_empty calls
      end
    end
  end

  def test_server_help
    out = StringIO.new
    cli = server_cli(Dir.pwd, [], out: out)

    assert_equal 0, cli.run(["server", "--help"])
    assert_equal 0, cli.run(["help"])
    assert_includes out.string, "Usage: rutilus server"
    assert_includes out.string, "server [app.rb]"
  end

  PRERENDER_APP = <<~APP_RB
    require "rutilus"
    app = Rutilus::App.new
    app.get("/") { |c| c.html("home") }
    app.prerender "/"
    app.itself
  APP_RB

  def run_cli(dir, *args, runner: nil)
    out = StringIO.new
    err = StringIO.new
    code = Rutilus::CLI.new(cwd: dir, stdout: out, stderr: err, runner: runner).run(args)
    [code, out.string, err.string]
  end

  def worker_project(dir, app)
    File.write(File.join(dir, "package.json"), "{}")
    File.write(File.join(dir, "cloudflare.config.ts"), "export default {};")
    File.write(File.join(dir, "app.rb"), app)
    FileUtils.mkdir_p(File.join(dir, "node_modules"))
  end

  def test_prerender_writes_pages_and_honors_out
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "app.rb"), PRERENDER_APP)

      code, out, err = run_cli(dir, "prerender")
      assert_equal 0, code, err
      assert_includes out, "/ -> public/index.html (4 bytes, 0 effects)"
      assert_match(/Prerendered 1 page in \d+ ms/, out)
      assert_equal "home", File.read(File.join(dir, "public", "index.html"))

      %w[--out -o].each_with_index do |flag, index|
        code, _out, err = run_cli(dir, "prerender", "app.rb", flag, "dist#{index}", "--allow-network", "--overwrite")
        assert_equal 0, code, err
        assert File.file?(File.join(dir, "dist#{index}", "index.html"))
      end
    end
  end

  def test_prerender_without_declarations_prunes_earlier_output
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "app.rb"), "Rutilus::App.new\n")

      code, out, = run_cli(dir, "prerender")
      assert_equal [0, "No prerender routes declared.\n"], [code, out]
      assert_equal ["app.rb"], Dir.children(dir)

      File.write(File.join(dir, "app.rb"), PRERENDER_APP)
      run_cli(dir, "prerender")
      File.write(File.join(dir, "app.rb"), "Rutilus::App.new\n")

      code, out, = run_cli(dir, "prerender")
      assert_equal 0, code
      assert_includes out, "Removed stale public/index.html"
      refute File.exist?(File.join(dir, "public", "index.html"))
    end
  end

  def test_prerender_reports_errors_and_invalid_arguments
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "missing_page.rb"), "app = Rutilus::App.new\napp.prerender '/nope'\n")
      File.write(File.join(dir, "broken.rb"), "def (\n")
      File.write(File.join(dir, "none.rb"), "Object.new\n")

      {
        ["missing_page.rb"] => "returned HTTP 404",
        ["broken.rb"] => "SyntaxError",
        ["none.rb"] => "No Rutilus::App found",
        [] => "App file not found",
        ["--bogus"] => "Unknown option",
        ["--out"] => "Missing value",
        ["-o", "--overwrite"] => "Missing value",
        ["a.rb", "b.rb"] => "Too many arguments"
      }.each do |args, message|
        code, _out, err = run_cli(dir, "prerender", *args)
        assert_equal 1, code, args.inspect
        assert_includes err, message
      end
      assert_includes run_cli(dir, "prerender", "--help")[1], "Usage: rutilus prerender"
      assert_includes run_cli(dir, "help")[1], "prerender [app.rb]"
    end
  end

  def test_build_prerenders_before_cf_and_strips_its_flags
    Dir.mktmpdir do |dir|
      worker_project(dir, PRERENDER_APP)
      calls = []
      runner = lambda do |_target, cmd|
        calls << [cmd, File.file?(File.join(dir, "public", "index.html"))]
        0
      end

      code, _out, err = run_cli(dir, "build", "--no-prerender", runner: runner)
      assert_equal 0, code, err
      code, _out, err = run_cli(dir, "build", "--allow-network", "--x", runner: runner)
      assert_equal 0, code, err

      assert_equal [[%w[npx cf build], false], [%w[npx cf build --x], true]], calls
    end
  end

  def test_build_aborts_when_prerendering_fails
    Dir.mktmpdir do |dir|
      worker_project(dir, "app = Rutilus::App.new\napp.prerender '/nope'\n")
      calls = []

      code, _out, err = run_cli(dir, "build", runner: ->(*call) { calls << call })

      assert_equal 1, code
      assert_includes err, "--no-prerender"
      assert_empty calls
    end
  end

  def test_build_does_not_evaluate_apps_without_prerender
    Dir.mktmpdir do |dir|
      worker_project(dir, "raise 'only loadable on the Worker'\n")

      code, _out, err = run_cli(dir, "build", runner: ->(*) { 0 })

      assert_equal 0, code, err
      refute Dir.exist?(File.join(dir, "public"))
    end
  end

  def test_build_does_not_evaluate_apps_that_only_mention_prerender
    Dir.mktmpdir do |dir|
      worker_project(dir, <<~APP_RB)
        raise 'only loadable on the Worker'
        # prerender
        app.get("/prerender") { |c| c.text("prerender \#{:prerender}") }
        def prerender; end
        prerender = { prerender: :prerender }
      APP_RB

      code, _out, err = run_cli(dir, "build", runner: ->(*) { 0 })

      assert_equal 0, code, err
    end
  end

  def test_build_detects_prerender_calls
    ["app.prerender '/nope'", "app\n  .prerender '/nope'", "app.\n  prerender '/nope'",
     "app&.prerender('/nope')", "app.instance_eval do\n  # pages\n  prerender '/nope'\nend",
     "app.tap { prerender '/nope' }"].each do |call|
      Dir.mktmpdir do |dir|
        worker_project(dir, "app = Rutilus::App.new\n#{call}\napp.itself\n")

        code, _out, err = run_cli(dir, "build", runner: ->(*) { 0 })

        assert_equal 1, code, call
        assert_includes err, "--no-prerender"
      end
    end
  end

  def test_out_does_not_move_the_project_state
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "app.rb"), PRERENDER_APP)

      code, _out, err = run_cli(dir, "prerender", "--out", "dist/site")

      assert_equal 0, code, err
      assert File.file?(File.join(dir, ".rutilus", "prerender-manifest.json"))
      refute Dir.exist?(File.join(dir, "dist", ".rutilus"))
    end
  end
end
