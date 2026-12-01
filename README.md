# manza-elixir

Elixir SDK for the [Manza](https://get-manza.com) API.

```elixir
# mix.exs
def deps do
  [
    {:manza, github: "getmanza/manza-elixir"}
  ]
end
```

```elixir
{:ok, client} = Manza.new(api_key: System.fetch_env!("MANZA_API_KEY"))

{:ok, entity} = Manza.Entity.get(client)

{:ok, page} = Manza.Accounts.list(client)

for account <- page.data do
  IO.puts("#{account["id"]} #{account["name"]}")
end

# Initiate a transfer. Creating it never executes it: it goes to your
# enrolled transfer authorizer or to your workspace's in-app approvers.
{:ok, draft} =
  Manza.Payments.create(client, %{
    "account_id" => account_id,
    "beneficiary_id" => beneficiary_id,
    "amount" => "150.00",
    "payment_reference" => "INV-000042"
  })
```

## Hosts

The default base URL is production Morocco, `https://ma.manza.finance`. For
South Africa pass `base_url: "https://za.manza.finance"` (or set
`MANZA_BASE_URL`). The replay cassettes are recorded against
`https://ma.manza.dev`.

## Environment variables

`MANZA_API_KEY`, `MANZA_BASE_URL` and `MANZA_API_VERSION` are read when the
matching option is not passed. The old `ZAZU_API_KEY`, `ZAZU_BASE_URL` and
`ZAZU_API_VERSION` names still work as a fallback (until a later major
release) and log a one-time deprecation warning per variable.

`api_version:` (or `MANZA_API_VERSION`) pins the `Manza-Version` header.
Unpinned, the API answers with its current version. manza 2.x signs transfer
authorizations v2, which the API verifies for unpinned requests and requests
pinned to `2026-11-13` or later; a client pinned to `2026-03-27` must stay on
manza 1.x.

## Resources

| Module | Calls |
|---|---|
| `Manza.Entity` | `get/1` |
| `Manza.Accounts` | `list/2`, `get/2`, `list_transactions/3`, `get_transaction/3` |
| `Manza.Customers` | `list/2`, `get/2`, `create/2`, `update/3`, `delete/2` |
| `Manza.Invoices` | list, get, create, update (`"account_id"` required on create; `"generate_payment_link"` on both), send, mark as paid, cancel, credit note, delete |
| `Manza.PaymentLinks` | `list/2`, `get/2`, `create/2`, `cancel/2` |
| `Manza.CheckoutSessions` | `create/2`, `get/2` |
| `Manza.WebhookEndpoints` | CRUD, enable/disable, test, regenerate secret, `retry_failed/2` (202 `%{"status" => "queued", "count" => n}`: failed deliveries of the last 7 days) |
| `Manza.WebhookDeliveries` | `list/3` (an endpoint's deliveries; `:status` `failed`, `pending` or `succeeded`), `get/2` (adds `payload` and `response_body`), `retry/2` (202 `%{"delivery_id" => id, "status" => "queued"}`; a delivery that has not failed is a `:validation` error, `state_error`) |
| `Manza.WebhookListeners` (beta) | `create/2`, `close/2`, `stream/4`: listen sessions, below |
| `Manza.Beneficiaries` | `list/2`, `get/2`, `create/2`, `list_external_accounts/3`, `get_external_account/3` (`"trusted"` once a trusted payee), `create_external_account/3` |
| `Manza.PayeeTrustRequests` | `create/2` (`external_account_ids`), `get/2` |
| `Manza.Payments` | `create/2` (optional `"transfer_method"`: `eft`/`rtc` in South Africa, `standard`/`instant` in Morocco), `get/2` (`"authorization"`: `"status"`, `"refusal_reason"`), `authorize/4`, `decline/4` |
| `Manza.TransferAuthorizer` | `get/1`: `status`, `suspension_reason`, limits, `daily_authorized_total`, `trust_new_payees`, `new_payee_limit`; `:not_found` when none is enrolled |
| `Manza.Webhook` | `construct_event/4`, `construct_event!/4`, `verify?/5`, `sign/3` (pure, no HTTP) |

`Manza.TransferDrafts` is a deprecated alias of `Manza.Payments`, kept until a
later major release: same functions, and it calls `/api/payments` too.

```elixir
# An invoice is paid into one of your accounts; ask for a card payment link,
# made from that account when the invoice is approved (payment_links:write).
Manza.Invoices.create(client, %{
  "customer_id" => customer_id,
  "account_id" => account_id,
  "currency_code" => "MAD",
  "issue_date" => "2026-11-14",
  "due_date" => "2026-12-14",
  "generate_payment_link" => true,
  "items" => [%{"description" => "Consulting", "quantity" => 10, "unit_price" => "150.00"}]
})

Manza.Invoices.update(client, invoice_id, %{"account_id" => account_id, "generate_payment_link" => false})
```

`event_type` is an open string. `Manza.WebhookEvents` names the reversal events
(`payment_link_refunded/0`, `checkout_session_charged_back/0`, …; the
`*_dispute_opened` ones are South Africa only, and every one is sent only to an
endpoint that subscribes to it by name). Their `data.reversal`, and each entry of a
checkout session's `transaction.reversals` (once paid; an unpaid session's
`transaction` is `nil`), carries open-string `kind`, `status` and `resolution`, with
the values known today in `Manza.Reversal`. Payment links and checkout sessions carry
`reversed_amount`.

## Listen sessions (beta)

A copy of the entity's webhook events streamed to a local tool, with no public endpoint
(what `manza listen` uses). Needs the `webhook_listeners:write` scope
(`Manza.WebhookListeners.scope/0`); `authorizer: true` also mirrors
transfer-authorization challenges and needs `transfers:authorize`. Beta: this surface
may change in a minor release.

```elixir
# [] = every event; a 12h session
{:ok, %{body: listener}} = Manza.WebhookListeners.create(client, events: ["payment_link.paid"])

{:ok, %Manza.ListenerClosed{}} =
  Manza.WebhookListeners.stream(client, listener, fn
    # id (delivery), event_type, event_id, body (the exact JSON text), stream_id
    %Manza.ListenerEvent{body: body} ->
      timestamp = System.system_time(:second)
      signature = Manza.Webhook.sign(body, timestamp, listener["signing_secret"])
      # POST body to the local server with X-Manza-Signature / X-Manza-Timestamp

    # reason: closed, revoked or key_changed; the stream ends here
    %Manza.ListenerClosed{reason: reason} ->
      IO.puts("listen session #{reason}")
  end)

Manza.WebhookListeners.close(client, listener["id"])
```

The stream runs in the calling process and reconnects a dropped connection with
`Last-Event-ID` (0.5s to 10s backoff, honouring a 429's `Retry-After`), so no frame the
server still keeps (about 5 minutes) is lost or repeated; pass `last_event_id:` to
resume after a `stream_id` from an earlier run. It ends with `{:error, _}` on a refused
connect (`%Manza.Error{}` with the kind of its status: `:forbidden` for the API's 403,
which also answers a reconnect to an expired session, `:authentication` for a 401, and
on the first connect `:rate_limit` or `:server` too), on a first connect that fails
(`%Manza.ConnectionError{}`), and on a malformed frame. The stream is read on the
client's base URL (an absolute `stream_url` gives only its path and query), so the key never
leaves the API host. An exception raised by the callback propagates.

## Machine-authorized transfers

A draft inside your entity's authorization envelope (trusted payee, or a new
one when you allow it, within limits) is sent to your enrolled authorizer
endpoint as a `payment.authorization_requested` webhook carrying an
`authorization.id` and a one-time `nonce`. Your system checks it against its
own ledger, signs it and authorizes it with a **different API key** from the
one that created it. [`examples/transfer_authorizer/`](examples/transfer_authorizer/)
runs the whole flow. The [transfer authorization docs](https://ma.manza.finance/docs/api/transfer-authorization)
have the full guide.

### Setup, step by step

1. **Feature flags.** Ask support to enable API transfers and transfer authorization (`release_api_webhook_authorization`) on your workspace.
2. **Two API keys.** Key A creates drafts (`transfers:write`; `beneficiaries:request_trust` for step 6; `entity:read`, `accounts:read`, `webhook_endpoints:read` and `beneficiaries:read` for the preflight in step 7). Key B answers the challenges (`transfers:authorize`). The creating key is always refused with 403 `same_key_forbidden`, so keep key B and the signing secret on the system that holds your ledger. Bind key B to an IP allowlist: authorizing from a key without one is refused with 403 `unrestricted_api_key`. Bind key A to one too if you allow new payees (step 6): a draft to a new payee from a key without an allowlist goes to your approvers (`unrestricted_api_key`).
3. **A stable public URL.** Your authorizer needs an HTTPS URL that never changes: an enrolled endpoint's URL is locked. Use a reserved ngrok domain (`ngrok http --url=your-name.ngrok.app 4599`) or a named Cloudflare tunnel. Never a free ngrok URL: it changes on every restart.
4. **Create the webhook endpoint** at that URL:

   ```elixir
   Manza.WebhookEndpoints.create(client, %{"url" => "https://your-name.ngrok.app/", "events" => ["transfer.executed"]})
   ```

5. **Enrol it in the app**: Settings → Developer → Transfer approval. Pick the endpoint, the currency and both limits, confirm with your two-factor code, and copy the signing secret: it is shown once.
6. **Allow new payees, or trust each payee.** Turn on *Approve transfers to new payees* at enrolment (or later, same page, with your two-factor code) and set the *Limit per transfer to a new payee*. Your authorizer may then approve a transfer to bank details your workspace never trusted, up to that limit, and its signature trusts them: the webhook's `payment.payee_trusted` is `false` for such a transfer. Bank details whose trust was revoked, or that were edited after trusting, still go to your approvers. Without the option, an approver marks the beneficiary's bank account as trusted from the Beneficiaries list, or you ask them to:

   ```elixir
   Manza.PayeeTrustRequests.create(client, ["01a1..."])
   ```

   `"trusted"` on `Manza.Beneficiaries.get_external_account/3` says which it is. `"trust_new_payees"` on `Manza.TransferAuthorizer.get/1` says whether the option is on, and `"new_payee_limit"` its limit.
7. **Run the preflight, then the example** (from `examples/transfer_authorizer/`, after `mix deps.get` and filling in `.env`): `mix preflight` checks what the API shows of steps 1–6 and prints a fix for each that fails. What it cannot see, check by hand: that key B is bound to an IP allowlist, and, for a payee not trusted yet, that *Approve transfers to new payees* is on and key A is bound to an IP allowlist too (it warns, it does not fail). Then `mix authorizer` in one terminal, `mix create_transfer` in another.
8. **Troubleshooting**: a draft that goes to your approvers instead has an `"authorization"` with status `"refused"` and a `"refusal_reason"` (`mix create_transfer` prints it in words); `Manza.TransferAuthorizer.get/1` shows a suspension and its `"suspension_reason"`. An authorize answered 409 `authorization_busy` (a bank-detail edit, trust or trust revocation on the same payee was in flight) is safe to retry. The reasons, and an API error's `type`, are in the [transfer authorization docs](https://ma.manza.finance/docs/api/transfer-authorization).

### Verifying the webhook

Pass the **raw request body**, never re-encoded JSON: read it before any
`Plug.Parsers`. `construct_event/4` reads `X-Manza-Signature` and
`X-Manza-Timestamp` (any case, a map or Plug's `conn.req_headers`, the CGI
`HTTP_X_MANZA_*` form, or the legacy `X-Zazu-*` names), checks the signature
in constant time and the timestamp within 5 minutes, and returns the parsed
event (a string-keyed map):

```elixir
{:ok, body, conn} = Plug.Conn.read_body(conn)

case Manza.Webhook.construct_event(body, conn.req_headers, signing_secret) do
  {:ok, event} -> handle(event)
  {:error, %ArgumentError{message: message}} -> Plug.Conn.send_resp(conn, 401, message)
end
```

`construct_event!/4` returns the event or raises `ArgumentError`;
`Manza.Webhook.verify?(payload, signature, timestamp, secret)` returns a
boolean. All accept `tolerance: nil` to skip the timestamp check. Use it only
to replay a captured delivery in a local tool or test, never on a live
endpoint: without the check, anyone holding a captured delivery can replay it.

### Signing the challenge

Sign the draft from **your own record** of it with the endpoint's signing
secret, not from the webhook's `signature_input_v2` (it is there only to
compare against). The SDK builds the v2 input (`manza.transfer-authorization.v2`),
which ends with the payment's `transfer_method` (an empty segment when it is
`nil`). The webhook's `signature_input` is the v1 string, verified only for
clients pinned to `Manza-Version: 2026-03-27`: those stay on manza 1.x.

