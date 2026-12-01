defmodule Manza.WebhookEvents do
  @moduledoc """
  Webhook event type names, for `Manza.WebhookEndpoints.create/2`'s
  `"events"`, `Manza.WebhookListeners.create/2`'s `:events` and matching a
  delivery's `event_type` (the `event` of its payload).

  The API adds events over time: treat `event_type` as an open string and
  ignore names you do not handle.

  The reversal events: a payment link's or checkout session's card payment
  was refunded, charged back, or (South Africa only) disputed. `data` carries
  `payment_link` or `checkout_session`, `card_topup_id` and `reversal` (see
  `Manza.Reversal`). Each is sent only to an endpoint subscribed to it by
  name.
  """

  @doc ~s[`"payment_link.refunded"`.]
  @spec payment_link_refunded() :: String.t()
  def payment_link_refunded, do: "payment_link.refunded"

  @doc ~s[`"payment_link.charged_back"`.]
  @spec payment_link_charged_back() :: String.t()
  def payment_link_charged_back, do: "payment_link.charged_back"

  @doc ~s[`"payment_link.dispute_opened"` (South Africa only).]
  @spec payment_link_dispute_opened() :: String.t()
  def payment_link_dispute_opened, do: "payment_link.dispute_opened"

  @doc ~s[`"checkout_session.refunded"`.]
  @spec checkout_session_refunded() :: String.t()
  def checkout_session_refunded, do: "checkout_session.refunded"

  @doc ~s[`"checkout_session.charged_back"`.]
  @spec checkout_session_charged_back() :: String.t()
  def checkout_session_charged_back, do: "checkout_session.charged_back"

  @doc ~s[`"checkout_session.dispute_opened"` (South Africa only).]
  @spec checkout_session_dispute_opened() :: String.t()
  def checkout_session_dispute_opened, do: "checkout_session.dispute_opened"
end

defmodule Manza.Reversal do
  @moduledoc """
  A refund or chargeback on a card payment: the `reversal` of a reversal
  webhook and each entry of a checkout session's `transaction.reversals`.

  Fields: `id`, `kind`, `status`, `amount` (a decimal string),
  `currency_code`, `occurred_at`, `completed_at` (`nil` while pending) and
  `resolution` (`nil` until resolved). `kind`, `status` and `resolution` are
  open strings: these functions name the values known today, and the API may
  send others.
  """

  @doc ~s[`kind` `"refund"`.]
  @spec kind_refund() :: String.t()
  def kind_refund, do: "refund"

  @doc ~s[`kind` `"chargeback"`.]
  @spec kind_chargeback() :: String.t()
  def kind_chargeback, do: "chargeback"

  @doc ~s[`status` `"pending"`.]
  @spec status_pending() :: String.t()
  def status_pending, do: "pending"

  @doc ~s[`status` `"completed"`.]
  @spec status_completed() :: String.t()
  def status_completed, do: "completed"

  @doc ~s[`status` `"cancelled"`.]
  @spec status_cancelled() :: String.t()
  def status_cancelled, do: "cancelled"

  @doc ~s[`resolution` `"won"`: a chargeback the merchant won (its status is cancelled).]
  @spec resolution_won() :: String.t()
  def resolution_won, do: "won"
end
