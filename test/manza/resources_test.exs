defmodule Manza.ResourcesTest do
  # Mirror of manza-go's resources_test.go (itself a mirror of manza-ruby's
  # spec/manza/resources/*_spec.rb) — same cassettes, same assertions, per the
  # cross-language SDK contract.

  use ExUnit.Case, async: true

  import Manza.Test.FixtureIDs, only: [fixture_id: 1]

  alias Manza.Test.CassetteReplay
  alias Manza.Test.SseStubServer

  test "entity get" do
    client = CassetteReplay.replay_client(["entity/get"])

    assert {:ok, resp} = Manza.Entity.get(client)
    assert is_binary(resp.body["id"])
  end

  test "accounts" do
    client =
      CassetteReplay.replay_client([
        "accounts/list",
        "accounts/get",
        "accounts/list_transactions",
        "accounts/get_transaction"
      ])

    assert {:ok, page} = Manza.Accounts.list(client)
    assert page.data != []

    account_id = fixture_id("MANZA_FIXTURE_ACCOUNT_ID")
    assert {:ok, _resp} = Manza.Accounts.get(client, account_id)

    assert {:ok, _page} = Manza.Accounts.list_transactions(client, account_id)

    tx_id = fixture_id("MANZA_FIXTURE_TRANSACTION_ID")
    assert {:ok, _resp} = Manza.Accounts.get_transaction(client, account_id, tx_id)
  end

  test "customers" do
    client =
      CassetteReplay.replay_client([
        "customers/list",
        "customers/get",
        "customers/create",
        "customers/update",
        "customers/delete"
      ])

    assert {:ok, _page} = Manza.Customers.list(client)

    customer_id = fixture_id("MANZA_FIXTURE_CUSTOMER_ID")
    assert {:ok, resp} = Manza.Customers.get(client, customer_id)
    assert is_binary(resp.body["id"])
  end

  describe "invoices" do
    test "list and get" do
      client = CassetteReplay.replay_client(["invoices/list", "invoices/get"])

      assert {:ok, page} = Manza.Invoices.list(client)
      assert page.data != []

      invoice_id = fixture_id("MANZA_FIXTURE_INVOICE_ID")
      assert {:ok, _resp} = Manza.Invoices.get(client, invoice_id)
    end

    # Fixed dates keep the recorded body stable. Each create cassette loads on
    # its own: they share method + URI. With a key holding
    # invoices:auto_approve and no send_to_email the API answers `approved`
    # with sent_at nil (since 2.1); the fixture key does not hold it.
    test "create is paid into the account and asks for a payment link" do
      client = CassetteReplay.replay_client(["invoices/create"])

      assert {:ok, resp} =
               Manza.Invoices.create(client, %{
                 "customer_id" => fixture_id("MANZA_FIXTURE_CUSTOMER_ID"),
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "currency_code" => "MAD",
                 "issue_date" => "2026-12-01",
                 "due_date" => "2026-12-31",
                 "generate_payment_link" => true,
                 "items" => [
                   %{
                     "description" => "SDK fixture line",
                     "quantity" => 1,
                     "unit_price" => "100.00"
                   }
                 ]
               })

      assert resp.status == 201
      assert resp.body["generate_payment_link"] == true
      assert resp.body["account"]["id"] == fixture_id("MANZA_FIXTURE_ACCOUNT_ID")
    end

    # An invoice is paid into one of the entity's accounts: a create without
    # one is refused as not approvable (`type` "state_error"). An account_id
    # that is not the entity's is refused with `param` "account_id".
    test "create without an account_id is a validation error" do
      client = CassetteReplay.replay_client(["invoices/create_without_account"])

      assert {:error, %Manza.Error{} = error} =
               Manza.Invoices.create(client, %{
                 "customer_id" => fixture_id("MANZA_FIXTURE_CUSTOMER_ID"),
                 "currency_code" => "MAD",
                 "issue_date" => "2026-05-03",
                 "due_date" => "2026-06-03",
                 "items" => [
                   %{
                     "description" => "SDK fixture line",
                     "quantity" => 1,
                     "unit_price" => "100.00"
                   }
                 ]
               })

      assert error.kind == :validation
      assert error.status == 422
      assert error.type == "state_error"
      # The account refusal, not a date one (also state_error).
      assert error.param == nil
      assert error.message =~ ~r/compte bancaire|bank account/i
    end

    # Only a boolean (or "true"/"false"/"1"/"0") is taken: any other text is
    # refused before anything is created.
    test "create with a non-boolean generate_payment_link is a 400 validation error" do
      client = CassetteReplay.replay_client(["invoices/create_invalid_generate_payment_link"])

      assert {:error, %Manza.Error{} = error} =
               Manza.Invoices.create(client, %{
                 "customer_id" => fixture_id("MANZA_FIXTURE_CUSTOMER_ID"),
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "currency_code" => "MAD",
                 "issue_date" => "2026-05-03",
                 "due_date" => "2026-06-03",
                 "generate_payment_link" => "yes please",
                 "items" => [
                   %{
                     "description" => "SDK fixture line",
                     "quantity" => 1,
                     "unit_price" => "100.00"
                   }
                 ]
               })

      assert error.kind == :validation
      assert error.status == 400
      assert error.message =~ "generate_payment_link"
    end

    # A reference holds at most 64 characters; a longer one is refused and
    # nothing is created (since 2.1).
    test "create with a reference over 64 characters is a validation error on reference" do
      client = CassetteReplay.replay_client(["invoices/create_long_reference"])

      assert {:error, %Manza.Error{} = error} =
               Manza.Invoices.create(client, %{
                 "customer_id" => fixture_id("MANZA_FIXTURE_CUSTOMER_ID"),
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "currency_code" => "MAD",
                 "issue_date" => "2026-12-01",
                 "due_date" => "2026-12-31",
                 "reference" => String.duplicate("R", 65),
                 "items" => [
                   %{
                     "description" => "SDK fixture line",
                     "quantity" => 1,
                     "unit_price" => "100.00"
                   }
                 ]
               })

      assert error.kind == :validation
      assert error.status == 422
      assert error.param == "reference"
    end

    test "update takes account_id and generate_payment_link" do
      client = CassetteReplay.replay_client(["invoices/update"])

      assert {:ok, resp} =
               Manza.Invoices.update(client, fixture_id("MANZA_FIXTURE_INVOICE_ID"), %{
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "notes" => "updated by SDK fixture spec",
                 "generate_payment_link" => true
               })

      assert resp.status == 200
      assert resp.body["generate_payment_link"] == true
      assert resp.body["account"]["id"] == fixture_id("MANZA_FIXTURE_ACCOUNT_ID")
    end

    test "has no create_payment_link: generate_payment_link on create or update replaced it" do
      Code.ensure_loaded!(Manza.Invoices)

      assert function_exported?(Manza.Invoices, :update, 3)
      refute function_exported?(Manza.Invoices, :create_payment_link, 3)
    end
  end

  test "payment links" do
    client =
      CassetteReplay.replay_client([
        "payment_links/list",
        "payment_links/get",
        "payment_links/create",
        "payment_links/cancel"
      ])

    assert {:ok, _page} = Manza.PaymentLinks.list(client)

    assert {:ok, resp} =
             Manza.PaymentLinks.create(client, %{
               "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
               "amount" => "100.00",
               "title" => "SDK fixture",
               "description" => "Created by zazu-ruby fixture spec",
               "link_type" => "single"
             })

    assert resp.status == 201

    assert {:ok, _resp} =
             Manza.PaymentLinks.cancel(
               client,
               fixture_id("MANZA_FIXTURE_CANCELLABLE_PAYMENT_LINK_ID")
             )
  end

  # The payment links get cassette is read-only, so it is shared.
  test "payment link get passes reversed_amount through" do
    client = CassetteReplay.replay_client(["payment_links/get"])

    assert {:ok, resp} =
             Manza.PaymentLinks.get(client, fixture_id("MANZA_FIXTURE_PAYMENT_LINK_ID"))

    assert is_binary(resp.body["reversed_amount"])
  end

  test "checkout sessions" do
    client = CassetteReplay.replay_client(["checkout_sessions/get"])

    assert {:ok, resp} =
             Manza.CheckoutSessions.get(client, fixture_id("MANZA_FIXTURE_CHECKOUT_SESSION_ID"))

    assert is_binary(resp.body["id"])
  end

  # The fixture session is never paid: its `transaction`, and so
  # `transaction.reversals`, is nil.
  test "checkout session get passes reversed_amount through" do
    client = CassetteReplay.replay_client(["checkout_sessions/get"])

    assert {:ok, resp} =
             Manza.CheckoutSessions.get(client, fixture_id("MANZA_FIXTURE_CHECKOUT_SESSION_ID"))

    assert is_binary(resp.body["reversed_amount"])
  end

  test "webhook endpoints" do
    client = CassetteReplay.replay_client(["webhook_endpoints/list", "webhook_endpoints/get"])

    assert {:ok, _page} = Manza.WebhookEndpoints.list(client)

    assert {:ok, _resp} =
             Manza.WebhookEndpoints.get(client, fixture_id("MANZA_FIXTURE_WEBHOOK_ID"))
  end

  describe "webhook endpoints retry_failed" do
    # The seeded endpoint has no failed delivery yet (one fails only after
    # ~28h of retries), so this records the answer's shape with count 0.
    test "answers 202 queued with the count of failed deliveries it queued" do
      client = CassetteReplay.replay_client(["webhook_endpoints/retry_failed"])

      assert {:ok, resp} =
               Manza.WebhookEndpoints.retry_failed(client, fixture_id("MANZA_FIXTURE_WEBHOOK_ID"))

      assert resp.status == 202
      assert resp.body == %{"status" => "queued", "count" => 0}
    end

    test "on a disabled endpoint is a state_error" do
      client = CassetteReplay.replay_client(["webhook_endpoints/retry_failed_disabled"])

      assert {:error, %Manza.Error{} = error} =
               Manza.WebhookEndpoints.retry_failed(
                 client,
                 fixture_id("MANZA_FIXTURE_DISABLED_WEBHOOK_ID")
               )

      assert error.kind == :validation
      assert error.status == 422
      assert error.type == "state_error"
    end
  end

  # The seed sends a test ping to MANZA_FIXTURE_WEBHOOK_ID (an example.com URL)
  # and keeps its delivery id. A delivery fails only after its last retry,
  # about 28h later, so at record time it is pending or succeeded: the retry
  # cassette records the refusal, not the 202.
  describe "webhook deliveries" do
    test "list returns a page of the endpoint's deliveries" do
      client = CassetteReplay.replay_client(["webhook_deliveries/list"])

      assert {:ok, %Manza.Page{} = page} =
               Manza.WebhookDeliveries.list(client, fixture_id("MANZA_FIXTURE_WEBHOOK_ID"),
                 limit: 10
               )

      delivery =
        Enum.find(page.data, &(&1["id"] == fixture_id("MANZA_FIXTURE_WEBHOOK_DELIVERY_ID")))

      assert delivery["endpoint_id"] == fixture_id("MANZA_FIXTURE_WEBHOOK_ID")
      assert is_binary(delivery["event_type"])
      assert is_binary(delivery["status"])
      assert is_integer(delivery["attempts"])
      assert is_integer(delivery["max_attempts"])
      refute Map.has_key?(delivery, "payload")
    end

    test "list with an unknown status is a 400 validation error on status" do
      client = CassetteReplay.replay_client(["webhook_deliveries/list_invalid_status"])

      assert {:error, %Manza.Error{} = error} =
               Manza.WebhookDeliveries.list(client, fixture_id("MANZA_FIXTURE_WEBHOOK_ID"),
                 status: "bounced"
               )

      assert error.kind == :validation
      assert error.status == 400
      assert error.param == "status"
    end

    test "get returns the delivery with its payload and response body" do
      client = CassetteReplay.replay_client(["webhook_deliveries/get"])
      id = fixture_id("MANZA_FIXTURE_WEBHOOK_DELIVERY_ID")

      assert {:ok, resp} = Manza.WebhookDeliveries.get(client, id)

      assert resp.body["id"] == id
      assert is_map(resp.body["payload"])
      assert Map.has_key?(resp.body, "response_body")
    end

    test "retry on a delivery that has not failed is a state_error" do
      client = CassetteReplay.replay_client(["webhook_deliveries/retry_not_failed"])

      assert {:error, %Manza.Error{} = error} =
               Manza.WebhookDeliveries.retry(
                 client,
                 fixture_id("MANZA_FIXTURE_WEBHOOK_DELIVERY_ID")
               )

      assert error.kind == :validation
      assert error.status == 422
      assert error.type == "state_error"
      assert error.message == "Only failed deliveries can be retried"
    end

    # A failed delivery cannot be recorded (see above); the request shape and
    # the 202 body follow getmanza/app spec/requests/api/webhook_deliveries_spec.rb.
    test "retry posts to the delivery's retry path and returns the queued answer" do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "POST", "/api/webhook_deliveries/dlv%201/retry", fn conn ->
        Plug.Conn.send_resp(conn, 202, ~s({"delivery_id":"dlv 1","status":"queued"}))
      end)

      client = Manza.new!(api_key: "k", base_url: "http://localhost:#{bypass.port}")

      assert {:ok, resp} = Manza.WebhookDeliveries.retry(client, "dlv 1")
      assert resp.status == 202
      assert resp.body == %{"delivery_id" => "dlv 1", "status" => "queued"}
    end
  end

  # Listen sessions (beta). There is no list endpoint, so the recording closes
  # every session it opens in the same cassette. The stream itself is tested
  # against a local socket in webhook_listener_stream_test.exs.
  describe "webhook listeners" do
    test "create opens a listen session with a stream URL and the key's listen secret" do
      client = CassetteReplay.replay_client(["webhook_listeners/create"])

      assert {:ok, resp} =
               Manza.WebhookListeners.create(client,
                 events: ["payment_link.paid"],
                 authorizer: false
               )

      assert resp.status == 201
      assert is_binary(resp.body["id"])
      assert resp.body["events"] == ["payment_link.paid"]
      assert resp.body["authorizer"] == false
      assert is_binary(resp.body["expires_at"])
      assert is_binary(resp.body["signing_secret"])
      assert resp.body["stream_url"] =~ ~r{/api/webhook_listeners/stream/.+\z}

      assert {:ok, %{status: 204}} = Manza.WebhookListeners.close(client, resp.body["id"])
    end

    test "close closes the session" do
      client = CassetteReplay.replay_client(["webhook_listeners/close"])

      assert {:ok, %{body: %{"id" => id}}} = Manza.WebhookListeners.create(client)
      assert {:ok, closed} = Manza.WebhookListeners.close(client, id)
      assert closed.status == 204
    end

    test "create sends an empty events list (every event) and authorizer false by default" do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "POST", "/api/webhook_listeners", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body) == %{"events" => [], "authorizer" => false}
        Plug.Conn.send_resp(conn, 201, "{}")
      end)

      client = Manza.new!(api_key: "k", base_url: "http://localhost:#{bypass.port}")
      assert {:ok, %{status: 201}} = Manza.WebhookListeners.create(client)
    end

    test "names the scope every listen call needs" do
      assert Manza.WebhookListeners.scope() == "webhook_listeners:write"
    end

    test "stream reads the stream_url of the create response, as a map, a Response or the URL itself" do
      closed =
        SseStubServer.frame(event: "listener_closed", data: %{id: "whl_1", reason: "revoked"})

      server = SseStubServer.start(List.duplicate(SseStubServer.stream([closed]), 3))
      client = Manza.new!(api_key: "sk_test_stream", base_url: SseStubServer.base_url(server))
      path = "/api/webhook_listeners/stream/signed-token"
      response = %Manza.Response{status: 201, body: %{"stream_url" => path}}

      results =
        for listener <- [%{"stream_url" => path}, response, path] do
          Manza.WebhookListeners.stream(client, listener, fn _event -> :ok end)
        end

      assert results ==
               List.duplicate({:ok, %Manza.ListenerClosed{id: "whl_1", reason: "revoked"}}, 3)

      assert Enum.map(SseStubServer.requests(server), & &1.path) == List.duplicate(path, 3)
    end
  end

  test "webhook event and reversal names" do
    assert Manza.WebhookEvents.payment_link_refunded() == "payment_link.refunded"
    assert Manza.WebhookEvents.payment_link_charged_back() == "payment_link.charged_back"
    assert Manza.WebhookEvents.payment_link_dispute_opened() == "payment_link.dispute_opened"
    assert Manza.WebhookEvents.checkout_session_refunded() == "checkout_session.refunded"
    assert Manza.WebhookEvents.checkout_session_charged_back() == "checkout_session.charged_back"

    assert Manza.WebhookEvents.checkout_session_dispute_opened() ==
             "checkout_session.dispute_opened"

    assert {Manza.Reversal.kind_refund(), Manza.Reversal.kind_chargeback()} ==
             {"refund", "chargeback"}

    assert {Manza.Reversal.status_pending(), Manza.Reversal.status_completed(),
            Manza.Reversal.status_cancelled()} == {"pending", "completed", "cancelled"}

    assert Manza.Reversal.resolution_won() == "won"
    assert Manza.WebhookDeliveries.statuses() == ["pending", "succeeded", "failed"]
  end

  describe "payments" do
    test "create carries the client_reference and the transfer_method and sends the challenge" do
      client = CassetteReplay.replay_client(["payments/create"])

      assert {:ok, resp} =
               Manza.Payments.create(client, %{
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "beneficiary_id" => fixture_id("MANZA_FIXTURE_BENEFICIARY_ID"),
                 "amount" => "10.00",
                 "payment_reference" => "SDK fixture",
                 "internal_notes" => "[zazu-ruby-fixture] create spec - do not approve",
                 "client_reference" => fixture_id("MANZA_FIXTURE_CLIENT_REFERENCE"),
                 "transfer_method" => "standard"
               })

      assert resp.status == 201
      assert resp.body["status"] == "requested"
      assert resp.body["client_reference"] == fixture_id("MANZA_FIXTURE_CLIENT_REFERENCE")
      assert resp.body["transfer_method"] == "standard"
      # Inside the envelope: the challenge went to the authorizer.
      assert resp.body["authorization"]["status"] == "pending"
      assert resp.body["transfer"] == nil
    end

    test "create with a duplicate client_reference returns a conflict naming the draft" do
      client = CassetteReplay.replay_client(["payments/create_duplicate"])

      assert {:error, %Manza.Error{} = error} =
               Manza.Payments.create(client, %{
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "beneficiary_id" => fixture_id("MANZA_FIXTURE_BENEFICIARY_ID"),
                 "amount" => "10.00",
                 "client_reference" => fixture_id("MANZA_FIXTURE_AUTHORIZABLE_CLIENT_REFERENCE")
               })

      assert error.status == 409
      assert error.kind == :conflict
      assert error.type == "duplicate_client_reference"
      assert error.payment_id == fixture_id("MANZA_FIXTURE_AUTHORIZABLE_DRAFT_ID")
    end

    test "create with a transfer_method the market does not offer is a validation error on transfer_method" do
      client = CassetteReplay.replay_client(["payments/create_invalid_transfer_method"])

      assert {:error, %Manza.Error{} = error} =
               Manza.Payments.create(client, %{
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "beneficiary_id" => fixture_id("MANZA_FIXTURE_BENEFICIARY_ID"),
                 "amount" => "10.00",
                 "transfer_method" => "carrier_pigeon"
               })

      assert error.kind == :validation
      assert error.status == 422
      assert error.param == "transfer_method"
    end

    test "get" do
      client = CassetteReplay.replay_client(["payments/get"])

      assert {:ok, got} =
               Manza.Payments.get(client, fixture_id("MANZA_FIXTURE_TRANSFER_DRAFT_ID"))

      assert is_binary(got.body["id"])
      assert Map.has_key?(got.body, "status")
      assert Map.has_key?(got.body, "transfer")
    end

    test "get for a draft refused at create time carries the refusal reason" do
      client = CassetteReplay.replay_client(["payments/get_refused"])
      id = fixture_id("MANZA_FIXTURE_REFUSED_DRAFT_ID")

      assert {:ok, got} = Manza.Payments.get(client, id)

      assert got.body["id"] == id
      assert got.body["authorization"]["status"] == "refused"
      assert got.body["authorization"]["refusal_reason"] == "over_transfer_limit"
    end

    test "authorize refuses a blank signature without calling the API" do
      {:ok, client} = Manza.new(api_key: "test", base_url: "http://127.0.0.1:1")

      for blank <- ["", " ", nil] do
        assert {:error, %Manza.ConfigurationError{message: message}} =
                 Manza.Payments.authorize(client, "draft", "auth", blank)

        assert message =~ "signature"
      end
    end

    test "decline omits reason when absent" do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "POST", "/api/payments/d1/decline", fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body) == %{"authorization_id" => "a1"}
        Plug.Conn.send_resp(conn, 200, ~s({"status":"declined"}))
      end)

      client = Manza.new!(api_key: "test", base_url: "http://localhost:#{bypass.port}")
      assert {:ok, _resp} = Manza.Payments.decline(client, "d1", "a1")
    end

    # Order matters while recording (five consecutive bad signatures suspend
    # the authorizer), not on replay. Each cassette loads on its own: the
    # authorize cassettes share method + URI.
    #
    # The seeded drafts send `transfer_method: "standard"` (MA's base rail,
    # always offered), so the v2 input signs that rail.
    test "authorize with a bad signature is a validation error" do
      client =
        CassetteReplay.replay_client(["payments/authorize_bad_signature"], ignore_signature: true)

      assert {:error, %Manza.Error{kind: :validation, type: "invalid_signature"}} =
               Manza.Payments.authorize(
                 client,
                 fixture_id("MANZA_FIXTURE_BAD_SIGNATURE_DRAFT_ID"),
                 fixture_id("MANZA_FIXTURE_BAD_SIGNATURE_AUTHORIZATION_ID"),
                 String.duplicate("0", 64)
               )
    end

    test "authorize with the creating key is forbidden" do
      client =
        CassetteReplay.replay_client(["payments/authorize_same_key"], ignore_signature: true)

      assert {:error, %Manza.Error{kind: :forbidden, type: "same_key_forbidden"}} =
               Manza.Payments.authorize(
                 client,
                 fixture_id("MANZA_FIXTURE_AUTHORIZABLE_DRAFT_ID"),
                 fixture_id("MANZA_FIXTURE_AUTHORIZABLE_AUTHORIZATION_ID"),
                 String.duplicate("0", 64)
               )
    end

    test "authorize executes the draft" do
      client = CassetteReplay.replay_client(["payments/authorize"], ignore_signature: true)
      draft_id = fixture_id("MANZA_FIXTURE_AUTHORIZABLE_DRAFT_ID")

      input =
        Manza.TransferAuthorization.signature_input(
          draft_id,
          fixture_id("MANZA_FIXTURE_AUTHORIZABLE_NONCE"),
          "10.0",
          "MAD",
          fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
          Manza.TransferAuthorization.payee_for(
            external_account_id: fixture_id("MANZA_FIXTURE_TRUSTED_EXTERNAL_ACCOUNT_ID")
          ),
          fixture_id("MANZA_FIXTURE_AUTHORIZABLE_CLIENT_REFERENCE"),
          "standard"
        )

      # Replay strips `signature` before matching (it signs the real nonce
      # under the real secret), so this does not prove the signer; the
      # fixed vectors in transfer_authorization_test.exs do.
      signature = Manza.TransferAuthorization.sign("replay-secret", input)

      assert {:ok, resp} =
               Manza.Payments.authorize(
                 client,
                 draft_id,
                 fixture_id("MANZA_FIXTURE_AUTHORIZABLE_AUTHORIZATION_ID"),
                 signature
               )

      assert resp.status == 200
      assert resp.body["id"] == draft_id
      assert resp.body["authorization"]["status"] == "authorized"
    end

    # The fresh bank account was never trusted; with "Approve transfers to new
    # payees" on, the authorizer approves it and the signature trusts it.
    test "authorize a transfer to a new payee executes the draft" do
      client =
        CassetteReplay.replay_client(["payments/authorize_new_payee"], ignore_signature: true)

      draft_id = fixture_id("MANZA_FIXTURE_NEW_PAYEE_DRAFT_ID")

      input =
        Manza.TransferAuthorization.signature_input(
          draft_id,
          fixture_id("MANZA_FIXTURE_NEW_PAYEE_NONCE"),
          "10.0",
          "MAD",
          fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
          Manza.TransferAuthorization.payee_for(
            external_account_id: fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")
          ),
          fixture_id("MANZA_FIXTURE_NEW_PAYEE_CLIENT_REFERENCE"),
          "standard"
        )

      assert {:ok, resp} =
               Manza.Payments.authorize(
                 client,
                 draft_id,
                 fixture_id("MANZA_FIXTURE_NEW_PAYEE_AUTHORIZATION_ID"),
                 Manza.TransferAuthorization.sign("replay-secret", input)
               )

      assert resp.status == 200
      assert resp.body["id"] == draft_id
      assert resp.body["authorization"]["status"] == "authorized"
    end

    test "decline declines the challenge" do
      client = CassetteReplay.replay_client(["payments/decline"])

      assert {:ok, resp} =
               Manza.Payments.decline(
                 client,
                 fixture_id("MANZA_FIXTURE_DECLINABLE_DRAFT_ID"),
                 fixture_id("MANZA_FIXTURE_DECLINABLE_AUTHORIZATION_ID"),
                 "SDK fixture"
               )

      assert resp.status == 200
      assert resp.body["id"] == fixture_id("MANZA_FIXTURE_DECLINABLE_AUTHORIZATION_ID")
      assert resp.body["status"] == "declined"
      assert resp.body["refusal_reason"] == nil
      assert is_binary(resp.body["declined_at"])
    end
  end

  describe "transfer drafts (deprecated alias of payments)" do
    test "get calls /api/payments" do
      client = CassetteReplay.replay_client(["payments/get"])
      id = fixture_id("MANZA_FIXTURE_TRANSFER_DRAFT_ID")

      assert {:ok, got} = Manza.TransferDrafts.get(client, id)
      assert is_binary(got.body["id"])
    end

    test "create, authorize and decline call /api/payments" do
      client = CassetteReplay.replay_client(["payments/create_duplicate"])

      assert {:error, %Manza.Error{kind: :conflict}} =
               Manza.TransferDrafts.create(client, %{
                 "account_id" => fixture_id("MANZA_FIXTURE_ACCOUNT_ID"),
                 "beneficiary_id" => fixture_id("MANZA_FIXTURE_BENEFICIARY_ID"),
                 "amount" => "10.00",
                 "client_reference" => fixture_id("MANZA_FIXTURE_AUTHORIZABLE_CLIENT_REFERENCE")
               })

      client = CassetteReplay.replay_client(["payments/decline"])

      assert {:ok, %{status: 200}} =
               Manza.TransferDrafts.decline(
                 client,
                 fixture_id("MANZA_FIXTURE_DECLINABLE_DRAFT_ID"),
                 fixture_id("MANZA_FIXTURE_DECLINABLE_AUTHORIZATION_ID"),
                 "SDK fixture"
               )

      client =
        CassetteReplay.replay_client(["payments/authorize_same_key"], ignore_signature: true)

      assert {:error, %Manza.Error{kind: :forbidden}} =
               Manza.TransferDrafts.authorize(
                 client,
                 fixture_id("MANZA_FIXTURE_AUTHORIZABLE_DRAFT_ID"),
                 fixture_id("MANZA_FIXTURE_AUTHORIZABLE_AUTHORIZATION_ID"),
                 String.duplicate("0", 64)
               )
    end
  end

  describe "transfer authorizer" do
    test "get returns the enrolled authorizer's status, limits and usage" do
      client = CassetteReplay.replay_client(["transfer_authorizer/get"])

      assert {:ok, resp} = Manza.TransferAuthorizer.get(client)

      assert resp.status == 200
      assert resp.body["status"] == "active"
      assert resp.body["suspension_reason"] == nil
      assert resp.body["currency_code"] == "MAD"

      for key <-
            ~w(per_transfer_limit daily_limit daily_authorized_total secret_expires_at webhook_endpoint_id enrolled_at) do
        assert Map.has_key?(resp.body, key), "missing #{key}"
      end

      # "Approve transfers to new payees" is on for the fixture entity (setup step 6).
      assert resp.body["trust_new_payees"] == true
      assert is_binary(resp.body["new_payee_limit"])
    end

    test "get maps a 404 (none enrolled) to :not_found" do
      bypass = Bypass.open()

      Bypass.expect_once(bypass, "GET", "/api/transfer_authorizer", fn conn ->
        Plug.Conn.send_resp(
          conn,
          404,
          ~s({"error":{"type":"not_found_error","message":"Not found"}})
        )
      end)

      client = Manza.new!(api_key: "test", base_url: "http://localhost:#{bypass.port}")
      assert {:error, %Manza.Error{kind: :not_found}} = Manza.TransferAuthorizer.get(client)
    end
  end

  describe "beneficiaries" do
    test "list and get" do
      client = CassetteReplay.replay_client(["beneficiaries/list", "beneficiaries/get"])

      assert {:ok, page} = Manza.Beneficiaries.list(client)
      assert page.data != []
      assert is_list(hd(page.data)["external_accounts"])

      assert {:ok, resp} =
               Manza.Beneficiaries.get(client, fixture_id("MANZA_FIXTURE_BENEFICIARY_ID"))

      assert is_binary(resp.body["id"])
      assert is_list(resp.body["external_accounts"])
    end

    test "create" do
      client = CassetteReplay.replay_client(["beneficiaries/create"])

      assert {:ok, resp} =
               Manza.Beneficiaries.create(client, %{
                 "beneficiary_type" => "business",
                 "company_name" => "Manza Fixture Beneficiary spec",
                 "email" => "fixture-beneficiary-spec@example.com"
               })

      assert resp.status == 201
      assert resp.body["beneficiary_type"] == "business"
      assert resp.body["external_accounts"] == []
    end

    test "list_external_accounts returns a page of bank accounts" do
      client = CassetteReplay.replay_client(["beneficiaries/list_external_accounts"])

      assert {:ok, %Manza.Page{} = page} =
               Manza.Beneficiaries.list_external_accounts(
                 client,
                 fixture_id("MANZA_FIXTURE_CREATED_BENEFICIARY_ID")
               )

      assert hd(page.data)["id"] == fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")
      assert is_binary(hd(page.data)["account_number"])
    end

    test "get_external_account" do
      client = CassetteReplay.replay_client(["beneficiaries/get_external_account"])

      assert {:ok, resp} =
               Manza.Beneficiaries.get_external_account(
                 client,
                 fixture_id("MANZA_FIXTURE_CREATED_BENEFICIARY_ID"),
                 fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")
               )

      assert resp.body["id"] == fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")
      assert Map.has_key?(resp.body, "default")
    end

    # Recorded after the new-payee authorize: its signature trusted the payee.
    # Shares method + URI with get_external_account, so it loads on its own.
    test "get_external_account after a new-payee authorize is trusted" do
      client = CassetteReplay.replay_client(["beneficiaries/get_external_account_trusted"])

      assert {:ok, resp} =
               Manza.Beneficiaries.get_external_account(
                 client,
                 fixture_id("MANZA_FIXTURE_CREATED_BENEFICIARY_ID"),
                 fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")
               )

      assert resp.body["id"] == fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")
      assert resp.body["trusted"] == true
    end

    test "create_external_account" do
      client = CassetteReplay.replay_client(["beneficiaries/create_external_account"])

      assert {:ok, resp} =
               Manza.Beneficiaries.create_external_account(
                 client,
                 fixture_id("MANZA_FIXTURE_CREATED_BENEFICIARY_ID"),
                 %{
                   "account_number" => fixture_id("MANZA_FIXTURE_NEW_ACCOUNT_NUMBER"),
                   "name" => "Fixture Secondary Account"
                 }
               )

      assert resp.status == 201
      assert resp.body["name"] == "Fixture Secondary Account"
      assert resp.body["default"] == false
    end
  end

  describe "payee trust requests" do
    test "create files a pending trust request" do
      client = CassetteReplay.replay_client(["payee_trust_requests/create"])
      ext_id = fixture_id("MANZA_FIXTURE_EXTERNAL_ACCOUNT_ID")

      assert {:ok, resp} = Manza.PayeeTrustRequests.create(client, [ext_id])
      assert resp.status == 201
      assert resp.body["status"] == "pending"
      assert resp.body["external_account_ids"] == [ext_id]
    end

    test "get" do
      client = CassetteReplay.replay_client(["payee_trust_requests/get"])
      id = fixture_id("MANZA_FIXTURE_PAYEE_TRUST_REQUEST_ID")

      assert {:ok, resp} = Manza.PayeeTrustRequests.get(client, id)
      assert resp.body["id"] == id
      assert resp.body["resolved_at"] == nil
    end
  end
end
