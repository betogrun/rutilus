# frozen_string_literal: true

require_relative "test_helper"

class RouterTest < Minitest::Test
  def setup
    @router = Rutilus::Router.new
  end

  def test_static_root_and_path_matching
    @router.add("GET", "/", :root)
    @router.add("GET", "/health", :health)

    root_match = @router.match("GET", "/")
    assert_equal :root, root_match.handler
    assert_equal({}, root_match.params)

    health_match = @router.match("GET", "/health")
    assert_equal :health, health_match.handler

    assert_nil @router.match("POST", "/health")
    assert_nil @router.match("GET", "/missing")
  end

  def test_named_params_capture
    @router.add("GET", "/posts/:slug/comments/:id", :comment)

    match = @router.match("GET", "/posts/hello-world/comments/42")
    refute_nil match
    assert_equal :comment, match.handler
    assert_equal({ "slug" => "hello-world", "id" => "42" }, match.params)
  end

  def test_trailing_wildcard_capture
    @router.add("GET", "/files/:bucket/*path", :asset)

    nested = @router.match("GET", "/files/public/assets/app.css")
    refute_nil nested
    assert_equal({ "bucket" => "public", "path" => "assets/app.css" }, nested.params)

    empty_tail = @router.match("GET", "/files/public/")
    refute_nil empty_tail
    assert_equal({ "bucket" => "public", "path" => "" }, empty_tail.params)

    no_slash = @router.match("GET", "/files/public")
    refute_nil no_slash
    assert_equal({ "bucket" => "public", "path" => "" }, no_slash.params)
  end

  def test_all_method_matches_any_http_verb
    @router.add("ALL", "/ping", :ping)

    assert_equal :ping, @router.match("GET", "/ping").handler
    assert_equal :ping, @router.match("POST", "/ping").handler
    assert_equal :ping, @router.match("DELETE", "/ping").handler
  end

  def test_wildcard_in_middle_raises_argument_error
    assert_raises(ArgumentError) do
      @router.add("GET", "/files/*path/meta", :invalid)
    end
  end

  def test_head_falls_back_to_get_but_prefers_explicit_head_route
    @router.add("GET", "/page", :get_page)
    @router.add("GET", "/both", :get_both)
    @router.add("HEAD", "/both", :head_both)
    @router.add("POST", "/form", :post_form)
    @router.add("ALL", "/*rest", :catch_all)

    assert_equal :head_both, @router.match("HEAD", "/both").handler
    assert_equal :get_page, @router.match("head", "/page").handler
    assert_equal :catch_all, @router.match("HEAD", "/form").handler
    assert_equal :get_both, @router.match("GET", "/both").handler
  end

  def test_params_are_percent_decoded_and_plus_is_preserved
    @router.add("GET", "/posts/:slug", :post)

    slug = ->(path) { @router.match("GET", path).params["slug"] }
    assert_equal "hello world", slug.call("/posts/hello%20world")
    assert_equal "c++ a", slug.call("/posts/c++%20a")
    assert_equal "100%", slug.call("/posts/100%")
    assert_equal "%zz%4", slug.call("/posts/%zz%4")
    assert_equal "\uFFFD", slug.call("/posts/%ff")
    assert_equal "a/b", slug.call("/posts/a%2Fb")
    assert_equal "%41", slug.call("/posts/%2541")
    assert_equal "é", slug.call("/posts/%C3%A9")
  end

  def test_wildcard_is_percent_decoded
    @router.add("GET", "/files/*path", :file)

    path = ->(target) { @router.match("GET", target).params["path"] }
    assert_equal "a b/c+d", path.call("/files/a%20b/c+d")
    assert_equal "../secret", path.call("/files/%2e%2e/secret")
    assert_equal "a/b", path.call("/files/a%2Fb")
    assert_nil Rutilus::Security.safe_path("public", path.call("/files/%2e%2e/secret"))
    assert_equal "public/50%.txt", Rutilus::Security.safe_path("public", path.call("/files/50%25.txt"))
    assert_equal "public/name%41", Rutilus::Security.safe_path("public", path.call("/files/name%2541"))
    assert_equal "public/%2e%2e/secret", Rutilus::Security.safe_path("public", path.call("/files/%252e%252e/secret"))
  end

  def test_allowed_methods_are_unique_and_ordered
    %w[DELETE PURGE POST GET POST].each { |verb| @router.add(verb, "/items/:id", verb) }

    assert_equal %w[GET HEAD POST DELETE PURGE], @router.allowed_methods("/items/1")
    assert_equal [], @router.allowed_methods("/missing")
  end

  def test_allowed_methods_with_an_all_route
    @router.add("ALL", "/any", :any)

    assert_equal %w[GET HEAD POST PUT PATCH DELETE OPTIONS], @router.allowed_methods("/any")
  end

  def test_scope_matching
    scope = Rutilus::Router::Scope.new("/admin/*")
    ["/admin", "/admin/", "/admin/users", "/%61dmin/x", "//admin/x", "/admin%2Fx", "/admin/%0A"].each do |path|
      assert scope.match?(path), "expected #{path.inspect} to match"
    end
    ["/", "/administrator", "/public/admin", "/%2561dmin"].each do |path|
      refute scope.match?(path), "expected #{path.inspect} not to match"
    end

    user = Rutilus::Router::Scope.new("/users/:id")
    assert user.match?("/users/42")
    assert user.match?("/users/a%2Fb")
    refute user.match?("/users/42/posts")

    # Encoded syntax characters in a scope stay literal instead of becoming
    # wildcard or parameter markers.
    star_scope = Rutilus::Router::Scope.new("/%2A")
    assert star_scope.match?("/%2A")
    assert star_scope.match?("/*")
    refute star_scope.match?("/outside")

    colon_scope = Rutilus::Router::Scope.new("/%3A")
    assert colon_scope.match?("/%3A")
    assert colon_scope.match?("/:")
    refute colon_scope.match?("/anything")
  end
end
