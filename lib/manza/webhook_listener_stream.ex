defmodule Manza.WebhookListenerStream do
  @moduledoc false
  # Reads a listen session's server-sent event stream (beta). Called by
  # Manza.WebhookListeners.stream/4; see there for the contract. Mirrors
  # manza-ruby's Manza::WebhookListenerStream.

  alias Manza.Client
  alias Manza.ListenerClosed
  alias Manza.ListenerEvent

  # Reconnect backoff (milliseconds): doubles from the initial value up to the
  # max, and resets after a connection delivered a webhook or stayed up for
  # the max.
  @backoff_initial 500
  @backoff_max 10_000
  # The server sends a heartbeat comment every 15 seconds: a connection silent
  # for this long is dead, and is reopened with Last-Event-ID.
  @read_timeout 60_000
  @connect_timeout 10_000

  @spec run(Client.t(), term(), (term() -> any()), keyword()) ::
          {:ok, ListenerClosed.t()} | {:error, Exception.t()}
  def run(%Client{} = client, stream_url, fun, opts) do
    with {:ok, url} <- target_url(client, stream_url) do
      state = %{
        client: client,
        url: url,
        fun: fun,
        sleep: Keyword.get(opts, :sleep, &Process.sleep/1),
        last_id: opts[:last_event_id],
        opened: false
      }

      loop(state, @backoff_initial)
    end
  end

  defp loop(state, backoff) do
    case read_connection(state) do
      {:closed, closed} ->
        {:ok, closed}

      # Only a healthy connection resets the backoff: one that opens and drops
      # at once is retried more slowly each time.
      {:dropped, state, delivered?, connected_at} ->
        healthy? = delivered? or now() - connected_at >= @backoff_max
        backoff = if healthy?, do: @backoff_initial, else: backoff
        reconnect(state, backoff, backoff)

      {:retryable, %{opened: true} = state, error} ->
        reconnect(state, backoff, wait_for(error, backoff))

      {:retryable, _state, error} ->
        {:error, error}

      {:error, error} ->
        {:error, error}
    end
  end

  defp reconnect(state, backoff, wait) do
    state.sleep.(wait)
    loop(state, min(backoff * 2, @backoff_max))
  end

  defp wait_for(%Manza.Error{kind: :rate_limit, retry_after: seconds}, wait)
       when is_integer(seconds) and seconds > 0,
       do: max(wait, seconds * 1_000)

  defp wait_for(_error, wait), do: wait

  # One connection. A redirect is never followed (it could carry the key
  # elsewhere), the HTTP stack never retries or re-sends on its own (a re-sent
  # GET would drop Last-Event-ID and repeat frames), and the body is never
  # decompressed (a decoder would buffer the stream).
  defp read_connection(state) do
    request =
      Req.new(
        method: :get,
        url: state.url,
        headers: headers(state),
        into: :self,
        redirect: false,
        retry: false,
        compressed: false,
        decode_body: false,
        receive_timeout: @read_timeout,
        connect_options: [timeout: min(state.client.timeout, @connect_timeout)]
      )

    case Req.request(request) do
      {:ok, %Req.Response{status: status} = response} when status in 200..299 ->
        open(state, response)

      {:ok, %Req.Response{} = response} ->
        refused(state, response)

      {:error, exception} ->
        {:retryable, state,
         %Manza.ConnectionError{
           message: "Stream connection failed: " <> Exception.message(exception),
           reason: exception
         }}
    end
  end

  defp open(state, response) do
    if event_stream?(response) do
      state = %{state | opened: true}

      try do
        consume(state, response, new_parser(state.last_id), false, now())
      after
        Req.cancel_async_response(response)
      end
    else
      Req.cancel_async_response(response)
      content_type = response |> Req.Response.get_header("content-type") |> List.first()

      # Not a connection error: a misrouted answer is not retried.
      {:error,
       %Manza.Error{
         status: response.status,
         kind: :api,
         message:
           "Stream answered #{response.status} with Content-Type #{inspect(content_type)}, not text/event-stream"
       }}
    end
  end

  defp refused(state, response) do
    body =
      try do
        read_all(response, "")
      after
        Req.cancel_async_response(response)
      end

    error = Manza.Error.from_response(response.status, response.headers, parse_json(body))

    if error.kind in [:rate_limit, :server],
      do: {:retryable, state, error},
      else: {:error, error}
  end

  defp consume(state, response, parser, delivered?, connected_at) do
    %Req.Response.Async{ref: ref} = response.body

    receive do
      {^ref, _payload} = message ->
        case Req.parse_message(response, message) do
          {:ok, chunks} ->
            handle_chunks(chunks, state, response, parser, delivered?, connected_at)

          {:error, _reason} ->
            {:dropped, %{state | last_id: parser.last_id}, delivered?, connected_at}

          # A message on this ref Req does not recognise: skip it.
          :unknown ->
            consume(state, response, parser, delivered?, connected_at)
        end
    after
      @read_timeout ->
        {:dropped, %{state | last_id: parser.last_id}, delivered?, connected_at}
    end
  end

  defp handle_chunks([], state, response, parser, delivered?, connected_at),
    do: consume(state, response, parser, delivered?, connected_at)

  defp handle_chunks([{:data, data} | rest], state, response, parser, delivered?, connected_at) do
    {items, parser, error} = feed(parser, data)

    case dispatch(items, state.fun, delivered?) do
      {:closed, closed} ->
        {:closed, closed}

      {:cont, _delivered?} when error != nil ->
        {:error, error}

      {:cont, delivered?} ->
        handle_chunks(rest, state, response, parser, delivered?, connected_at)
    end
  end

  defp handle_chunks([:done | _rest], state, _response, parser, delivered?, connected_at),
    do: {:dropped, %{state | last_id: parser.last_id}, delivered?, connected_at}

  defp handle_chunks([_other | rest], state, response, parser, delivered?, connected_at),
    do: handle_chunks(rest, state, response, parser, delivered?, connected_at)

  defp dispatch([], _fun, delivered?), do: {:cont, delivered?}

  defp dispatch([%ListenerClosed{} = closed | _rest], fun, _delivered?) do
    fun.(closed)
    {:closed, closed}
  end

  defp dispatch([%ListenerEvent{} = event | rest], fun, _delivered?) do
    fun.(event)
    dispatch(rest, fun, true)
  end

  defp read_all(response, acc) do
    %Req.Response.Async{ref: ref} = response.body

    receive do
      {^ref, _payload} = message ->
        case Req.parse_message(response, message) do
          {:ok, chunks} ->
            if :done in chunks,
              do: acc <> data_of(chunks),
              else: read_all(response, acc <> data_of(chunks))

          {:error, _reason} ->
            acc

          :unknown ->
            read_all(response, acc)
        end
    after
      @read_timeout -> acc
    end
  end

  defp data_of(chunks), do: for({:data, data} <- chunks, into: "", do: data)

  defp event_stream?(response) do
    media_type =
      response
      |> Req.Response.get_header("content-type")
      |> List.first("")
      |> String.split(";")
      |> hd()
      |> String.trim()
      |> String.downcase()

    media_type == "text/event-stream"
  end

  defp headers(state) do
    [
      {"authorization", "Bearer " <> state.client.api_key},
      {"user-agent", "manza-elixir/" <> Manza.version()},
      {"accept", "text/event-stream"},
      {"cache-control", "no-cache"},
      {"accept-encoding", "identity"}
    ]
    |> then(fn h ->
      if state.client.api_version,
        do: h ++ [{"manza-version", state.client.api_version}],
        else: h
    end)
    |> then(fn h -> if state.last_id, do: h ++ [{"last-event-id", state.last_id}], else: h end)
  end

  # The stream_url's path and query on the client's base URL. An absolute (or
  # protocol-relative) stream_url's own scheme and host are ignored, so the
  # API key never leaves the API host: staging answers with a legacy host
  # (staging.zazu.ma) while clients talk to ma.manza.dev, the same app.
  defp target_url(client, stream_url) when is_binary(stream_url) and stream_url != "" do
    case URI.new(stream_url) do
      {:ok, %URI{path: path, query: query}} ->
        case String.trim_leading(path || "", "/") do
          "" ->
            configuration_error("webhook listener stream_url has no path")

          path ->
            query = if query in [nil, ""], do: "", else: "?" <> query
            {:ok, client.base_url <> "/" <> path <> query}
        end

      {:error, _part} ->
        configuration_error("webhook listener stream_url is not a URL")
    end
  end

  defp target_url(_client, _stream_url),
    do: configuration_error("webhook listener has no stream_url")

  defp configuration_error(message), do: {:error, %Manza.ConfigurationError{message: message}}

  defp parse_json(""), do: %{}

  defp parse_json(raw) do
    case Jason.decode(raw) do
      {:ok, parsed} -> parsed
      {:error, _reason} -> %{}
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  # --- Server-sent event parsing ---------------------------------------------
  #
  # last_id advances only once a frame is complete, so a drop mid-frame
  # re-delivers it. Comments (heartbeats) and events other than webhook and
  # listener_closed are skipped.

  defp new_parser(last_id), do: %{buffer: "", last_id: last_id, event: nil, data: [], id: nil}

  # Returns the items of the complete frames in `chunk`, the parser, and the
  # error of a malformed frame (which ends the stream) or nil.
  defp feed(parser, chunk), do: lines(%{parser | buffer: parser.buffer <> chunk}, [])

  defp lines(parser, items) do
    case :binary.split(parser.buffer, "\n") do
      [line, rest] ->
        parser = %{parser | buffer: rest}

        case String.trim_trailing(line, "\r") do
          "" ->
            case frame(parser) do
              {:ok, nil, parser} -> lines(parser, items)
              {:ok, item, parser} -> lines(parser, [item | items])
              {:error, error} -> {Enum.reverse(items), parser, error}
            end

          line ->
            lines(field(parser, line), items)
        end

      [_incomplete] ->
        {Enum.reverse(items), parser, nil}
    end
  end

  defp field(parser, ":" <> _comment), do: parser

  defp field(parser, line) do
    {name, value} =
      case String.split(line, ":", parts: 2) do
        [name, " " <> value] -> {name, value}
        [name, value] -> {name, value}
        [name] -> {name, ""}
      end

    case name do
      "event" -> %{parser | event: value}
      "data" -> %{parser | data: [value | parser.data]}
      "id" -> if String.contains?(value, <<0>>), do: parser, else: %{parser | id: value}
      _other -> parser
    end
  end

  # A frame without its own id line carries the last one (the SSE
  # last-event-ID rule).
  defp frame(parser) do
    stream_id = parser.id || parser.last_id
    data = parser.data |> Enum.reverse() |> Enum.join("\n")
    reset = %{parser | last_id: stream_id, event: nil, data: [], id: nil}

    result =
      case parser.event do
        "webhook" -> webhook_event(data, stream_id)
        "listener_closed" -> listener_closed(data)
        _other -> {:ok, nil}
      end

    case result do
      {:ok, item} -> {:ok, item, reset}
      {:error, error} -> {:error, error}
    end
  end

  # A frame without a body would be forwarded as an empty POST.
  defp webhook_event(data, stream_id) do
    with {:ok, frame} <- parse_data(data) do
      fields = Enum.map(~w(id event_type event_id body), &frame[&1])

      if Enum.all?(fields, &(is_binary(&1) and &1 != "")) do
        [id, event_type, event_id, body] = fields

        {:ok,
         %ListenerEvent{
           id: id,
           event_type: event_type,
           event_id: event_id,
           body: body,
           stream_id: stream_id
         }}
      else
        malformed(
          "malformed webhook frame #{inspect(stream_id)}: missing id, event_type, event_id or body"
        )
      end
    end
  end

  defp listener_closed(data) do
    with {:ok, frame} <- parse_data(data) do
      {:ok, %ListenerClosed{id: frame["id"], reason: frame["reason"]}}
    end
  end

  defp parse_data(data) do
    case Jason.decode(data) do
      {:ok, %{} = frame} -> {:ok, frame}
      {:ok, _other} -> malformed("malformed frame: data is not a JSON object")
      {:error, error} -> malformed("malformed frame: " <> Exception.message(error))
    end
  end

  defp malformed(message), do: {:error, %Manza.Error{status: 200, kind: :api, message: message}}
end
