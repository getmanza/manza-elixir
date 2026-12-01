defmodule Manza.WebhookDeliveries do
  @moduledoc """
  The deliveries of webhooks to an endpoint, and their retries. A row carries
  `id`, `endpoint_id`, `event_type`, `event_id` (`nil` when the payload has
  none), `status`, `attempts`, `max_attempts`, `response_code`,
  `response_time_ms`, `next_attempt_at` (pending only), `last_attempted_at`,
  `completed_at` and `created_at`.
  """

  alias Manza.Client

  @statuses ~w(pending succeeded failed)

  @doc "The delivery `status` values."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc """
  Calls `GET /api/webhook_endpoints/:endpoint_id/deliveries`.

  A deleted endpoint returns a `:not_found` error. Needs
  `webhook_endpoints:read`.

  ## Options

    * `:status` — `"failed"`, `"pending"` or `"succeeded"`; any other returns
      a 400 `:validation` error with `param` `"status"`.
    * `:limit` — page size (1..100, default 100).
    * `:cursor` — pagination cursor.
  """
  @spec list(Client.t(), String.t(), keyword()) ::
          {:ok, Manza.Page.t()} | {:error, Exception.t()}
  def list(client, endpoint_id, opts \\ []) do
    Client.list_page(
      client,
      Client.encode_path(["api/webhook_endpoints", endpoint_id, "deliveries"]),
      Client.query_filters(opts, [:status]),
      opts
    )
  end

  @doc """
  Calls `GET /api/webhook_deliveries/:id`.

  The row plus `payload` (the JSON sent; `nil` for a
  `payment.authorization_requested` delivery unless the key holds
  `transfers:authorize`) and `response_body`.
  """
  @spec get(Client.t(), String.t()) :: {:ok, Manza.Response.t()} | {:error, Exception.t()}
  def get(client, id) do
    Client.get(client, Client.encode_path(["api/webhook_deliveries", id]))
  end

  @doc """
  Calls `POST /api/webhook_deliveries/:id/retry`.

  Queues one more attempt of a failed delivery: 202
  `%{"delivery_id" => id, "status" => "queued"}`. A delivery that is not
  failed, whose endpoint is disabled, or whose transfer-authorization
  challenge can no longer be answered returns a 422 `:validation` error with
  `type` `"state_error"`, the reason in its message. Needs
  `webhook_endpoints:write`.
  """
  @spec retry(Client.t(), String.t()) :: {:ok, Manza.Response.t()} | {:error, Exception.t()}
  def retry(client, id) do
    Client.post(client, Client.encode_path(["api/webhook_deliveries", id, "retry"]))
  end
end
