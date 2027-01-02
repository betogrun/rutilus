# frozen_string_literal: true

require "uri"
require_relative "test_helper"

class RequestTest < Minitest::Test
  def request(**data)
    Rutilus::Request.from_h(data)
  end

  def form_request(body, type = "application/x-www-form-urlencoded")
    request(method: "POST", path: "/", body: body, headers: type ? { "Content-Type" => type } : {})
  end

  def test_repeated_query_parameters
    req = request(url: "https://example.test/s?tag=a&tag=b+c&page=1&tag=%64")

    assert_equal ["a", "b c", "d"], req.queries(:tag)
    assert_equal "d", req.query_param("tag")
    assert_equal({ "tag" => "d", "page" => "1" }, req.query)
    assert_equal [], req.queries("missing")
    assert_predicate req.queries("tag"), :frozen?
    assert_predicate req.queries("missing"), :frozen?
    assert_predicate req.query, :frozen?
  end

  def test_hash_query_accepts_scalars_and_arrays
    req = request(path: "/", query: { tag: %w[a b], "page" => 2, "none" => [] })

    assert_equal %w[a b], req.queries("tag")
    assert_equal ["2"], req.queries("page")
    assert_equal({ "tag" => "b", "page" => "2" }, req.query)
    assert_equal [], req.queries("none")
  end

  def test_with_params_preserves_repeated_values
    req = request(path: "/?tag=a&tag=b").with_params(id: "1")

    assert_equal %w[a b], req.queries("tag")
    assert_equal "b", req.query_param("tag")
    assert_equal "1", req.param("id")
  end

  def test_form_parsing
    req = form_request("name=Ada+Lovelace&box=1&box=2&empty=&flag", "Application/X-WWW-Form-Urlencoded; charset=UTF-8")

    assert_equal({ "name" => "Ada Lovelace", "box" => "2", "empty" => "", "flag" => "" }, req.form)
    assert_equal "Ada Lovelace", req.form_param(:name)
    assert_equal %w[1 2], req.form_values("box")
    assert_equal [], req.form_values("missing")
    assert_nil req.form_param("missing")
    assert_predicate req.form, :frozen?
    assert_predicate req.form_values("box"), :frozen?
    assert_same req.form, req.form
  end

  def test_form_is_empty_without_a_urlencoded_body
    assert_equal({}, form_request(nil).form)
    assert_equal({}, form_request("").form)
    assert_equal({}, form_request('{"a":"b=c"}', "application/json").form)
    assert_equal({ "a" => "1" }, form_request("a=1", nil).form)
  end

  def test_form_decoding_is_lenient
    req = form_request("a=100%&b=%zz&c=%ff&&=x")
    assert_equal({ "a" => "100%", "b" => "%zz", "c" => "\uFFFD", "" => "x" }, req.form)

    assert_equal({ "q" => "\uFFFD" }, form_request("q=\xFF").form)
    assert_equal({ "q" => "é" }, form_request("q=é".b).form)
  end

  def test_cookie_parsing
    req = request(headers: { "Cookie" => 'a=1; b=two; q="quoted value"; eq=x=y; a=2; empty=' })

    assert_equal({ "a" => "1", "b" => "two", "q" => "quoted value", "eq" => "x=y", "empty" => "" }, req.cookies)
    assert_equal "1", req.cookie(:a)
    assert_nil req.cookie("missing")
    assert_predicate req.cookies, :frozen?
  end

  def test_malformed_cookies_are_ignored
    req = request(headers: { "cookie" => %(;; novalue; =orphan; lone="; ok=%zz; bad=\xFF) })

    assert_equal({ "lone" => "\"", "ok" => "%zz", "bad" => "\uFFFD" }, req.cookies)
    assert_equal({}, request.cookies)
  end

  def test_query_percent_decoding
    req = request(path: "/?u=caf%C3%A9+%e2%82%ac&plus=%2B&bad=%ZZ&pct=100%&short=%2&mixed=%%41&nul=%00&dbl=%252e&bin=%FF%C3")

    assert_equal(
      {
        "u" => "café €", "plus" => "+", "bad" => "%ZZ", "pct" => "100%", "short" => "%2",
        "mixed" => "%A", "nul" => "\0", "dbl" => "%2e", "bin" => "\uFFFD\uFFFD"
      },
      req.query
    )
  end

  # `URI.decode_www_form_component` is the reference for the dependency-free decoder.
  def test_query_decoder_matches_uri
    random = Random.new(1234)
    alphabet = ["a", "+", "%", "2", "B", "e", "F", "Z", "0", " ", "é", "\xFF", "%C3", "%A9", "%FF", "%00"]

    2_000.times do
      input = Array.new(random.rand(0..8)) { alphabet.sample(random: random) }.join
      expected = URI.decode_www_form_component(input.scrub.gsub(/%(?!\h\h)/, "%25")).scrub
      actual = Rutilus::Request.send(:decode_query_component, input)

      assert_equal expected, actual, input.inspect
    end
  end
end
