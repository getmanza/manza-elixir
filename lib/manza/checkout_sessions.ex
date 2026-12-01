defmodule Manza.CheckoutSessions do
  @moduledoc """
  One-off hosted checkout sessions. No list, update, or delete; sessions are
  created and inspected by id.

  Responses carry `reversed_amount` (a decimal string: what refunds and
  chargebacks took back) and, once paid, the paying `transaction`, whose
  `reversals` field lists each refund or chargeback (see `Manza.Reversal`).
  """

  alias Manza.Client

  @doc """
  Calls `POST /api/checkout_sessions`.

  Required attributes: `account_id`, `amount`, `success_url`. Optional:
  `customer_name`, `collect_billing_address` and `billing_address`.

  The response gains `settled_at` and `transaction`, and the session `status`
  can be `"clearing"` while the payment settles.
  """
  @spec create(Client.t(), map()) :: {:ok, Manza.Response.t()} | {:error, Exception.t()}
  def create(client, attributes) do
    Client.post(client, "api/checkout_sessions", attributes)
  end

  @doc "Calls `GET /api/checkout_sessions/:id`."
  @spec get(Client.t(), String.t()) :: {:ok, Manza.Response.t()} | {:error, Exception.t()}
  def get(client, id) do
    Client.get(client, Client.encode_path(["api/checkout_sessions", id]))
  end
end
