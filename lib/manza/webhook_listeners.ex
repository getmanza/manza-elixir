defmodule Manza.WebhookListeners do
  @moduledoc """
  Listen sessions (beta): a copy of the entity's webhook events (and, with
  `authorizer: true`, its transfer-authorization challenges) streamed to a
  local tool over server-sent events, with no public endpoint. The server
  sends bodies unsigned: sign each one when you forward it, with the
  session's `signing_secret` (`Manza.Webhook.sign/3`).

      {:ok, %{body: listener}} = Manza.WebhookListeners.create(client, events: ["payment_link.paid"])

      Manza.WebhookListeners.stream(client, listener, fn
        %Manza.ListenerEvent{body: body} -> forward(body, listener["signing_secret"])
        %Manza.ListenerClosed{} -> :ok
      end)

      Manza.WebhookListeners.close(client, listener["id"])

  Needs the `webhook_listeners:write` scope (`scope/0`). Beta: the API may
  change this surface in a minor release.
  """

  alias Manza.Client

  @scope "webhook_listeners:write"

  @doc ~s[The API key scope every listen call needs: `"webhook_listeners:write"`.]
  @spec scope() :: String.t()
  def scope, do: @scope

  @doc """
  Calls `POST /api/webhook_listeners`.

  201 `%{"id", "events", "authorizer", "expires_at", "stream_url",
  "signing_secret"}`. The session lasts 12 hours; `signing_secret` is the
  key's listen secret, the same on every session of that key. An unknown
  event or an eleventh open session (an entity holds at most 10) returns a `:validation` error (`param`
  `"events"`), more than 10 creates a minute a `:rate_limit` error, and a
  missing scope a `:forbidden` error (`type` `"insufficient_scope"`).

  ## Options

    * `:events` — event names to receive; empty (the default) means every
      subscribable event.
    * `:authorizer` — `true` also mirrors each
      `payment.authorization_requested` challenge and needs
      `transfers:authorize` on the same key (default `false`).
  """
  @spec create(Client.t(), keyword()) :: {:ok, Manza.Response.t()} | {:error, Exception.t()}
  def create(client, opts \\ []) do
    Client.post(client, "api/webhook_listeners", %{
      "events" => List.wrap(Keyword.get(opts, :events, [])),
      "authorizer" => Keyword.get(opts, :authorizer, false)
    })
  end

  @doc """
  Calls `DELETE /api/webhook_listeners/:id`.

  Closes the session (204); an open stream gets a final `listener_closed`
  frame. Another key's session returns a `:not_found` error.
  """
  @spec close(Client.t(), String.t()) :: {:ok, Manza.Response.t()} | {:error, Exception.t()}
  def close(client, id) do
    Client.delete(client, Client.encode_path(["api/webhook_listeners", id]))
  end

  @doc """
  Reads the session's server-sent event stream (`GET stream_url`), calling
  `fun` with a `Manza.ListenerEvent` per webhook (its `body` the exact JSON
  text to forward), then with the `Manza.ListenerClosed` that ends the stream
  when the session is closed, revoked or its key changed. Returns
  `{:ok, %Manza.ListenerClosed{}}`.

  `listener` is the create response (its body map or the `Manza.Response`),
  or its `stream_url`.

  A dropped connection is reopened with `Last-Event-ID`, backing off from
  0.5s to 10s (at least a 429's `Retry-After`), so no frame the server still
  keeps (about 5 minutes) is lost or repeated. A 429, a 5xx or a transport
  error after the stream first opened is retried. Returns, ending the stream:

    * `{:error, %Manza.Error{}}` for a refused connect, with the kind of its
      status: `:forbidden` for a 403 (how the API refuses a connect, a
      reconnect to an expired or closed session included: create a new one),
      `:not_found`, `:authentication`, and on the first connect also
      `:rate_limit` or `:server`; a 3xx (never followed) is `:api`;
    * `{:error, %Manza.ConnectionError{}}` when the first connect fails;
    * `{:error, %Manza.Error{kind: :api}}` for a 2xx that is not
      `text/event-stream`, a webhook frame without a non-empty `id`,
      `event_type`, `event_id` and `body`, or a `listener_closed` frame whose
      data is not a JSON object;
    * `{:error, %Manza.ConfigurationError{}}`, before any request, when
      `stream_url` is blank or has no path.

  The stream is always read on the client's base URL: an absolute
  `stream_url` gives only its path and query, so the API key never leaves
  the API host (staging answers with a legacy host). An exception raised by
  `fun` propagates as it is. The stream runs in the calling process.

  ## Options

    * `:last_event_id` — resume after a `Manza.ListenerEvent`'s `stream_id`
      seen earlier.
    * `:sleep` — the function that waits between reconnects, given
      milliseconds (default `Process.sleep/1`).
  """
  @spec stream(
          Client.t(),
          map() | Manza.Response.t() | String.t(),
          (Manza.ListenerEvent.t() | Manza.ListenerClosed.t() -> any()),
          keyword()
        ) :: {:ok, Manza.ListenerClosed.t()} | {:error, Exception.t()}
  def stream(%Client{} = client, listener, fun, opts \\ []) when is_function(fun, 1) do
    Manza.WebhookListenerStream.run(client, stream_url_of(listener), fun, opts)
  end

  defp stream_url_of(%Manza.Response{body: body}), do: stream_url_of(body)

  defp stream_url_of(%{} = listener),
    do: Map.get(listener, "stream_url") || Map.get(listener, :stream_url)

  defp stream_url_of(url), do: url
end