```elixir
payee = Manza.TransferAuthorization.payee_for(external_account_id: draft["external_account_id"])

# `amount` must be the API's decimal string, e.g. "2500.0".
input =
  Manza.TransferAuthorization.signature_input(
    draft["id"], webhook["data"]["authorization"]["nonce"], draft["amount"],
    draft["currency_code"], draft["account_id"], payee, draft["client_reference"],
    draft["transfer_method"]  # required; nil signs as ""
  )

signature = Manza.TransferAuthorization.sign(signing_secret, input)

authorizer = Manza.new!(api_key: System.fetch_env!("MANZA_AUTHORIZER_API_KEY"))
{:ok, _} = Manza.Payments.authorize(authorizer, draft["id"], webhook["data"]["authorization"]["id"], signature)
# or: Manza.Payments.decline(authorizer, draft["id"], webhook["data"]["authorization"]["id"], "reason")
```

A wrong signature returns `{:error, %Manza.Error{kind: :validation, type:
"invalid_signature"}}`. Five on one challenge send the draft to your in-app
approvers; five in a row suspend the authorizer. A blank signature returns
`{:error, %Manza.ConfigurationError{}}` without calling the API (the server
counts a missing signature as a failed attempt). `create/2` accepts an
optional `client_reference` (unique per entity, at most 128 characters); a
duplicate returns `{:error, %Manza.Error{kind: :conflict}}` whose
`payment_id` names the existing draft.

