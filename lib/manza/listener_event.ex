defmodule Manza.ListenerEvent do
  @moduledoc """
  One `webhook` frame of a listen session's stream (beta).

  `id` is the delivery id, `body` the exact JSON text to forward (never
  re-encode it: a signature covers these bytes), and `stream_id` the frame's
  server-sent event id, which `Manza.WebhookListeners.stream/4`'s
  `:last_event_id` resumes after.
  """

  @enforce_keys [:id, :event_type, :event_id, :body, :stream_id]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: String.t(),
          event_type: String.t(),
          event_id: String.t(),
          body: String.t(),
          stream_id: String.t() | nil
        }
end

defmodule Manza.ListenerClosed do
  @moduledoc """
  The `listener_closed` frame that ends a listen session's stream (beta).
  `reason` is an open string: `"closed"`, `"revoked"` or `"key_changed"`
  today.
  """

  defstruct [:id, :reason]

  @type t :: %__MODULE__{id: String.t() | nil, reason: String.t() | nil}
end
