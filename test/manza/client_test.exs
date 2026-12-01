defmodule Manza.ClientTest do
  # Mirror of manza-go's client_unit_test.go.

  use ExUnit.Case

  import ExUnit.CaptureLog

  @env_vars ~w(MANZA_API_KEY MANZA_BASE_URL MANZA_API_VERSION ZAZU_API_KEY ZAZU_BASE_URL ZAZU_API_VERSION)

  setup do
    originals = Map.new(@env_vars, &{&1, System.get_env(&1)})

    Enum.each(@env_vars, fn name ->
      System.delete_env(name)
      :persistent_term.erase({Manza.Client, :deprecated_env, name})
    end)

    on_exit(fn ->
      Enum.each(originals, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      Enum.each(@env_vars, &:persistent_term.erase({Manza.Client, :deprecated_env, &1}))
    end)
  end

  test "new requires an API key" do
    assert {:error, %Manza.ConfigurationError{}} = Manza.new()
    assert_raise Manza.ConfigurationError, fn -> Manza.new!() end
  end

  describe "env vars" do
    test "MANZA_* vars are read without a warning" do
      System.put_env("MANZA_API_KEY", "manza-key")
      System.put_env("MANZA_BASE_URL", "https://example.test/")
      System.put_env("MANZA_API_VERSION", "2026-10-01")

      log = capture_log(fn -> assert {:ok, _client} = Manza.new() end)

      assert log == ""
      client = Manza.new!()
      assert client.api_key == "manza-key"
      assert client.base_url == "https://example.test"
      assert client.api_version == "2026-10-01"
    end

    test "ZAZU_* vars are the fallback and warn" do
      System.put_env("ZAZU_API_KEY", "zazu-key")
      System.put_env("ZAZU_BASE_URL", "https://legacy.test")
      System.put_env("ZAZU_API_VERSION", "2026-01-01")

      log =
        capture_log(fn ->
          client = Manza.new!()
          assert client.api_key == "zazu-key"
          assert client.base_url == "https://legacy.test"
          assert client.api_version == "2026-01-01"
        end)

      for name <- ~w(API_KEY BASE_URL API_VERSION) do
        assert log =~ "ZAZU_#{name} is deprecated, use MANZA_#{name}"
      end
    end

    test "MANZA_* wins over ZAZU_* and does not warn" do
      System.put_env("MANZA_API_KEY", "manza-key")
      System.put_env("ZAZU_API_KEY", "zazu-key")

      log = capture_log(fn -> assert Manza.new!().api_key == "manza-key" end)

      assert log == ""
    end

    test "the deprecation warning is logged once per variable" do
      System.put_env("ZAZU_API_KEY", "zazu-key")

      first = capture_log(fn -> Manza.new!() end)
      second = capture_log(fn -> Manza.new!() end)

      assert first =~ "ZAZU_API_KEY is deprecated"
      assert second == ""
    end

    test "explicit options skip the env lookup entirely" do
      System.put_env("ZAZU_API_KEY", "zazu-key")

      log = capture_log(fn -> assert Manza.new!(api_key: "opt-key").api_key == "opt-key" end)

      assert log == ""
    end
  end

  test "requests carry the manza-version header and a manza-elixir user agent" do
    bypass = Bypass.open()
    test_pid = self()

    Bypass.expect(bypass, fn conn ->
      send(test_pid, {:headers, Map.new(conn.req_headers)})
      Plug.Conn.send_resp(conn, 200, "{}")
    end)

    client =
      Manza.new!(
        api_key: "test",
        api_version: "2026-10-01",
        base_url: "http://localhost:#{bypass.port}"
      )

    assert {:ok, _} = Manza.Entity.get(client)
    assert_receive {:headers, headers}
    assert headers["manza-version"] == "2026-10-01"
    assert headers["user-agent"] == "manza-elixir/" <> Manza.version()
    refute Map.has_key?(headers, "zazu-version")
  end

  test "list validates the page-size cap" do
    {:ok, client} = Manza.new(api_key: "test", base_url: "http://127.0.0.1:1")

    assert {:error, %Manza.ConfigurationError{}} =
             Manza.Beneficiaries.list(client, limit: Manza.Page.max_per_page() + 1)

    assert {:error, %Manza.ConfigurationError{}} = Manza.Beneficiaries.list(client, limit: 0)
  end

  test "transport failures come back as connection errors" do
    {:ok, client} = Manza.new(api_key: "test", base_url: "http://127.0.0.1:1")

    assert {:error, %Manza.ConnectionError{}} = Manza.Entity.get(client)
  end

  test "non-2xx responses come back as API errors" do
    bypass = Bypass.open()

    Bypass.expect(bypass, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.put_resp_header("x-request-id", "req_123")
      |> Plug.Conn.send_resp(
        404,
        ~s({"error":{"type":"not_found_error","message":"No such account","param":"id"}})
      )
    end)

    client = Manza.new!(api_key: "test", base_url: "http://localhost:#{bypass.port}")

    assert {:error, %Manza.Error{} = error} = Manza.Accounts.get(client, "missing")
    assert error.status == 404
    assert error.kind == :not_found
    assert error.type == "not_found_error"
    assert error.message == "No such account"
    assert error.param == "id"
    assert error.request_id == "req_123"
  end

  test "429 carries retry_after" do
    bypass = Bypass.open()

    Bypass.expect(bypass, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("retry-after", "17")
      |> Plug.Conn.send_resp(429, ~s({"error":{"type":"rate_limit_error","message":"Slow down"}}))
    end)

    client = Manza.new!(api_key: "test", base_url: "http://localhost:#{bypass.port}")

    assert {:error, %Manza.Error{kind: :rate_limit, retry_after: 17}} = Manza.Entity.get(client)
  end

  describe "error kinds" do
    defp error_for(status, body) do
      bypass = Bypass.open()

      Bypass.expect(bypass, fn conn ->
        Plug.Conn.send_resp(conn, status, Jason.encode!(%{"error" => body}))
      end)

      client = Manza.new!(api_key: "test", base_url: "http://localhost:#{bypass.port}")
      {:error, %Manza.Error{} = error} = Manza.Entity.get(client)
      error
    end

    test "400 maps to :validation" do
      error =
        error_for(400, %{"message" => "limit is malformed", "type" => "invalid_request_error"})

      assert error.status == 400
      assert error.kind == :validation
      assert error.message == "limit is malformed"
      assert error.type == "invalid_request_error"
    end

    test "409 maps to :conflict carrying error.payment_id" do
      error =
        error_for(409, %{
          "message" => "A transfer with this client_reference already exists",
          "type" => "duplicate_client_reference",
          "param" => "client_reference",
          "payment_id" => "pay_1"
        })

      assert error.status == 409
      assert error.kind == :conflict
      assert error.type == "duplicate_client_reference"
      assert error.param == "client_reference"
      assert error.payment_id == "pay_1"
    end

    test "payment_id stays nil when a 409 omits it" do
      error = error_for(409, %{"message" => "Conflict"})

      assert error.kind == :conflict
      assert error.payment_id == nil
    end

    # The API's body verbatim (getmanza/app spec/requests/api/invoices_spec.rb).
    test "422 plan_limit_reached maps to :plan_limit_reached carrying the limit" do
      error =
        error_for(422, %{
          "type" => "plan_limit_reached",
          "message" => "Plan limit reached for invoices: 10 of 10",
          "kind" => "invoices",
          "current" => 10,
          "max" => 10
        })

      assert error.status == 422
      assert error.kind == :plan_limit_reached
      assert error.type == "plan_limit_reached"
      assert error.message == "Plan limit reached for invoices: 10 of 10"
      assert {error.limit_kind, error.limit_current, error.limit_max} == {"invoices", 10, 10}
    end

    # The API's body verbatim (getmanza/app app/controllers/api/base_controller.rb),
    # sent on every endpoint while staff keep the entity read-only. The other
    # SDKs' EntityRestrictedError, a ForbiddenError subclass: here it stays
    # kind :forbidden, told apart by its type.
    test "403 entity_restricted stays :forbidden and is entity_restricted?" do
      error =
        error_for(403, %{"type" => "entity_restricted", "message" => "Entity is restricted"})

      assert error.status == 403
      assert error.kind == :forbidden
      assert error.type == "entity_restricted"
      assert error.message == "Entity is restricted"
      assert Manza.Error.entity_restricted?(error)
    end

    test "403 entity_restricted without a message gets the API's message" do
      error = error_for(403, %{"type" => "entity_restricted"})

      assert error.message == "Entity is restricted"
      assert Manza.Error.entity_restricted?(error)
    end

    test "any other 403 is a plain :forbidden" do
      error = error_for(403, %{"type" => "insufficient_scope", "message" => "Missing scope"})

      assert error.kind == :forbidden
      refute Manza.Error.entity_restricted?(error)
    end

    test "entity_restricted? is false for a transport or configuration error" do
      refute Manza.Error.entity_restricted?(%Manza.ConnectionError{message: "refused"})
      refute Manza.Error.entity_restricted?(%Manza.ConfigurationError{message: "bad"})
    end

    test "entity_restricted on another status is not entity_restricted?" do
      error =
        error_for(422, %{"type" => "entity_restricted", "message" => "Entity is restricted"})

      assert error.kind == :validation
      refute Manza.Error.entity_restricted?(error)
    end

    test "plan_limit_reached on another status keeps that status's kind" do
      error =
        error_for(500, %{
          "type" => "plan_limit_reached",
          "message" => "Plan limit reached for invoices: 10 of 10",
          "kind" => "invoices",
          "current" => 10,
          "max" => 10
        })

      assert error.kind == :server
      assert {error.limit_kind, error.limit_current, error.limit_max} == {nil, nil, nil}
    end

    test "any other 422 stays :validation without limit fields" do
      error =
        error_for(422, %{
          "message" => "Customer not found",
          "type" => "invalid_request_error",
          "param" => "customer_id",
          "kind" => "invoices",
          "current" => 3,
          "max" => 3
        })

      assert error.kind == :validation
      assert error.param == "customer_id"
      assert {error.limit_kind, error.limit_current, error.limit_max} == {nil, nil, nil}
    end
  end

  test "the default base URL is the production host" do
    assert Manza.new!(api_key: "test").base_url == "https://ma.manza.finance"
  end
end