## Response shape

Response bodies are returned as-is from the API — `snake_case` string-keyed
maps in `response.body`, no struct mapping. The same shape ships across every
Manza SDK (Ruby, TypeScript, Python, Go, ...) so the cassette contract is
one-to-one.

List endpoints return a `Manza.Page` (`data`, `has_more`, `next_cursor`);
`Manza.Page.next/1` fetches the following page (`nil` on the last one). Page
size is capped at 100 records.

## Errors

Non-2xx responses come back as `{:error, %Manza.Error{}}` with `status`,
`kind` (`:authentication`, `:forbidden` (`Manza.Error.entity_restricted?/1` is true
for a 403 of `type` `entity_restricted`, while staff keep the entity read-only),
`:not_found`, `:validation` for 400
and any other 422, `:plan_limit_reached` for a 422 whose `type` is
`plan_limit_reached`, `:conflict` for 409, `:rate_limit`, `:server`, `:api`),
the API's `type`/`message`/`param`, and the `request_id`. Rate limits carry
`retry_after`; conflicts carry `payment_id`; a plan limit carries
`limit_kind` (what is capped, e.g. `"invoices"`), `limit_current` and
`limit_max`, and retrying it before the plan changes or its period rolls over
does not help. Transport failures are
`{:error, %Manza.ConnectionError{}}`; invalid config is
`{:error, %Manza.ConfigurationError{}}`.

