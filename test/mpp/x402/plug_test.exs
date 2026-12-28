defmodule MPP.X402.PlugTest do
  use ExUnit.Case, async: true

  alias MPP.Errors
  alias MPP.Method
  alias MPP.Methods.EVM.Authorization
  alias MPP.Plug, as: PaymentPlug
  alias MPP.Receipt
  alias MPP.Tempo.ConCacheStore
  alias MPP.Tempo.Store
  alias MPP.Test.EVMAuthorization
  alias MPP.X402
  alias MPP.X402.Exact
  alias MPP.X402.Headers

  @url "http://example.com/resource"
  @accept %{
    "scheme" => "exact",
    "network" => "eip155:84532",
    "amount" => "10000",
    "asset" => "0x036CbD53842c5426634e7929541eC2318f3dCF7e",
    "payTo" => "0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
    "maxTimeoutSeconds" => 300,
    "extra" => %{"name" => "USDC", "version" => "2"}
  }
  @extensions %{
    "mppx" => %{
      "info" => %{"method" => "GET"},
      "schema" => %{"type" => "object"}
    }
  }
  @scoped_extensions %{
    "mppx" => %{
      "info" => %{"method" => "GET", "opaque" => "eyJvcmRlciI6IjEyMyJ9"},
      "schema" => %{"type" => "object"}
    }
  }
  @config %{private_key: EVMAuthorization.private_key(), networks: [84_532]}

  defmodule MockMethod do
    @moduledoc false
    use Method

    @impl Method
    def method_name, do: "mock"

    @impl Method
    def verify(%{"proof" => "valid"}, charge) do
      {:ok, Receipt.new(method: method_name(), reference: "ref_#{charge.amount}")}
    end

    def verify(_payload, _charge) do
      {:error, Errors.new(:invalid_payload, "Missing proof")}
    end
  end

  describe "facilitator support before offering" do
    test "only exact v2 matches, and omissions preserve the native challenge" do
      parent = self()
      kind = %{"x402Version" => 2, "scheme" => "exact", "network" => "eip155:1"}

      kinds = [
        kind,
        %{kind | "network" => @accept["network"], "x402Version" => 1},
        %{kind | "network" => @accept["network"], "scheme" => "upto"}
      ]

      fetch = fn ->
        send(parent, :checked)
        {:ok, %{"kinds" => kinds}}
      end

      opts = plug_opts(parent, facilitator: Map.put(facilitator(parent), :supported, fetch))

      for _ <- 1..2 do
        conn = PaymentPlug.call(Plug.Test.conn(:get, @url), opts)
        assert conn.status == 402
        assert [_] = Plug.Conn.get_resp_header(conn, "www-authenticate")
        assert [] == Plug.Conn.get_resp_header(conn, "payment-required")
      end

      mainnet = %{@accept | "network" => "eip155:1"}
      mixed = plug_opts(parent, facilitator: Map.put(facilitator(parent), :supported, fetch), accepts: [@accept, mainnet])
      conn = PaymentPlug.call(Plug.Test.conn(:get, @url), mixed)
      assert [header] = Plug.Conn.get_resp_header(conn, "payment-required")
      assert {:ok, %{"accepts" => [^mainnet]}} = Headers.decode_payment_required(header)
      assert_received :checked
      refute_received :checked
    end

    test "runtime HTTP clients share support across request processes and nested header closures" do
      parent = self()

      Req.Test.stub(__MODULE__, fn conn ->
        send(parent, :supported_request)
        Req.Test.json(conn, %{"kinds" => []})
      end)

      request = fn ->
        creator = self()

        headers = fn ->
          send(parent, {:headers, creator})
          [supported: [authorization: "private-endpoint-token"]]
        end

        client =
          X402.Facilitator.http("https://facilitator.test", headers: headers, req_options: [plug: {Req.Test, __MODULE__}])

        opts = plug_opts(creator, facilitator: client)
        conn = PaymentPlug.call(Plug.Test.conn(:get, @url), opts)
        assert conn.status == 402
        assert [] == Plug.Conn.get_resp_header(conn, "payment-required")
        creator
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          first = Task.await(Task.async(request))
          second = Task.await(Task.async(request))
          refute first == second
          assert_received {:headers, ^first}
          refute_received {:headers, ^second}
          assert_received :supported_request
          refute_received :supported_request
        end)

      assert length(Regex.scan(~r/withholding PAYMENT-REQUIRED/, log)) == 1
      assert log =~ @accept["network"]
      refute log =~ "private-endpoint-token"
    end

    test "custom support callbacks share a cached failure without logging the reason" do
      parent = self()

      request = fn ->
        creator = self()

        config = %{
          callbacks: [
            {:fetch,
             fn ->
               send(parent, {:checked, creator})
               {:error, "private-error-detail"}
             end}
          ]
        }

        client = Map.put(facilitator(parent), :supported, fn -> config.callbacks[:fetch].() end)
        opts = plug_opts(parent, facilitator: client)
        conn = PaymentPlug.call(Plug.Test.conn(:get, @url), opts)
        assert [_] = Plug.Conn.get_resp_header(conn, "payment-required")
      end

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..2, do: Task.await(Task.async(request))
        end)

      assert_received {:checked, _}
      refute_received {:checked, _}
      assert length(Regex.scan(~r|GET /supported failed|, log)) == 1
      refute log =~ "private-error-detail"
    end

    test "HTTP checks separate credentials on the same facilitator URL" do
      for {token, kinds} <- [
            {"testnet", [%{"scheme" => "exact", "network" => @accept["network"], "x402Version" => 2}]},
            {"other", []}
          ] do
        Req.Test.expect(__MODULE__, fn conn ->
          assert conn.request_path == "/supported"
          assert Plug.Conn.get_req_header(conn, "authorization") == [token]
          Req.Test.json(conn, %{"kinds" => kinds})
        end)

        client =
          X402.Facilitator.http("https://facilitator.test",
            headers: [supported: [authorization: token]],
            req_options: [plug: {Req.Test, __MODULE__}]
          )

        opts = plug_opts(self(), facilitator: client)

        for _ <- 1..2 do
          conn = PaymentPlug.call(Plug.Test.conn(:get, @url), opts)
          assert length(Plug.Conn.get_resp_header(conn, "payment-required")) == length(kinds)
        end
      end

      Req.Test.verify!()
    end

    test "malformed responses, errors and callback exits keep offers and are cached" do
      parent = self()

      for result <- [{:ok, %{"kinds" => [nil]}}, {:error, :offline}, :exit] do
        fetch = fn ->
          send(parent, :checked)
          if result == :exit, do: exit(:offline), else: result
        end

        opts = plug_opts(parent, facilitator: Map.put(facilitator(parent), :supported, fetch))

        for _ <- 1..2 do
          conn = PaymentPlug.call(Plug.Test.conn(:get, @url), opts)
          assert [_] = Plug.Conn.get_resp_header(conn, "payment-required")
        end

        assert_received :checked
        refute_received :checked
      end
    end

    @tag timeout: 10_000
    test "a stalled callback is bounded to five seconds and shared by concurrent offers" do
      parent = self()

      fetch = fn ->
        send(parent, {:checking, self()})

        receive do
          :resume -> {:ok, %{"kinds" => []}}
        end
      end

      opts = plug_opts(parent, facilitator: Map.put(facilitator(parent), :supported, fetch))
      offer = fn -> PaymentPlug.call(Plug.Test.conn(:get, @url), opts) end
      start = System.monotonic_time(:millisecond)
      task = Task.async(offer)
      assert_receive {:checking, pid}, 1_000
      monitor = Process.monitor(pid)
      concurrent = offer.()

      for conn <- [concurrent, Task.await(task), offer.()] do
        assert [_] = Plug.Conn.get_resp_header(conn, "payment-required")
      end

      assert_in_delta System.monotonic_time(:millisecond) - start, 5_000, 750
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      refute_received {:checking, _}
    end
  end

  describe "facilitator requirements" do
    test "the facilitator receives the server-configured accept, not the client's echo" do
      opts = plug_opts(self())
      payload = signed_payload(opts)

      # A client echoing lower-cased addresses still matches (address equality),
      # but the facilitator must be handed the server's own requirements.
      echoed =
        payload
        |> put_in(["accepted", "payTo"], String.downcase(@accept["payTo"]))
        |> put_in(["accepted", "asset"], String.downcase(@accept["asset"]))

      conn = settle(opts, echoed)

      assert conn.status == 200
      assert_received {:verify, sent_payload, requirements}
      assert requirements == server_accept(opts)
      assert sent_payload["accepted"] == server_accept(opts)
      assert_received {:settle, _payload, ^requirements}
      assert %{"success" => true} = conn.assigns.x402_settlement

      assert %MPP.PaymentSuccessContext{
               transport: :x402,
               requirements: ^requirements,
               payer: nil,
               receipt: %Receipt{method: "evm"}
             } = payment = conn.assigns.mpp_payment

      assert payment.settlement == conn.assigns.x402_settlement
      assert payment.receipt.reference == payment.settlement["transaction"]
      assert payment.receipt |> Receipt.encode() |> Receipt.decode() == {:ok, payment.receipt}
      refute Map.has_key?(conn.assigns, :mpp_receipt)
      assert [_header] = Plug.Conn.get_resp_header(conn, "payment-response")
    end

    test "an altered accepted.extra is rejected before the facilitator is called" do
      opts = plug_opts(self())
      payload = signed_payload(opts)
      tampered = put_in(payload, ["accepted", "extra", "version"], "1")

      conn = settle(opts, tampered)

      assert conn.status == 402
      assert problem_detail(conn) =~ "requirements_mismatch"
      refute_received {:verify, _payload, _requirements}
      refute_received {:settle, _payload, _requirements}
    end

    test "both facilitator calls receive the advertised or echoed resource without query and fragment" do
      resource = %{"url" => @url <> "?item=1#part"}
      opts = plug_opts(self(), resource: resource)
      signed = signed_payload(opts)
      assert signed["resource"] == resource

      plain = Map.delete(signed, "extensions")
      enriched = Map.put(resource, "description", "A paid route.")

      for {payload, expected} <- [
            {signed, %{"url" => @url}},
            {Map.delete(plain, "resource"), %{"url" => @url}},
            {Map.put(plain, "resource", enriched), %{enriched | "url" => @url}}
          ] do
        assert settle(opts, payload).status == 200
        assert_received {:verify, %{"resource" => ^expected}, _}
        assert_received {:settle, %{"resource" => ^expected}, _}
      end

      changed_query = put_in(plain, ["resource", "url"], @url <> "?item=2#part")
      assert problem_detail(settle(opts, changed_query)) =~ "resource_mismatch"
      refute_received {:verify, _, _}
    end
  end

  describe "Tempo settlement recipient binding" do
    setup do
      accept =
        @accept
        |> put_in(["extra", "tempoSettlement"], "0x5555555555555555555555555555555555555555")
        |> put_in(["extra", "tempoSettlementBinding"], "nonce-v1")

      %{opts: plug_opts(self(), accepts: [accept])}
    end

    test "forwards a verified commitment and its salt with or without route binding", %{opts: opts} do
      signed = signed_payload(opts)
      %{"authorization" => %{"nonce" => nonce}, "tempoSettlementSalt" => salt} = signed["payload"]

      for payload <- [signed, Map.delete(signed, "extensions")] do
        assert settle(opts, payload).status == 200
        assert_received {:verify, %{"payload" => forwarded}, _}
        assert forwarded["tempoSettlementSalt"] == salt
        assert forwarded["authorization"]["nonce"] == nonce
        assert_received {:settle, %{"payload" => ^forwarded}, _}
      end
    end

    test "rejects a missing or mismatched salt before either facilitator call", %{opts: opts} do
      signed = signed_payload(opts)

      for payload <- [signed, Map.delete(signed, "extensions")] do
        missing = update_in(payload, ["payload"], &Map.delete(&1, "tempoSettlementSalt"))
        assert problem_detail(settle(opts, missing)) =~ "invalid_tempo_salt"

        changed = put_in(payload, ["payload", "tempoSettlementSalt"], X402.Nonce.random())
        assert problem_detail(settle(opts, changed)) =~ "nonce_mismatch"
      end

      changed_route = put_in(signed, ["extensions", "mppx", "info", "nonce"], "changed")
      assert problem_detail(settle(opts, changed_route)) =~ "nonce_mismatch"

      bad_prefix = update_in(signed, ["payload", "authorization", "nonce"], &String.upcase/1)
      assert problem_detail(settle(opts, bad_prefix)) =~ "nonce_mismatch"
      refute_received {:verify, _, _}
      refute_received {:settle, _, _}
    end
  end

  describe "route binding" do
    test "a route-bound credential settles when it echoes the advertised extensions" do
      opts = plug_opts(self(), extensions: @extensions)
      payload = signed_payload(opts)

      assert get_in(payload, ["extensions", "mppx", "info", "method"]) == "GET"
      assert is_binary(get_in(payload, ["extensions", "mppx", "info", "nonce"]))

      conn = settle(opts, payload)

      assert conn.status == 200
      assert_received {:verify, _payload, requirements}
      assert requirements == server_accept(opts)
    end

    test "a route-bound credential with tampered extension info is rejected" do
      opts = plug_opts(self(), extensions: @extensions)
      payload = signed_payload(opts)
      tampered = put_in(payload, ["extensions", "mppx", "info", "method"], "POST")

      conn = settle(opts, tampered)

      assert conn.status == 402
      assert problem_detail(conn) =~ "extension_mismatch"
      refute_received {:verify, _payload, _requirements}
    end

    test "an unscoped route accepts a plain x402 payload by default" do
      for extensions <- [nil, @extensions] do
        opts = plug_opts(self(), extensions: extensions)
        unbound = opts |> signed_payload() |> Map.delete("extensions")

        conn = settle(opts, unbound)

        assert conn.status == 200
        assert_received {:verify, _payload, _requirements}
      end
    end

    test "a scoped route rejects an unbound payload by default" do
      for scope <- [[extensions: @scoped_extensions], [digest: MPP.BodyDigest.compute("")]] do
        opts = plug_opts(self(), scope)
        unbound = opts |> signed_payload() |> Map.delete("extensions")

        conn = settle(opts, unbound)

        assert conn.status == 402
        assert problem_detail(conn) =~ "route_binding_required"
        refute_received {:verify, _payload, _requirements}
      end
    end

    test "a scoped route accepts a route-bound payload by default" do
      opts = plug_opts(self(), extensions: @scoped_extensions)
      payload = signed_payload(opts)

      assert is_binary(get_in(payload, ["extensions", "mppx", "info", "nonce"]))
      assert settle(opts, payload).status == 200
      assert_received {:verify, _payload, _requirements}
    end

    test "every mppx route scope key scopes the route" do
      for key <- ["digest", "opaque", "_mppx_scope"] do
        extensions = put_in(@extensions, ["mppx", "info", key], "value")
        opts = plug_opts(self(), extensions: extensions)
        unbound = opts |> signed_payload() |> Map.delete("extensions")

        assert problem_detail(settle(opts, unbound)) =~ "route_binding_required"
      end
    end

    test ":resource accepts an unbound payload on a scoped route only when it echoes the resource" do
      opts = plug_opts(self(), extensions: @scoped_extensions, route_binding: :resource)
      unbound = opts |> signed_payload() |> Map.delete("extensions")

      assert settle(opts, unbound).status == 200
      assert_received {:verify, _payload, _requirements}

      missing = Map.delete(unbound, "resource")
      assert problem_detail(settle(opts, missing)) =~ "resource_mismatch"

      moved = put_in(unbound, ["resource", "url"], "http://example.com/other")
      assert problem_detail(settle(opts, moved)) =~ "resource_mismatch"
      refute_received {:verify, _payload, _requirements}
    end

    test ":resource requires the mppx nonce when the challenge has a digest" do
      opts = plug_opts(self(), route_digest: MPP.BodyDigest.compute(""), route_binding: :resource)
      payload = signed_payload(opts)

      for plain <- [
            Map.delete(payload, "extensions"),
            update_in(payload, ["extensions", "mppx", "info"], &Map.delete(&1, "nonce"))
          ] do
        conn = settle(opts, plain)
        assert conn.status == 402
        assert problem_detail(conn) =~ "route_binding_required"
        refute_received {:verify, _, _}
      end

      assert settle(opts, payload).status == 200
    end

    test "explicit :required rejects unbound payloads on scoped routes and accepts them on unscoped routes" do
      scoped = plug_opts(self(), extensions: @scoped_extensions, route_binding: :required)
      unbound = scoped |> signed_payload() |> Map.delete("extensions")
      assert problem_detail(settle(scoped, unbound)) =~ "route_binding_required"
      refute_received {:verify, _payload, _requirements}

      unscoped = plug_opts(self(), extensions: @extensions, route_binding: :required)
      unbound = unscoped |> signed_payload() |> Map.delete("extensions")
      assert settle(unscoped, unbound).status == 200

      moved = put_in(unbound, ["resource", "url"], "http://example.com/other")
      assert problem_detail(settle(unscoped, moved)) =~ "resource_mismatch"
    end

    test "the route digest and opaque scope x402 and are advertised in the binding" do
      digest = MPP.BodyDigest.compute("")

      for {route, key, value} <- [
            {[route_digest: digest], "digest", digest},
            {[route_opaque: "eyJvcmRlciI6IjEyMyJ9"], "opaque", "eyJvcmRlciI6IjEyMyJ9"},
            {[digest: digest], "digest", digest},
            {[opaque: "eyJvcmRlciI6IjEyMyJ9"], "opaque", "eyJvcmRlciI6IjEyMyJ9"}
          ] do
        opts = plug_opts(self(), route)
        payload = signed_payload(opts)

        assert get_in(payload, ["extensions", "mppx", "info", key]) == value
        assert get_in(payload, ["extensions", "mppx", "info", "method"]) == "GET"
        assert is_binary(get_in(payload, ["extensions", "mppx", "info", "nonce"]))
        assert settle(opts, payload).status == 200
        assert_received {:verify, _payload, _requirements}

        unbound = Map.delete(payload, "extensions")
        assert problem_detail(settle(opts, unbound)) =~ "route_binding_required"
        refute_received {:verify, _payload, _requirements}
      end
    end

    test "the route's :scope is part of the binding" do
      premium = plug_opts(self(), route_scope: "GET /premium")
      reports = plug_opts(self(), route_scope: "GET /reports")
      payload = signed_payload(premium)

      assert get_in(payload, ["extensions", "mppx", "info", "_mppx_scope"]) == "GET /premium"
      assert settle(premium, payload).status == 200
      assert_received {:verify, _payload, _requirements}

      conn = settle(reports, payload)
      assert conn.status == 402
      assert problem_detail(conn) =~ "extension_mismatch"
      refute_received {:verify, _payload, _requirements}

      unbound = Map.delete(payload, "extensions")
      assert problem_detail(settle(premium, unbound)) =~ "route_binding_required"
      refute_received {:verify, _payload, _requirements}
    end

    test "nested x402 options keep the route scope" do
      digest = MPP.BodyDigest.compute("")
      opts = plug_opts(self(), route_digest: digest, digest: digest, extensions: @extensions)

      assert opts.x402.digest == digest
      unbound = opts |> signed_payload() |> Map.delete("extensions")
      assert problem_detail(settle(opts, unbound)) =~ "route_binding_required"

      assert_raise ArgumentError, ~r/:digest conflicts/, fn ->
        plug_opts(self(), route_digest: digest, digest: MPP.BodyDigest.compute("other"))
      end

      assert_raise ArgumentError, ~r/:opaque conflicts/, fn ->
        plug_opts(self(), route_opaque: "eyJhIjoiMSJ9", opaque: "eyJhIjoiMiJ9")
      end
    end

    test "a credential bound to one route digest does not match another" do
      first = plug_opts(self(), extensions: @extensions, route_digest: MPP.BodyDigest.compute("body-a"))
      second = plug_opts(self(), extensions: @extensions, route_digest: MPP.BodyDigest.compute("body-b"))
      payload = signed_payload(first)
      {:ok, header} = Headers.encode_payment_signature(payload)

      conn =
        :get
        |> Plug.Test.conn(@url, "body-b")
        |> Plug.Conn.put_req_header("payment-signature", header)
        |> PaymentPlug.call(second)

      assert conn.status == 402
      assert problem_detail(conn) =~ "extension_mismatch"
      refute_received {:verify, _payload, _requirements}
    end

    test "a credential bound to one route opaque does not match another" do
      first = plug_opts(self(), route_opaque: "eyJvcmRlciI6IjEifQ")
      second = plug_opts(self(), route_opaque: "eyJvcmRlciI6IjIifQ")
      payload = signed_payload(first)

      conn = settle(second, payload)

      assert conn.status == 402
      assert problem_detail(conn) =~ "extension_mismatch"
      refute_received {:verify, _payload, _requirements}
    end

    test "a route-bound credential for another resource is rejected" do
      opts = plug_opts(self(), extensions: @extensions)
      payload = signed_payload(opts)
      moved = put_in(payload, ["resource", "url"], "http://example.com/other")

      conn = settle(opts, moved)

      assert conn.status == 402
      assert problem_detail(conn) =~ "resource_mismatch"
      refute_received {:verify, _payload, _requirements}
    end
  end

  describe "replay" do
    test "a settled nonce cannot be settled twice through the plug replay store" do
      store = start_replay_store!()
      opts = plug_opts(self(), store: store)
      payload = signed_payload(opts)

      assert settle(opts, payload).status == 200
      assert_received {:settle, _payload, _requirements}

      replayed = settle(opts, payload)

      assert replayed.status == 402
      assert Jason.decode!(replayed.resp_body)["type"] == "https://paymentauth.org/problems/invalid-challenge"
      assert problem_detail(replayed) =~ "already been presented"
      refute_received {:settle, _payload, _requirements}
    end
  end

  describe "resource_check" do
    test "a missing resource leaves the signed payment usable and never calls the facilitator" do
      store = start_replay_store!()
      available = plug_opts(self(), store: store, resource_check: fn _conn -> :ok end)

      for {result, status} <- [not_found: 404, gone: 410] do
        opts = plug_opts(self(), store: store, resource_check: fn %{request_path: "/resource"} -> result end)
        payload = signed_payload(opts)
        replay_key = "mpp:x402:" <> String.downcase(payload["payload"]["authorization"]["nonce"])

        missing = settle(opts, payload)
        assert missing.halted
        assert missing.status == status

        for header <- ~w(www-authenticate payment-required payment-response) do
          assert Plug.Conn.get_resp_header(missing, header) == []
        end

        refute_received {:verify, _, _}
        refute_received {:settle, _, _}
        assert :not_found = Store.get(store, replay_key)

        assert settle(available, payload).status == 200
        assert {:ok, _timestamp} = Store.get(store, replay_key)
        assert_received {:verify, _, _}
        assert_received {:settle, _, _}
      end
    end

    test "unpaid requests and signatures bound to a different resource skip the hook" do
      opts = plug_opts(self(), resource_check: fn _conn -> flunk("unexpected resource check") end)
      payload = signed_payload(opts)
      moved = put_in(payload, ["resource", "url"], @url <> "/other")
      rejected = settle(opts, moved)

      assert rejected.status == 402
      assert problem_detail(rejected) =~ "resource_mismatch"
      refute_received {:verify, _, _}
      refute_received {:settle, _, _}
    end
  end

  test "configuration rejects invalid accepts and binding modes" do
    assert X402.Plug.configure(false) == nil

    for overrides <- [[accepts: []], [accepts: [%{}]], [route_binding: :other]] do
      assert_raise ArgumentError, fn ->
        X402.Plug.configure(Keyword.merge([facilitator: facilitator(self()), accepts: [@accept]], overrides))
      end
    end
  end

  test "verification and settlement failures stop the pipeline and retain the replay claim" do
    for {stage, response, expected} <- [
          {:verify, {:ok, %{"isValid" => false}}, "verify_failed"},
          {:verify, {:ok, %{"isValid" => false, "invalidReason" => "insufficient_funds"}}, "insufficient_funds"},
          {:settle,
           {:ok,
            %{
              "success" => false,
              "network" => "eip155:84532",
              "transaction" => "",
              "errorReason" => "invalid_transaction_state"
            }}, "invalid_transaction_state"},
          {:settle, {:ok, %{"success" => false, "network" => "eip155:84532", "transaction" => ""}}, "settle_failed"},
          {:settle, {:error, Errors.new(:verification_failed, "custom failure")}, "custom failure"}
        ] do
      opts = plug_opts(self(), store: start_replay_store!())
      payload = signed_payload(opts)
      client = Map.put(opts.x402.facilitator, stage, fn _, _ -> response end)
      opts = %{opts | x402: %{opts.x402 | facilitator: client}}
      failed = settle(opts, payload)
      assert failed.status == 402
      refute Map.has_key?(failed.assigns, :mpp_payment)
      assert problem_detail(failed) =~ expected
      assert Plug.Conn.get_resp_header(failed, "payment-response") == []
      assert problem_detail(settle(opts, payload)) =~ "already been presented"
      refute_received {:settle, _, _}
    end
  end

  test "facilitator free-text messages and malformed reason codes never reach the problem detail" do
    long = String.duplicate("r", 129)
    revert = "execution reverted: transferWithAuthorization(0xdeadbeef, sig 0xc0ffee)"

    for {stage, response, leaked, expected} <- [
          {:verify, %{"isValid" => false, "invalidMessage" => revert}, revert, "x402 verify_failed"},
          {:verify, %{"isValid" => false, "invalidMessage" => revert, "invalidReason" => "insufficient_funds"}, revert,
           "insufficient_funds"},
          {:verify, %{"isValid" => false, "invalidReason" => "bad\nreason"}, "bad\nreason", "x402 verify_failed"},
          {:verify, %{"isValid" => false, "invalidReason" => "bad\rreason"}, "bad\rreason", "x402 verify_failed"},
          {:verify, %{"isValid" => false, "invalidReason" => long}, long, "x402 verify_failed"},
          {:verify, %{"isValid" => false, "invalidReason" => ""}, nil, "x402 verify_failed"},
          {:verify, %{"isValid" => false, "invalidReason" => 42}, nil, "x402 verify_failed"},
          {:settle, %{"success" => false, "network" => "eip155:84532", "transaction" => "", "errorMessage" => revert},
           revert, "x402 settle_failed"},
          {:settle,
           %{
             "success" => false,
             "network" => "eip155:84532",
             "transaction" => "",
             "errorMessage" => revert,
             "errorReason" => "insufficient_funds"
           }, revert, "insufficient_funds"},
          {:settle,
           %{"success" => false, "network" => "eip155:84532", "transaction" => "", "errorReason" => "multi\r\nline"},
           "multi\r\nline", "x402 settle_failed"},
          {:settle, %{"success" => false, "network" => "eip155:84532", "transaction" => "", "errorReason" => long}, long,
           "x402 settle_failed"}
        ] do
      opts = plug_opts(self(), store: start_replay_store!())
      payload = signed_payload(opts)
      client = Map.put(opts.x402.facilitator, stage, fn _, _ -> {:ok, response} end)
      opts = %{opts | x402: %{opts.x402 | facilitator: client}}
      failed = settle(opts, payload)

      assert failed.status == 402
      detail = problem_detail(failed)
      assert detail == expected
      refute detail =~ "execution reverted"
      if leaked, do: refute(detail =~ leaked)
    end

    exact = String.duplicate("r", 128)
    opts = plug_opts(self(), store: start_replay_store!())

    client =
      Map.put(opts.x402.facilitator, :verify, fn _, _ -> {:ok, %{"isValid" => false, "invalidReason" => exact}} end)

    opts = %{opts | x402: %{opts.x402 | facilitator: client}}
    assert problem_detail(settle(opts, signed_payload(opts))) == exact
  end

  test "raw and typed-internal facilitator errors return the generic internal error and log the term" do
    cases =
      for stage <- [:verify, :settle],
          {response, term} <- [
            {{:error, {:transport, :facilitator_db_offline_7f3a}}, "facilitator_db_offline_7f3a"},
            {{:error, {:facilitator_http, 503, %{"trace" => "pg-replica-9c1d"}}}, "pg-replica-9c1d"},
            {{:error, "private-db-marker"}, "private-db-marker"},
            {{:error, :private_db_marker}, "private_db_marker"},
            {{:error, Errors.new(:internal_payment_error, "typed-db-marker")}, "typed-db-marker"}
          ],
          do: {stage, response, term}

    for {stage, response, term} <- cases do
      opts = plug_opts(self(), store: start_replay_store!())
      payload = signed_payload(opts)
      client = Map.put(opts.x402.facilitator, stage, fn _, _ -> response end)
      opts = %{opts | x402: %{opts.x402 | facilitator: client}}

      {failed, log} = ExUnit.CaptureLog.with_log(fn -> settle(opts, payload) end)

      assert failed.status == 500
      assert problem_detail(failed) == MPP.Methods.Shared.internal_payment_error().detail
      refute problem_detail(failed) =~ term
      assert log =~ term
      assert Plug.Conn.get_resp_header(failed, "payment-response") == []
    end
  end

  test "rejects native and altered extension nonces before verification" do
    opts = plug_opts(self())
    payload = opts |> signed_payload() |> Map.delete("extensions")
    native = Authorization.challenge_hash("x402:0", "example.com")
    assert problem_detail(settle(opts, put_in(payload, ["payload", "authorization", "nonce"], native))) =~ "native_nonce"

    bound_opts = plug_opts(self(), extensions: @extensions)
    bound = signed_payload(bound_opts)
    altered = put_in(bound, ["payload", "authorization", "nonce"], X402.Nonce.random())
    assert problem_detail(settle(bound_opts, altered)) =~ "nonce_mismatch"
    refute_received {:verify, _, _}
  end

  describe "digest binding" do
    setup do
      opts = plug_opts(self(), digest: MPP.BodyDigest.compute("expected"))
      {:ok, header} = opts |> signed_payload() |> Headers.encode_payment_signature()
      %{opts: opts, header: header}
    end

    defp digest_conn(header, method, req_headers, raw_body, protocol \\ :"HTTP/1.1") do
      conn =
        method
        |> Plug.Test.conn(@url)
        |> Plug.Test.put_http_protocol(protocol)
        |> Plug.Conn.put_req_header("payment-signature", header)

      conn = Enum.reduce(req_headers, conn, fn {k, v}, acc -> Plug.Conn.put_req_header(acc, k, v) end)
      if raw_body, do: Plug.Conn.put_private(conn, :raw_body, raw_body), else: conn
    end

    test "the payment plug reads an unread body for the digest", %{opts: opts, header: header} do
      for {body, status} <- [{"expected", 200}, {"changed!", 402}] do
        conn =
          :get
          |> Plug.Test.conn(@url, body)
          |> Plug.Conn.put_req_header("content-length", "8")
          |> Plug.Conn.put_req_header("payment-signature", header)
          |> PaymentPlug.call(opts)

        conn = if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 200, "ok")
        assert conn.status == status
        assert conn.private.raw_body == body
      end

      assert_received {:settle, _payload, _requirements}
      refute_received {:settle, _payload, _requirements}
    end

    test "a body that cannot be read complete is refused without a facilitator call", %{opts: opts, header: header} do
      conn =
        :get
        |> Plug.Test.conn(@url, "expected")
        |> Plug.Conn.put_req_header("content-length", "9")
        |> Plug.Conn.put_req_header("payment-signature", header)
        |> PaymentPlug.call(opts)

      assert conn.status == 402
      assert problem_detail(conn) =~ "body_digest_unavailable"
      refute_received {:verify, _payload, _requirements}
      # The plug goes on with the connection the read left.
      assert {:ok, "", _conn} = Plug.Conn.read_body(conn)
    end

    test "a kept body that is not the complete request is not compared", %{opts: opts, header: header} do
      conn =
        :get
        |> Plug.Test.conn(@url)
        |> Plug.Conn.put_req_header("content-length", "9")
        |> Plug.Conn.put_req_header("payment-signature", header)
        |> Plug.Conn.put_private(:raw_body, "expected")
        |> PaymentPlug.call(opts)

      assert conn.status == 402
      assert problem_detail(conn) =~ "body_digest_unavailable"
      refute_received {:verify, _payload, _requirements}
    end

    # mppx settles the credential count before either protocol
    # (refs/mppx/src/server/Mppx.ts).
    test "two Payment credentials are refused before the facilitator is called", %{opts: opts} do
      {:ok, header} = opts |> signed_payload() |> Headers.encode_payment_signature()

      conn =
        :get
        |> Plug.Test.conn(@url)
        |> Plug.Conn.put_req_header("payment-signature", header)
        |> Plug.Conn.put_req_header("authorization", "Payment a, Payment b")
        |> PaymentPlug.call(opts)

      assert conn.status == 400
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == []
      assert Plug.Conn.get_resp_header(conn, "payment-required") == []
      assert Jason.decode!(conn.resp_body)["type"] =~ "bad-request"
      refute_received {:verify, _payload, _requirements}
      refute_received {:settle, _payload, _requirements}
    end

    test "accepts the cached body the digest pins", %{opts: opts, header: header} do
      conn = digest_conn(header, :get, [{"content-length", "8"}], "expected")
      assert {:ok, _} = X402.Plug.maybe_settle(conn, opts.x402, nil)
    end

    test "a bodiless request verifies a static digest against empty bytes", %{opts: opts, header: header} do
      for raw_body <- [nil, ""] do
        conn = digest_conn(header, :get, [], raw_body)
        assert {:error, error} = X402.Plug.maybe_settle(conn, opts.x402, nil)
        assert error.detail =~ "body_digest_mismatch"
      end

      refute_received {:verify, _, _}

      empty = plug_opts(self(), route_digest: MPP.BodyDigest.compute(""))
      assert settle(empty, signed_payload(empty)).status == 200
    end

    # Cowboy decodes chunked bodies and drops `transfer-encoding`; only the
    # adapter's request map (`has_body`) shows that a body is present.
    test "an adapter-reported body without framing headers is never skipped", %{opts: opts, header: header} do
      for raw_body <- [nil, ""] do
        conn = digest_conn(header, :get, [], raw_body)
        {adapter, state} = conn.adapter
        conn = %{conn | adapter: {adapter, Map.put(state, :has_body, true)}}
        assert {:error, error} = X402.Plug.maybe_settle(conn, opts.x402, nil)
        expected = if raw_body, do: "body_digest_mismatch", else: "body_digest_unavailable"
        assert error.detail =~ expected
      end
    end

    test "per-request digests bind a paid retry to the advertised body" do
      body = <<255, 0, 128>>

      for route <- [[route_digest: true], [digest: true]] do
        extensions = put_in(@extensions, ["mppx", "info", "digest"], MPP.BodyDigest.compute("configured"))
        opts = plug_opts(self(), route ++ [route_binding: :resource, extensions: extensions])
        payload = signed_payload(opts, body)
        assert get_in(payload, ["extensions", "mppx", "info", "digest"]) == MPP.BodyDigest.compute(body)

        empty = signed_payload(opts)
        refute Map.has_key?(get_in(empty, ["extensions", "mppx", "info"]), "digest")

        for {credential, retry_body} <- [{payload, "changed"}, {payload, nil}, {empty, body}] do
          conn = settle(opts, credential, retry_body)
          assert conn.status == 402
          assert problem_detail(conn) =~ "extension_mismatch"
        end

        plain = Map.delete(payload, "extensions")
        assert problem_detail(settle(opts, plain, body)) =~ "route_binding_required"
        refute_received {:verify, _, _}
        assert settle(opts, payload, body).status == 200
        assert_received {:verify, _, _}
        assert settle(opts, empty).status == 200
        assert_received {:verify, _, _}
      end
    end

    test "the x402 adapter resolves per-request digests and refuses an incomplete body" do
      x402 = plug_opts(self(), digest: true).x402
      conn = :post |> Plug.Test.conn(@url, "complete") |> X402.Plug.put_challenge(x402)
      [required] = Plug.Conn.get_resp_header(conn, "payment-required")
      assert {:ok, [challenge]} = X402.challenges_from_header(required)
      assert {:ok, payload} = Exact.sign(challenge, @config)
      assert get_in(payload, ["extensions", "mppx", "info", "digest"]) == MPP.BodyDigest.compute("complete")
      assert {:ok, header} = Headers.encode_payment_signature(payload)

      paid = :post |> Plug.Test.conn(@url, "complete") |> Plug.Conn.put_req_header("payment-signature", header)
      assert {:ok, settled} = X402.Plug.maybe_settle(paid, x402, nil)
      assert settled.assigns.x402_settlement["success"]
      assert_received {:verify, _, _}

      incomplete = :post |> Plug.Test.conn(@url, "short") |> Plug.Conn.put_req_header("content-length", "8")
      assert Plug.Conn.get_resp_header(X402.Plug.put_challenge(incomplete, x402), "payment-required") == []

      assert {:error, error} =
               X402.Plug.maybe_settle(Plug.Conn.put_req_header(incomplete, "payment-signature", header), x402, nil)

      assert error.detail =~ "body_digest_unavailable"
      refute_received {:verify, _, _}
    end

    test "checks an empty body against the digest", %{opts: opts, header: header} do
      for raw_body <- [nil, ""] do
        conn = digest_conn(header, :get, [{"content-length", "0"}], raw_body)
        assert {:error, error} = X402.Plug.maybe_settle(conn, opts.x402, nil)
        assert error.detail =~ "body_digest_mismatch"
      end
    end

    test "rejects a cached body that does not match", %{opts: opts, header: header} do
      conn = digest_conn(header, :get, [{"content-length", "5"}], "wrong")
      assert {:error, error} = X402.Plug.maybe_settle(conn, opts.x402, nil)
      assert error.detail =~ "body_digest_mismatch"
    end

    test "fails closed when the body was not cached", %{opts: opts, header: header} do
      for {headers, protocol} <- [
            {[{"content-length", "8"}], :"HTTP/1.1"},
            {[{"transfer-encoding", "chunked"}], :"HTTP/1.1"},
            {[], :"HTTP/2"}
          ] do
        conn = digest_conn(header, :get, headers, nil, protocol)
        assert {:error, error} = X402.Plug.maybe_settle(conn, opts.x402, nil)
        assert error.detail =~ "body_digest_unavailable"
      end

      refute_received {:verify, _, _}
    end

    test "a payload bound to the digest in one form matches a route issuing the other" do
      byte_sequence = MPP.BodyDigest.compute("expected")
      [_digest, hash] = Regex.run(~r/\Asha-256=:(.+):\z/, byte_sequence)
      bare = "sha-256=" <> hash

      for {signed, route} <- [{bare, byte_sequence}, {byte_sequence, bare}] do
        payload = signed_payload(plug_opts(self(), digest: signed))
        assert get_in(payload, ["extensions", "mppx", "info", "digest"]) == signed
        {:ok, header} = Headers.encode_payment_signature(payload)
        opts = plug_opts(self(), digest: route)

        conn = digest_conn(header, :get, [{"content-length", "8"}], "expected")
        assert {:ok, _} = X402.Plug.maybe_settle(conn, opts.x402, nil)

        conn = digest_conn(header, :get, [{"content-length", "5"}], "wrong")
        assert {:error, error} = X402.Plug.maybe_settle(conn, opts.x402, nil)
        assert error.detail =~ "body_digest_mismatch"
      end
    end

    test "a digest member of another extension compares exactly" do
      byte_sequence = MPP.BodyDigest.compute("expected")
      [_digest, hash] = Regex.run(~r/\Asha-256=:(.+):\z/, byte_sequence)
      bare = "sha-256=" <> hash
      other = fn digest -> Map.put(@extensions, "acme", %{"info" => %{"digest" => digest}, "schema" => %{}}) end

      payload = signed_payload(plug_opts(self(), extensions: other.(bare)))
      assert get_in(payload, ["extensions", "acme", "info", "digest"]) == bare

      assert settle(plug_opts(self(), extensions: other.(bare)), payload).status == 200
      conn = settle(plug_opts(self(), extensions: other.(byte_sequence)), payload)
      assert conn.status == 402
      assert problem_detail(conn) =~ "extension_mismatch"
    end

    test "binds the route resource alongside the digest", %{opts: opts} do
      moved = put_in(signed_payload(opts), ["resource", "url"], @url <> "/other")
      assert problem_detail(settle(opts, moved)) =~ "resource_mismatch"
    end
  end

  test "resource defaults to request URL and settlement response is limited to successful HTTP responses" do
    opts = plug_opts(self())
    opts = %{opts | x402: %{opts.x402 | resource: nil}}
    payload = opts |> signed_payload() |> Map.drop(["resource", "extensions"])
    {:ok, header} = Headers.encode_payment_signature(payload)
    conn = :get |> Plug.Test.conn(@url) |> Plug.Conn.put_req_header("payment-signature", header)
    assert {:ok, conn} = X402.Plug.maybe_settle(conn, opts.x402, nil)
    conn = Plug.Conn.send_resp(conn, 500, "application failure")
    assert Plug.Conn.get_resp_header(conn, "payment-response") == []
  end

  test "disabled configuration leaves the connection unchanged" do
    conn = Plug.Test.conn(:get, @url)
    assert X402.Plug.configure(nil) == nil
    assert X402.Plug.maybe_settle(conn, nil, nil) == :continue
    assert X402.Plug.put_challenge(conn, nil) == conn
  end

  test "unencodable challenge and settlement metadata do not emit invalid headers" do
    opts = plug_opts(self())
    conn = Plug.Test.conn(:get, @url)
    invalid = %{opts.x402 | extensions: %{"bad" => <<255>>}}
    assert X402.Plug.put_challenge(conn, invalid) == conn

    payload = signed_payload(opts)

    client =
      Map.put(opts.x402.facilitator, :settle, fn _, _ ->
        {:ok, %{"success" => true, "network" => "eip155:84532", "transaction" => "tx", "extra" => %{"bad" => <<255>>}}}
      end)

    conn = settle(%{opts | x402: %{opts.x402 | facilitator: client}}, payload)
    assert conn.status == 200
    assert conn.assigns.x402_settlement["success"]
    assert Plug.Conn.get_resp_header(conn, "payment-response") == []
  end

  test "additional extension info and scalar values must match" do
    extensions = Map.merge(@extensions, %{"other" => %{"info" => %{"label" => "value"}}, "scalar" => "value"})
    opts = plug_opts(self(), extensions: extensions)
    payload = signed_payload(opts)
    assert settle(opts, payload).status == 200

    tampered = put_in(payload, ["extensions", "scalar"], "other")
    assert problem_detail(settle(opts, tampered)) =~ "extension_mismatch"
  end

  test "malformed addresses cannot match a configured accept" do
    opts = plug_opts(self())
    payload = signed_payload(opts)
    tampered = put_in(payload, ["accepted", "asset"], "invalid")
    assert problem_detail(settle(opts, tampered)) =~ "requirements_mismatch"
    refute_received {:verify, _, _}
  end

  test "relative resource URLs use the fallback realm when rejecting native nonces" do
    opts = plug_opts(self())
    payload = opts |> signed_payload() |> Map.delete("extensions")
    opts = %{opts | x402: %{opts.x402 | resource: %{"url" => "/relative"}}}
    payload = put_in(payload, ["resource", "url"], "/relative")
    native = Authorization.challenge_hash("x402:0", "x402")
    payload = put_in(payload, ["payload", "authorization", "nonce"], native)
    assert problem_detail(settle(opts, payload)) =~ "native_nonce"
    refute_received {:verify, _, _}
  end

  defp signed_payload(opts, body \\ nil) do
    unpaid = :get |> Plug.Test.conn(@url, body) |> PaymentPlug.call(opts)
    assert unpaid.status == 402
    [required] = Plug.Conn.get_resp_header(unpaid, "payment-required")
    assert {:ok, [challenge]} = X402.challenges_from_header(required)
    assert {:ok, payload} = Exact.sign(challenge, @config)
    payload
  end

  defp settle(opts, payload, body \\ nil) do
    {:ok, header} = Headers.encode_payment_signature(payload)

    conn =
      :get
      |> Plug.Test.conn(@url, body)
      |> Plug.Conn.put_req_header("payment-signature", header)
      |> PaymentPlug.call(opts)

    if conn.halted, do: conn, else: Plug.Conn.send_resp(conn, 200, "ok")
  end

  defp server_accept(%PaymentPlug.Config{x402: %{accepts: [accept]}}), do: accept

  defp problem_detail(conn) do
    case Jason.decode!(conn.resp_body) do
      %{"detail" => detail} -> detail
      _other -> ""
    end
  end

  defp start_replay_store! do
    cache_name = :"#{__MODULE__}.#{System.unique_integer([:positive])}"
    start_supervised!({ConCacheStore, name: cache_name})
    {ConCacheStore, name: cache_name}
  end

  defp plug_opts(parent, overrides \\ []) do
    client = Keyword.get(overrides, :facilitator, facilitator(parent))

    x402 =
      Keyword.merge(
        [facilitator: client, accepts: [@accept], resource: %{"url" => @url}],
        Keyword.take(overrides, [:accepts, :resource, :extensions, :route_binding, :digest, :opaque])
      )

    PaymentPlug.init(
      secret_key: "x402-plug-secret-xxxxxxxxxxxxxxx",
      realm: "example.com",
      method: MockMethod,
      amount: "1000",
      currency: "usd",
      digest: Keyword.get(overrides, :route_digest),
      opaque: Keyword.get(overrides, :route_opaque),
      scope: Keyword.get(overrides, :route_scope),
      resource_check: Keyword.get(overrides, :resource_check),
      store: Keyword.get(overrides, :store, false),
      x402: x402
    )
  end

  defp facilitator(parent) do
    %{
      verify: fn payload, requirements ->
        send(parent, {:verify, payload, requirements})
        {:ok, %{"isValid" => true, "payer" => get_in(payload, ["payload", "authorization", "from"])}}
      end,
      settle: fn payload, requirements ->
        send(parent, {:settle, payload, requirements})

        {:ok,
         %{
           "success" => true,
           "transaction" => "0x" <> String.duplicate("ab", 32),
           "network" => requirements["network"],
           "payer" => get_in(payload, ["payload", "authorization", "from"])
         }}
      end
    }
  end
end
