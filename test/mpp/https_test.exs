defmodule MPP.HTTPSTest do
  use ExUnit.Case, async: true

  alias MPP.HTTPS

  # Host lists: refs/mpp-rs/src/https.rs `loopback_hosts`, plus the spellings
  # refs/mppx/src/internal/https.ts `isLoopback` rules out after URL parsing.
  describe "loopback_host?/1" do
    test "true for localhost, 127.0.0.0/8 and the IPv6 loopback address" do
      for host <- [
            "localhost",
            "LOCALHOST",
            "LocalHost:8080",
            "127.0.0.1",
            "127.1.2.3:443",
            "127.255.255.255",
            "::1",
            "[::1]",
            "[::1]:8080",
            "[0:0:0:0:0:0:0:1]:8080",
            "[0::1]",
            "localhost:0",
            "localhost:65535",
            "[::1]:443"
          ] do
        assert HTTPS.loopback_host?(host), host
      end
    end

    test "false for anything else" do
      for host <- [
            "example.com",
            "10.0.0.1",
            "128.0.0.1",
            "126.255.255.255",
            "127.0.0.1.example.com",
            "localhost.example.com",
            "app.localhost",
            "localhost.",
            "127.0.0.1.",
            "127.1",
            "0127.0.0.1",
            "127.0.0.01",
            "2130706433",
            "::ffff:127.0.0.1",
            "[::ffff:127.0.0.1]",
            "::1%lo",
            "[::2]",
            "[::1",
            "0.0.0.0",
            "::",
            "",
            <<255, 254>>
          ] do
        refute HTTPS.loopback_host?(host), inspect(host)
      end
    end

    test "false when the host is not wholly a loopback host with an optional port" do
      for host <- [
            # text after the closing bracket
            "[::1]evil.com",
            "[::1].evil.com",
            "[::1]@evil.com",
            "[::1]:8080evil.com",
            "[::1]]",
            "[::1]:",
            "[::1]:abc",
            "[::1]:-1",
            "[::1]:65536",
            "[::1]:8080:1",
            # brackets hold an IPv6 literal only
            "[localhost]",
            "[LOCALHOST]:80",
            "[127.0.0.1]",
            "[127.0.0.1]:80",
            "[]",
            "[[::1]]",
            # ports are digits up to 65535
            "127.0.0.1:abc",
            "127.0.0.1:",
            "127.0.0.1:80a",
            "127.0.0.1: 80",
            "127.0.0.1:+80",
            "localhost:99999",
            "localhost:65536",
            "localhost:123456",
            "localhost:evil.com",
            "localhost:",
            "localhost:８０",
            ":80",
            # an unbracketed IPv6 address takes no port, and nothing else does either
            "::1:80x",
            "localhost:80:80",
            "127.0.0.1:80:80",
            # surrounding text
            " localhost",
            "localhost ",
            "localhost\n",
            "localhost/",
            "localhost@evil.com",
            "localhost#evil.com"
          ] do
        refute HTTPS.loopback_host?(host), inspect(host)
      end
    end

    test "false for a host that is not a string" do
      refute HTTPS.loopback_host?(nil)
      refute HTTPS.loopback_host?(:localhost)
    end
  end

  # refs/mpp-rs/src/https.rs `requests_over_https_or_loopback_are_allowed`,
  # `forwarded_proto_decides_when_present`.
  describe "secure_request?/3" do
    test "without X-Forwarded-Proto, an https scheme or a loopback host passes" do
      assert HTTPS.secure_request?(nil, "https", "example.com")
      assert HTTPS.secure_request?(nil, :https, "example.com")
      assert HTTPS.secure_request?(nil, "HTTPS", "example.com")
      assert HTTPS.secure_request?(nil, nil, "127.0.0.1:8080")
      assert HTTPS.secure_request?(nil, :http, "localhost")
      refute HTTPS.secure_request?(nil, "http", "10.0.0.1:80")
      refute HTTPS.secure_request?(nil, :http, "example.com")
      refute HTTPS.secure_request?(nil, nil, "example.com")
      refute HTTPS.secure_request?(nil, nil, nil)
      refute HTTPS.secure_request?(nil, :http, "[::1]evil.com")
      refute HTTPS.secure_request?(nil, :http, "[localhost]")
      refute HTTPS.secure_request?(nil, :http, "127.0.0.1:abc")
      refute HTTPS.secure_request?(nil, :http, "localhost:99999")
    end

    test "the first X-Forwarded-Proto value alone decides when the header is present" do
      assert HTTPS.secure_request?("https", nil, "10.0.0.1")
      assert HTTPS.secure_request?(" HTTPS , http", nil, nil)
      assert HTTPS.secure_request?("Https", :http, "example.com")
      refute HTTPS.secure_request?("http, https", "https", nil)
      refute HTTPS.secure_request?("http", nil, "localhost")
      refute HTTPS.secure_request?("", :https, "localhost")
      refute HTTPS.secure_request?(",https", :https, "localhost")
      refute HTTPS.secure_request?("https2", :https, "localhost")
    end
  end

  describe "allows_request?/1" do
    test "reads scheme, host and the first X-Forwarded-Proto header of a conn" do
      plain = Plug.Test.conn(:get, "http://api.example.com/paid")
      refute HTTPS.allows_request?(plain)
      assert HTTPS.allows_request?(Plug.Test.conn(:get, "https://api.example.com/paid"))
      assert HTTPS.allows_request?(Plug.Test.conn(:get, "http://127.0.0.1:4000/paid"))
      assert HTTPS.allows_request?(Plug.Conn.put_req_header(plain, "x-forwarded-proto", "https"))

      two_lines = %{plain | req_headers: [{"x-forwarded-proto", "http"}, {"x-forwarded-proto", "https"}]}
      refute HTTPS.allows_request?(two_lines)
    end
  end

  # refs/mpp-rs/src/https.rs `plain_urls_are_refused_unless_loopback`,
  # `proxied_loopback_http_is_refused`; refs/mppx/src/internal/https.test.ts.
  describe "check_url/2" do
    test "passes every scheme but http and ws" do
      assert :ok = HTTPS.check_url("https://example.com/paid")
      assert :ok = HTTPS.check_url("wss://example.com/socket")
      assert :ok = HTTPS.check_url("HTTPS://example.com")
      assert :ok = HTTPS.check_url(URI.parse("https://example.com"))
    end

    test "passes http and ws to a loopback host" do
      assert :ok = HTTPS.check_url("http://localhost:4000/paid")
      assert :ok = HTTPS.check_url("http://127.0.0.1/paid")
      assert :ok = HTTPS.check_url("ws://[::1]:4000/socket")
      assert :ok = HTTPS.check_url(URI.parse("http://[::1]/paid"))
    end

    test "refuses http and ws to any other host, naming the origin" do
      assert {:error, {:https_required, "http://example.com"}} = HTTPS.check_url("http://example.com/paid?q=1")
      assert {:error, {:https_required, "http://10.0.0.1:8080"}} = HTTPS.check_url("HTTP://10.0.0.1:8080/")
      assert {:error, {:https_required, "ws://example.com"}} = HTTPS.check_url("ws://example.com/socket")
      assert {:error, {:https_required, "http://[::2]:81"}} = HTTPS.check_url("http://[::2]:81/")
      assert {:error, {:https_required, "http://evil.example"}} = HTTPS.check_url("http://localhost@evil.example/")
      assert {:error, {:https_required, "http://localhost."}} = HTTPS.check_url("http://localhost./")
    end

    test "refuses a URL without a scheme or host, or that does not parse" do
      assert {:error, {:https_required, _}} = HTTPS.check_url("/paid")
      assert {:error, {:https_required, _}} = HTTPS.check_url("example.com/paid")
      assert {:error, {:https_required, _}} = HTTPS.check_url("http:///paid")
      assert {:error, {:https_required, _}} = HTTPS.check_url("http://exa mple.com")
      assert {:error, {:https_required, _}} = HTTPS.check_url(nil)
    end

    test "refuses a URL whose port is not within 0..65535, loopback or not" do
      for url <- [
            "http://localhost:65536",
            "http://localhost:65536/paid",
            "http://127.0.0.1:99999/",
            "http://[::1]:65536/",
            "ws://localhost:65536/socket",
            "http://localhost:-1/",
            "ws://127.0.0.1:-1",
            "https://example.com:65536/",
            "wss://example.com:70000/"
          ] do
        assert {:error, {:https_required, _origin}} = HTTPS.check_url(url), url
      end

      for port <- [65_536, 99_999, -1, "80", 80.0, :http],
          {scheme, host} <- [{"http", "localhost"}, {"ws", "127.0.0.1"}, {"http", "::1"}, {"https", "example.com"}] do
        uri = %URI{scheme: scheme, host: host, port: port}
        assert {:error, {:https_required, _origin}} = HTTPS.check_url(uri), inspect(uri)
      end
    end

    test "passes the port bounds on a loopback URL" do
      assert :ok = HTTPS.check_url("http://localhost:65535/")
      assert :ok = HTTPS.check_url("http://localhost:0/")
      assert :ok = HTTPS.check_url(%URI{scheme: "http", host: "localhost", port: 65_535})
      assert :ok = HTTPS.check_url(%URI{scheme: "ws", host: "::1", port: nil})
    end

    test "refuses plain http to loopback through a proxy, but not ws or https" do
      assert {:error, {:https_required, "http://127.0.0.1"}} = HTTPS.check_url("http://127.0.0.1/", proxy: true)
      assert {:error, {:https_required, "http://localhost:4000"}} = HTTPS.check_url("http://localhost:4000", proxy: true)
      assert :ok = HTTPS.check_url("ws://127.0.0.1/", proxy: true)
      assert :ok = HTTPS.check_url("https://example.com/", proxy: true)
      assert :ok = HTTPS.check_url("http://127.0.0.1/", proxy: false)
    end
  end

  describe "refusal/0 and refusal_message/1" do
    test "the server refusal is a 400 bad-request problem" do
      error = HTTPS.refusal()
      assert error.status == 400
      assert error.type == "https://paymentauth.org/problems/bad-request"
      assert error.detail == "Payment requires HTTPS"
    end

    test "the client refusal names the origin" do
      assert HTTPS.refusal_message({:https_required, "http://example.com"}) ==
               "refusing to send a payment credential to http://example.com: HTTPS is required"
    end
  end

  describe "validate_option!/2" do
    test "accepts a boolean and raises on anything else" do
      assert HTTPS.validate_option!(true, "X") == true
      assert HTTPS.validate_option!(false, "X") == false

      assert_raise ArgumentError, ~r/X :require_https must be a boolean/, fn ->
        apply(HTTPS, :validate_option!, ["1", "X"])
      end

      assert_raise ArgumentError, ~r/:require_https/, fn -> apply(HTTPS, :validate_option!, [nil, "X"]) end
    end
  end

  test "no source file reads the MPP_REQUIRE_HTTPS environment variable" do
    for path <- Path.wildcard("lib/**/*.ex"), source = File.read!(path), source =~ "MPP_REQUIRE_HTTPS" do
      # Only the documentation of MPP.HTTPS names it, as what an application may read itself.
      assert path == "lib/mpp/https.ex"
      refute Regex.match?(~r/^(?!\s*(#|require_https: System)).*System\.(get_env|fetch_env)/m, source)
    end
  end
end
