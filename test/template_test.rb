# frozen_string_literal: true

require "fileutils"
require "tmpdir"
require_relative "test_helper"

class TemplateTest < Minitest::Test
  def test_auto_escapes_html_by_default
    rendered = Rutilus::Template.render(
      "<h1><%= title %></h1><p><%= subtitle %></p>",
      locals: { title: "<script>alert(1)</script>", subtitle: 'a & "b" \'c\'' }
    )

    assert_equal(
      "<h1>&lt;script&gt;alert(1)&lt;/script&gt;</h1><p>a &amp; &quot;b&quot; &#39;c&#39;</p>",
      rendered
    )
  end

  def test_raw_helper_allows_trusted_html
    rendered = Rutilus::Template.render(
      "<div><%= raw(badge) %> <%= label %></div>",
      locals: { badge: "<strong>v0.2</strong>", label: "<unsafe>" }
    )

    assert_equal "<div><strong>v0.2</strong> &lt;unsafe&gt;</div>", rendered
  end

  def test_context_erb_with_registered_views_and_layout
    app = Rutilus::App.new(
      views: {
        "layouts/app.html.erb" => "<!doctype html><title><%= title %></title><main><%= yield %></main>",
        "home.html.erb" => "<h1><%= heading %></h1>"
      }
    )

    app.get("/") do |c|
      c.erb(:home, locals: { title: "Rutilus", heading: "Hello <Edge>" }, layout: :"layouts/app")
    end

    runner = Rutilus::TestRunner.new(app)
    res = runner.get("/")

    assert_equal 200, res[:status]
    assert_equal "text/html; charset=utf-8", res[:headers]["content-type"]
    assert_equal(
      "<!doctype html><title>Rutilus</title><main><h1>Hello &lt;Edge&gt;</h1></main>",
      res[:body]
    )
  end

  def test_inline_erb_rendering_and_missing_symbol_view
    app = Rutilus::App.new
    app.get("/inline") { |c| c.erb(inline: "<p><%= msg %></p>", locals: { msg: "ok & safe" }) }
    app.get("/missing") { |c| c.erb(:does_not_exist) }
    app.on_error { |err, c| c.text(err.message, status: 500) }

    runner = Rutilus::TestRunner.new(app)

    ok = runner.get("/inline")
    assert_equal 200, ok[:status]
    assert_equal "<p>ok &amp; safe</p>", ok[:body]

    missing = runner.get("/missing")
    assert_equal 500, missing[:status]
    assert_includes missing[:body], "Template not found: :does_not_exist"
  end

  def test_load_dir_loads_nested_erb_templates
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "index.html.erb"), "<p><%= name %></p>")
      FileUtils.mkdir_p(File.join(dir, "layouts"))
      File.write(File.join(dir, "layouts", "main.html.erb"), "<body><%= yield %></body>")

      app = Rutilus::App.new(views: dir)
      app.get("/") { |c| c.erb(:index, locals: { name: "Rutilus" }, layout: :"layouts/main") }

      res = Rutilus::TestRunner.new(app).get("/")
      assert_equal 200, res[:status]
      assert_equal "<body><p>Rutilus</p></body>", res[:body]
    end
  end

  def test_postfix_conditionals_in_output_tags
    template = '<a class="<%= "active" if current %>"></a>'

    assert_equal '<a class="active"></a>', Rutilus::Template.render(template, locals: { current: true })
    assert_equal '<a class=""></a>', Rutilus::Template.render(template, locals: { current: false })
  end

  def test_h_helper_does_not_double_escape
    rendered = Rutilus::Template.render("<%= h(name) %>|<%= h(nil) %>", locals: { name: "<b> & co" })
    assert_equal "&lt;b&gt; &amp; co|", rendered
  end

  def test_safe_strings_are_frozen
    mutable = Rutilus::Template::SafeString.new("<i>")
    safe_strings = [
      Rutilus::Template.raw("<b>"),
      Rutilus::Template.raw(mutable),
      Rutilus::Template.escape("<b>"),
      Rutilus::Template.escape(mutable),
      Rutilus::Template.escape(nil)
    ]

    safe_strings.each do |safe|
      assert_instance_of Rutilus::Template::SafeString, safe
      assert_raises(FrozenError) { safe << "<script>" }
    end
    assert_equal "<i>", Rutilus::Template.raw(mutable)
  end

  def partial_app(views)
    app = Rutilus::App.new(views: views)
    app.get("/") { |c| c.erb(:page, locals: { title: "<x> & y" }) }
    app.on_error { |err, c| c.text(err.message, status: 500) }
    Rutilus::TestRunner.new(app).get("/")
  end

  def test_partials_escape_values_without_double_escaping_markup
    res = partial_app(
      "page" => "<%= partial(:nav, locals: { title: title }) %><%= partial('shared/foot') %>",
      "_nav.html.erb" => "<nav><%= title %></nav>",
      "shared/_foot.html.erb" => "<footer><%= partial(:mark) %></footer>",
      "mark" => "<i>ok</i>"
    )

    assert_equal 200, res[:status]
    assert_equal "<nav>&lt;x&gt; &amp; y</nav><footer><i>ok</i></footer>", res[:body]
  end

  def test_partial_prefers_the_exact_name
    res = partial_app("page" => "<%= partial(:nav) %>", "nav" => "exact", "_nav" => "underscored")

    assert_equal "exact", res[:body]
  end

  def test_missing_partial_raises_a_clear_error
    res = partial_app("page" => "<%= partial('shared/none') %>")

    assert_equal 500, res[:status]
    assert_equal 'Partial not found: "shared/none"', res[:body]
  end

  def test_partial_requires_a_context
    assert_raises(Rutilus::Error) { Rutilus::Template.render("<%= partial(:nav) %>") }
  end

  # Record every SafeERB construction made while the block runs.
  def compiled_sources
    sources = []
    Rutilus::Template::SafeERB.define_singleton_method(:new) do |source, **options|
      sources << source
      super(source, **options)
    end
    begin
      yield
    ensure
      Rutilus::Template::SafeERB.singleton_class.send(:remove_method, :new)
    end
    sources
  end

  def test_repeated_renders_compile_once
    Rutilus::Template.clear_cache!

    sources = compiled_sources do
      3.times { |i| assert_equal "<#{i}>", Rutilus::Template.render("<<%= i %>>", locals: { i: i }).gsub("&lt;", "<") }
    end

    assert_equal 1, sources.size
    assert_equal 1, Rutilus::Template.cache_size

    Rutilus::Template.clear_cache!
    assert_equal 0, Rutilus::Template.cache_size
  end

  def test_locals_do_not_leak_between_renders_of_a_cached_template
    template = "<%= defined?(a) ? a : '-' %>|<%= defined?(b) ? b : '-' %>"

    assert_equal "1|-", Rutilus::Template.render(template, locals: { a: 1 })
    assert_equal "-|2", Rutilus::Template.render(template, locals: { b: 2 })
    assert_equal "-|-", Rutilus::Template.render(template)
  end

  def test_instance_variables_do_not_survive_a_render
    template = "<% @count ||= 0; @count += 1 %><%= @count %>"

    2.times { assert_equal "1", Rutilus::Template.render(template) }
  end

  def test_locals_may_use_internal_looking_names
    names = %i[context _erbout _block render_with binding_for __rutilus_render__]
    names.each do |name|
      rendered = Rutilus::Template.render("[<%= #{name} %>]", locals: { name => "<#{name}>" })
      assert_equal "[&lt;#{name}&gt;]", rendered
    end
  end

  def test_cached_layout_yields_the_current_block
    layout = "<main>\n<%- if true -%>\n<%= yield %>\n<%- end -%>\n</main>"

    %w[first second].each do |body|
      rendered = Rutilus::Template.render(layout) { Rutilus::Template.raw("<b>#{body}</b>") }
      assert_equal "<main>\n<b>#{body}</b>\n</main>", rendered
    end
    assert_raises(LocalJumpError) { Rutilus::Template.render(layout) }
  end

  def test_cached_templates_keep_partials_and_helpers
    app = Rutilus::App.new(
      views: {
        "page" => "<%= partial(:item, locals: { v: v }) %>|<%= raw(v) %>|<%= h(v) %>|<%= context.class %>",
        "_item" => "<i><%= v %></i>"
      }
    )
    app.get("/") { |c| c.erb(:page, locals: { v: c.req.query_param("v") }) }
    runner = Rutilus::TestRunner.new(app)

    assert_equal "<i>&lt;a&gt;</i>|<a>|&lt;a&gt;|Rutilus::Context", runner.get("/?v=<a>")[:body]
    assert_equal "<i>&lt;b&gt;</i>|<b>|&lt;b&gt;|Rutilus::Context", runner.get("/?v=<b>")[:body]
  end

  def test_syntax_errors_are_not_cached
    Rutilus::Template.clear_cache!

    2.times { assert_raises(SyntaxError) { Rutilus::Template.render("<% if %>") } }
    assert_equal 0, Rutilus::Template.cache_size
  end

  def test_return_in_a_template_raises
    assert_raises(LocalJumpError) { Rutilus::Template.render("a<% return %>b") }
  end

  def test_explicit_return_of_any_value_raises
    [
      '<% return "early" %>',
      '<% return "<b>raw</b>" %>',
      "<% return %>",
      "<% return [1, 2] %>",
      '<% [1].each { return "early" } %>'
    ].each do |template|
      2.times { assert_raises(LocalJumpError, template) { Rutilus::Template.render(template) } }
    end
  end

  def test_once_interpolated_regexps_do_not_leak_between_renders
    [
      '<%= /#{name}/o.source %>',
      '<%= %r{#{name}}io.source %>',
      '<% [1].each do %><%= /#{name}/o.source %><% end %>'
    ].each do |template|
      %w[first second].each do |name|
        assert_equal name, Rutilus::Template.render(template, locals: { name: name }), template
      end
    end
  end

  def test_only_templates_with_once_only_state_skip_the_cache
    Rutilus::Template.clear_cache!

    Rutilus::Template.render('<%= /#{name}/o.source %>', locals: { name: "a" })
    assert_equal 0, Rutilus::Template.cache_size

    Rutilus::Template.render('<option></option><%= /#{name}/.source %>', locals: { name: "a" })
    assert_equal 1, Rutilus::Template.cache_size
  end

  def test_backtraces_report_the_template_line
    error = assert_raises(RuntimeError) { Rutilus::Template.render("one\n<% raise 'boom' %>") }

    assert(error.backtrace.any? { |line| line.start_with?("(erb):2:") }, error.backtrace.first(3).join("\n"))
  end

  def test_mutating_the_source_does_not_corrupt_the_cache
    source = +"before"
    assert_equal "before", Rutilus::Template.render(source)

    source.replace("after")
    assert_equal "after", Rutilus::Template.render(source)
    assert_equal "before", Rutilus::Template.render("before")
  end

  def test_source_encoding_is_part_of_the_cache_key
    assert_equal Encoding::BINARY, Rutilus::Template.render("same".b).encoding
    assert_equal Encoding::UTF_8, Rutilus::Template.render("same").encoding
  end

  def test_cache_is_bounded_and_evicts_the_least_recently_used
    Rutilus::Template.clear_cache!
    max = Rutilus::Template::DEFAULT_MAX_CACHE_SIZE

    sources = compiled_sources do
      Rutilus::Template.render("hot")
      (max + 10).times do |i|
        assert_equal "t#{i}", Rutilus::Template.render("t#{i}")
        assert_equal "hot", Rutilus::Template.render("hot")
      end
      assert_equal "t0", Rutilus::Template.render("t0")
    end

    assert_equal max, Rutilus::Template.cache_size
    assert_equal 1, sources.count("hot")
    assert_equal 2, sources.count("t0")
  ensure
    Rutilus::Template.clear_cache!
  end

  def test_concurrent_rendering
    Rutilus::Template.clear_cache!
    templates = Array.new(20) { |i| "#{i}:<%= value %>" }

    threads = Array.new(8) do |t|
      Thread.new do
        200.times.map do |n|
          i = (t + n) % templates.size
          Rutilus::Template.render(templates[i], locals: { value: "#{t}-#{n}" }) == "#{i}:#{t}-#{n}"
        end.all?
      end
    end

    assert threads.map(&:value).all?
    assert_equal templates.size, Rutilus::Template.cache_size
  end
end