## Tests

Tests replay the canonical cassettes recorded by
[manza-ruby](https://github.com/getmanza/manza-ruby). The cassettes are
downloaded from the Ruby SDK's release tarball and served from a Bypass
server. Same interactions, same assertions, every language.

```bash
scripts/fetch-cassettes.sh
mix test
```

## The SDK family

| SDK | Repository | Install |
|---|---|---|
| Ruby (reference implementation, records the cassettes) | [getmanza/manza-ruby](https://github.com/getmanza/manza-ruby) | `gem "manza"` |
| TypeScript / JavaScript | [getmanza/manza-ts](https://github.com/getmanza/manza-ts) | `npm install @getmanza/sdk` |
| Python | [getmanza/manza-python](https://github.com/getmanza/manza-python) | `pip install manza` |
| Go | [getmanza/manza-go](https://github.com/getmanza/manza-go) | `go get github.com/getmanza/manza-go` |
| PHP | [getmanza/manza-php](https://github.com/getmanza/manza-php) | `composer require manza/manza-php` |
| Rust | [getmanza/manza-rust](https://github.com/getmanza/manza-rust) | `cargo add manza` |
| Crystal | [getmanza/manza-crystal](https://github.com/getmanza/manza-crystal) | shard `manza` (`github: getmanza/manza-crystal`) |
| Elixir | [getmanza/manza-elixir](https://github.com/getmanza/manza-elixir) (this repo) | `{:manza, "~> 2.0"}` |
| CLI | [getmanza/cli](https://github.com/getmanza/cli) | `npm install -g @getzazu/cli` or `brew install getmanza/tap/zazu` |
