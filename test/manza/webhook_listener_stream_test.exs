defmodule Manza.WebhookListenerStreamTest do
  # Mirror of manza-ruby's spec/manza/webhook_listener_stream_spec.rb: the
  # listen stream against a real local socket (test/support/sse_stub_server.ex).
  # The cassettes cannot hold server-sent events; only create and close have
  # cassettes (resources_test.exs).

  use ExUnit.Case, async: true

  alias Manza.ListenerClosed
  alias Manza.ListenerEvent
  alias Manza.Test.SseStubServer

  @moduletag timeout: 10_000

  @token_path "/api/webhook_listeners/stream/signed-token"
  @body_json ~s({"event":"payment_link.paid","event_id":"evt_1","data":{"id":"pl_1"}})
  @webhook_data %{
    "id" => "dlv_1",
    "event_type" => "payment_link.paid",
    "event_id" => "evt_1",
    "body" => @body_json
  }

  defp closed_frame,
    do: SseStubServer.frame(event: "listener_closed", data: %{id: "whl_1", reason: "closed"})

  defp webhook_frame(stream_id, overrides \\ %{}) do
    SseStubServer.frame(
      event: "webhook",
      id: stream_id,
      data: Map.merge(@webhook_data, overrides)
    )
  end

  defp client_for(server, opts \\ []) do
    Manza.new!(
      Keyword.merge([api_key: "sk_test_stream", base_url: SseStubServer.base_url(server)], opts)
    )
  end

  # Runs the stream, collecting what the callback saw. Waits are recorded,
  # never slept.
  defp run(server, opts \\ []) do
    test_pid = self()
    {url, opts} = Keyword.pop(opts, :url, @token_path)
    {client_opts, opts} = Keyword.pop(opts, :client, [])
    opts = Keyword.put_new(opts, :sleep, fn ms -> send(test_pid, {:slept, ms}) end)

    result =
      Manza.WebhookListeners.stream(
        client_for(server, client_opts),
        url,
        fn event -> send(test_pid, {:event, event}) end,
        opts
      )

    {result, collect(:event), collect(:slept)}
  end

  defp collect(tag) do
    receive do
      {^tag, value} -> [value | collect(tag)]
    after
      0 -> []
    end
  end

  test "yields webhook frames with the raw body, skipping heartbeats and other events" do
    server =
      SseStubServer.start([
        SseStubServer.stream([
          ": heartbeat\n\n",
          SseStubServer.frame(event: "pgbus:connected", data: %{queue: "whl_x"}),
          webhook_frame("41"),
          closed_frame()
        ])
      ])

    {result, events, _waits} = run(server)

    assert events == [
             %ListenerEvent{
               id: "dlv_1",
               event_type: "payment_link.paid",
               event_id: "evt_1",
               body: @body_json,
               stream_id: "41"
             },
             %ListenerClosed{id: "whl_1", reason: "closed"}
           ]

    assert result == {:ok, %ListenerClosed{id: "whl_1", reason: "closed"}}
  end

  test "sends the API key and asks for an event stream, with no Last-Event-ID on a fresh start" do
    server = SseStubServer.start([SseStubServer.stream([closed_frame()])])

    run(server, client: [api_version: "2026-11-13"])

    [request] = SseStubServer.requests(server)
    assert request.path == @token_path
    assert request.headers["authorization"] == "Bearer sk_test_stream"
    assert request.headers["accept"] == "text/event-stream"
    assert request.headers["manza-version"] == "2026-11-13"
    assert request.headers["accept-encoding"] == "identity"
    assert request.headers["user-agent"] == "manza-elixir/" <> Manza.version()
    refute Map.has_key?(request.headers, "last-event-id")
  end

  test "resumes after a given last_event_id" do
    server = SseStubServer.start([SseStubServer.stream([closed_frame()])])

    run(server, last_event_id: "17")

    assert [%{headers: %{"last-event-id" => "17"}}] = SseStubServer.requests(server)
  end

  test "yields each frame as it arrives, before the connection ends, even when split across writes" do
    test_pid = self()
    frame = webhook_frame("1")
    {head, tail} = String.split_at(frame, 20)

    server =
      SseStubServer.start([
        fn socket ->
          :gen_tcp.send(socket, SseStubServer.stream_header())
          :gen_tcp.send(socket, head)
          Process.sleep(50)
          :gen_tcp.send(socket, tail)
          send(test_pid, {:gate, self()})

          receive do
            :go -> :gen_tcp.send(socket, closed_frame())
          end
        end
      ])

    seen =
      Manza.WebhookListeners.stream(client_for(server), @token_path, fn event ->
        if match?(%ListenerEvent{}, event) do
          receive do
            {:gate, pid} -> send(pid, :go)
          end
        end

        send(test_pid, {:seen, event.__struct__})
      end)

    assert {:ok, %ListenerClosed{}} = seen
    assert collect(:seen) == [ListenerEvent, ListenerClosed]
  end

  test "returns the listener_closed frame and does not reconnect" do
    server = SseStubServer.start([SseStubServer.stream([closed_frame()])])

    {result, _events, waits} = run(server)

    assert result == {:ok, %ListenerClosed{id: "whl_1", reason: "closed"}}
    assert length(SseStubServer.requests(server)) == 1
    assert waits == []
  end

  test "reconnects after a drop with the last complete frame's id, re-delivering a frame cut off mid-way" do
    server =
      SseStubServer.start([
        SseStubServer.stream([webhook_frame("1"), "id: 2\nevent: webhook\ndata: {\"id\":"]),
        SseStubServer.stream([webhook_frame("2", %{"id" => "dlv_2"}), closed_frame()])
      ])

    {result, events, waits} = run(server)

    assert {:ok, %ListenerClosed{}} = result
    assert for(%ListenerEvent{stream_id: id} <- events, do: id) == ["1", "2"]

    assert Enum.map(SseStubServer.requests(server), & &1.headers["last-event-id"]) == [nil, "1"]
    # The first connection delivered a webhook, so the backoff stays at its start.
    assert waits == [500]
  end

  test "backs off, doubling, through drops, a 429's Retry-After and a 5xx once the stream has opened" do
    server =
      SseStubServer.start([
        SseStubServer.stream([": heartbeat\n\n"]),
        SseStubServer.stream([": heartbeat\n\n"]),
        SseStubServer.status(429,
          body: %{error: %{type: "rate_limit_error", message: "Slow down"}},
          headers: [{"Retry-After", "3"}]
        ),
        SseStubServer.status(503, body: %{error: %{message: "Unavailable"}}),
        SseStubServer.stream([closed_frame()])
      ])

    {result, _events, waits} = run(server)

    assert {:ok, %ListenerClosed{}} = result
    # A connection that drops at once, with no webhook, does not reset it.
    assert waits == [500, 1_000, 3_000, 4_000]
    assert length(SseStubServer.requests(server)) == 5
  end

  test "returns the mapped error when the first connect is refused, without retrying" do
    server =
      SseStubServer.start([
        SseStubServer.status(403,
          body: %{error: %{type: "forbidden_error", message: "Stream refused"}}
        )
      ])

    {result, _events, waits} = run(server)

    assert {:error, %Manza.Error{kind: :forbidden, status: 403, message: "Stream refused"}} =
             result

    assert length(SseStubServer.requests(server)) == 1
    assert waits == []
  end

  test "returns the mapped error when a 429 refuses the first connect, without retrying" do
    server =
      SseStubServer.start([
        SseStubServer.status(429,
          body: %{error: %{type: "rate_limit_error", message: "Slow down"}},
          headers: [{"Retry-After", "3"}]
        )
      ])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.Error{kind: :rate_limit, retry_after: 3}} = result
    assert length(SseStubServer.requests(server)) == 1
  end

  test "returns the mapped error when a reconnect is refused" do
    server =
      SseStubServer.start([
        SseStubServer.stream([webhook_frame("1")]),
        SseStubServer.status(404,
          body: %{error: %{type: "not_found_error", message: "Not found"}}
        )
      ])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.Error{kind: :not_found}} = result
  end

  test "returns a connection error when the first connect fails" do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :gen_tcp.close(listen)
    client = Manza.new!(api_key: "sk_test_stream", base_url: "http://127.0.0.1:#{port}")

    assert {:error, %Manza.ConnectionError{}} =
             Manza.WebhookListeners.stream(client, @token_path, fn _event -> :ok end)
  end

  # The HTTP stack must never re-send the request by itself: a re-sent GET
  # would drop Last-Event-ID and the backoff, and repeat frames.
  test "never lets the HTTP client re-send the request on its own" do
    hang_up = fn _socket -> :ok end
    server = SseStubServer.start([hang_up, hang_up])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.ConnectionError{}} = result
    assert length(SseStubServer.requests(server)) == 1
  end

  test "refuses a 2xx that is not an event stream, without retrying" do
    server = SseStubServer.start([SseStubServer.status(200, body: %{ok: true})])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.Error{status: 200, kind: :api, message: message}} = result
    assert message =~ "not text/event-stream"
    assert length(SseStubServer.requests(server)) == 1
  end

  test "never follows a redirect" do
    server =
      SseStubServer.start([
        SseStubServer.status(302, headers: [{"Location", "https://elsewhere.example/stream"}])
      ])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.Error{status: 302}} = result
    assert length(SseStubServer.requests(server)) == 1
  end

  test "returns an error on a webhook frame without a body" do
    server =
      SseStubServer.start([
        SseStubServer.stream([
          SseStubServer.frame(event: "webhook", id: "9", data: Map.delete(@webhook_data, "body"))
        ])
      ])

    {result, events, _waits} = run(server)

    assert {:error, %Manza.Error{message: ~s(malformed webhook frame "9") <> _rest}} = result
    assert events == []
  end

  test "accepts an absolute stream_url on the API host" do
    server = SseStubServer.start([SseStubServer.stream([closed_frame()])])

    run(server, url: SseStubServer.base_url(server) <> @token_path)

    assert [%{path: @token_path}] = SseStubServer.requests(server)
  end

  test "returns an error on a webhook frame with an empty body" do
    server =
      SseStubServer.start([
        SseStubServer.stream([
          SseStubServer.frame(event: "webhook", id: "9", data: Map.put(@webhook_data, "body", ""))
        ])
      ])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.Error{message: ~s(malformed webhook frame "9") <> _rest}} = result
  end

  test "returns an error on a listener_closed frame whose data is not JSON" do
    server =
      SseStubServer.start([
        SseStubServer.stream([SseStubServer.frame(event: "listener_closed", data: "not json")])
      ])

    {result, _events, _waits} = run(server)

    assert {:error, %Manza.Error{message: "malformed frame" <> _rest}} = result
  end

  test "refuses a stream_url with only a query" do
    server = SseStubServer.start([])

    for url <- ["https://elsewhere.example?token=1", "?token=1"] do
      assert {{:error, %Manza.ConfigurationError{}}, [], []} = run(server, url: url)
    end

    assert SseStubServer.requests(server) == []
  end

  test "reads an absolute stream_url's path on the API host, never sending the key to its host" do
    server = SseStubServer.start([SseStubServer.stream([closed_frame()])])

    run(server, url: "https://elsewhere.example#{@token_path}?resume=1")

    assert [request] = SseStubServer.requests(server)
    assert request.path == "#{@token_path}?resume=1"
    assert request.headers["authorization"] == "Bearer sk_test_stream"
  end

  test "keeps a protocol-relative stream_url on the API host" do
    server = SseStubServer.start([SseStubServer.stream([closed_frame()])])

    run(server, url: "//elsewhere.example#{@token_path}")

    assert [%{path: @token_path}] = SseStubServer.requests(server)
  end

  test "refuses a stream_url without a path" do
    server = SseStubServer.start([])

    for url <- ["https://elsewhere.example", "", nil] do
      assert {{:error, %Manza.ConfigurationError{}}, [], []} = run(server, url: url)
    end

    assert SseStubServer.requests(server) == []
  end

  test "lets an exception from the callback propagate as it is, without reconnecting" do
    server = SseStubServer.start([SseStubServer.stream([webhook_frame("1")])])

    assert_raise RuntimeError, "local forward failed", fn ->
      Manza.WebhookListeners.stream(client_for(server), @token_path, fn _event ->
        raise "local forward failed"
      end)
    end

    assert length(SseStubServer.requests(server)) == 1
  end
end
