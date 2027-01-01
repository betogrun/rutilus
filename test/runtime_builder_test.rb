# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"
require "rutilus/runtime_builder"

class RuntimeBuilderTest < Minitest::Test
  def test_bundles_nested_app_files_in_sorted_order
    with_app("app/routes/greet.rb", "app/helpers/formatter.rb", "app/zeta.rb", "app/a/b/c.rb") do |root|
      entry = build_entry(root)
      expected = %w[app/a/b/c.rb app/helpers/formatter.rb app/routes/greet.rb app/zeta.rb]

      assert_equal expected, Rutilus::RuntimeBuilder.discover_app_files(root)
      assert_equal expected, entry.scan(/from "\.\.\/(app\/[^"]+)\?raw"/).flatten
      assert_equal expected, entry.scan(/^  "([^"]+)": appFile\d+,$/).flatten
      assert_includes entry, "  appFiles,\n"
    end
  end

  def test_omits_app_files_without_an_app_directory
    with_app do |root|
      entry = build_entry(root)

      assert_empty Rutilus::RuntimeBuilder.discover_app_files(root)
      refute_includes entry, "appFiles"
      assert_includes entry, %(import appSource from "../app.rb?raw";\n\nconst rawViews)
    end
  end

  def test_ignores_non_ruby_and_hidden_files
    with_app("app/notes.txt", "app/.hidden.rb", "app/.cache/x.rb", "lib/other.rb") do |root|
      assert_empty Rutilus::RuntimeBuilder.discover_app_files(root)
    end
  end

  def test_skips_symlinks_that_escape_the_app_root
    Dir.mktmpdir do |outside|
      File.write(File.join(outside, "secret.rb"), "SECRET = 1")

      with_app("app/ok.rb") do |root|
        File.symlink(File.join(outside, "secret.rb"), File.join(root, "app", "file_link.rb"))
        File.symlink(outside, File.join(root, "app", "dir_link"))

        files = nil
        _out, err = capture_io { files = Rutilus::RuntimeBuilder.discover_app_files(root) }

        assert_equal ["app/ok.rb"], files
        assert_includes err, "skipping symlink app/file_link.rb"
        assert_includes err, "skipping symlink app/dir_link"
      end
    end
  end

  def test_skips_a_symlinked_app_directory
    Dir.mktmpdir do |outside|
      File.write(File.join(outside, "secret.rb"), "SECRET = 1")

      with_app do |root|
        File.symlink(outside, File.join(root, "app"))

        files = nil
        capture_io { files = Rutilus::RuntimeBuilder.discover_app_files(root) }

        assert_empty files
      end
    end
  end

  def test_skips_file_names_that_cannot_be_imported
    with_app("app/what?.rb", "app/#1.rb", "app/ok.rb") do |root|
      files = nil
      _out, err = capture_io { files = Rutilus::RuntimeBuilder.discover_app_files(root) }

      assert_equal ["app/ok.rb"], files
      assert_includes err, "app/what?.rb"
    end
  end

  def test_public_files_are_not_embedded_in_the_runtime
    with_app("app/ok.rb", "public/hello.txt", "public/script.rb") do |root|
      build_entry(root)
      generated = Dir.glob(File.join(root, ".rutilus", "*")).map { |path| File.read(path, encoding: "UTF-8") }

      generated.each { |content| refute_includes content, "content of public/" }
      refute_includes File.read(File.join(root, ".rutilus", "entry.ts")), "public"
    end
  end

  private

  def with_app(*files)
    Dir.mktmpdir do |root|
      ["app.rb", *files].each do |relative|
        path = File.join(root, relative)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, "# content of #{relative}\n")
      end
      yield root
    end
  end

  def build_entry(root)
    out_dir = Rutilus::RuntimeBuilder.prepare!(root)
    File.read(File.join(out_dir, "entry.ts"), encoding: "UTF-8")
  end
end
