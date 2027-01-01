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
end
