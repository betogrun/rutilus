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
    @router.add("GET", "/games/:slug/builds/:version", :build)

    match = @router.match("GET", "/games/mat3td/builds/0.4.2")
    refute_nil match
    assert_equal :build, match.handler
    assert_equal({ "slug" => "mat3td", "version" => "0.4.2" }, match.params)
  end

  def test_trailing_wildcard_capture
    @router.add("GET", "/games/:slug/health/*path", :health_asset)

    nested = @router.match("GET", "/games/mat3td/health/assets/index.html")
    refute_nil nested
    assert_equal({ "slug" => "mat3td", "path" => "assets/index.html" }, nested.params)

    empty_tail = @router.match("GET", "/games/mat3td/health/")
    refute_nil empty_tail
    assert_equal({ "slug" => "mat3td", "path" => "" }, empty_tail.params)

    no_slash = @router.match("GET", "/games/mat3td/health")
    refute_nil no_slash
    assert_equal({ "slug" => "mat3td", "path" => "" }, no_slash.params)
  end

  def test_all_method_matches_any_http_verb
    @router.add("ALL", "/ping", :ping)

    assert_equal :ping, @router.match("GET", "/ping").handler
    assert_equal :ping, @router.match("POST", "/ping").handler
    assert_equal :ping, @router.match("DELETE", "/ping").handler
  end

  def test_wildcard_in_middle_raises_argument_error
    assert_raises(ArgumentError) do
      @router.add("GET", "/games/*slug/health", :invalid)
    end
  end
end
