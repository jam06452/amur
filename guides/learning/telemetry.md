# Telemetry

Amur instruments its OAuth flow with [`:telemetry`](https://hexdocs.pm/telemetry).
Attach handlers to observe authorization requests and callbacks — for logging,
metrics, or tracing — without Amur taking on any state or imposing a logging
strategy on your application.

Telemetry is opt-in: events are always emitted, but they cost almost nothing
until you attach a handler. Amur adds no configuration keys for it.

## Events

Two spans are emitted, one per phase of the flow:

| Span | Emitted by |
|---|---|
| `[:amur, :request, ...]` | `Amur.Controller.request/2` — starting an authorization request |
| `[:amur, :callback, ...]` | `Amur.Controller.callback/2` — completing the provider callback |

Each span produces the three standard `:telemetry` events:

| Event | Measurements | Metadata |
|---|---|---|
| `[:amur, :request, :start]` | `system_time`, `monotonic_time` | `provider` |
| `[:amur, :request, :stop]` | `duration`, `monotonic_time` | `provider`, `strategy`, `result`, and `reason` on failure |
| `[:amur, :request, :exception]` | `duration`, `monotonic_time` | `provider`, `kind`, `reason`, `stacktrace` |
| `[:amur, :callback, :start]` | `system_time`, `monotonic_time` | `provider` |
| `[:amur, :callback, :stop]` | `duration`, `monotonic_time` | `provider`, `strategy`, `result`, and `reason` on failure |
| `[:amur, :callback, :exception]` | `duration`, `monotonic_time` | `provider`, `kind`, `reason`, `stacktrace` |

`duration` is in native time units, as produced by `System.monotonic_time/0`.
`:telemetry.span/3` also adds the same `telemetry_span_context` to the `:start`,
`:stop`, and `:exception` metadata, which lets a handler correlate the events of
one span.

## Metadata

| Key | Description |
|---|---|
| `provider` | The resolved provider atom, such as `:github`, or `nil` when the request names a provider that is not configured or does not resolve. |
| `strategy` | The Assent strategy module, present on `:stop` when the provider resolved far enough to know it. Absent when the provider itself could not be resolved, and never present on `:exception`, because an exception can be raised before the strategy is known. |
| `result` | `:ok` or `:error`, present on `:stop`. |
| `reason` | A sanitized failure category, present on `:stop` when `result` is `:error`. |
| `kind`, `reason`, `stacktrace` | The failure details on `:exception`. |

Amur's own metadata fields never include the connection, the session, the OAuth
token, the normalized user, or any provider credentials. The raw `reason` on an
`:exception` event can contain sensitive values; see the note below.

The `provider` is reported as the resolved provider atom, or `nil` for a
provider that is not configured or does not resolve. It is never the raw string
from the URL, so metric labels stay bounded and a request cannot grow the VM atom
table.

## Failure reasons

`reason` on a `:stop` event is reduced to a bounded category rather than the raw
error term, because strategy errors may embed HTTP response bodies and handlers
routinely log telemetry metadata wholesale:

| Category | Cause |
|---|---|
| `:unknown_provider` | The provider name is not configured. |
| `:invalid_session_params` | The session's required handshake value (`state` for OAuth 2.0 or the request token secret for OAuth 1.0) was missing, empty, or malformed. |
| `:state_mismatch` | The provider's `state` did not match the one stored in the session. |
| `:access_denied` | The provider declined the request, usually because the user cancelled. |
| `:provider_error` | Any other error returned by the provider or its strategy. |
| `:network_error` | A transport-level failure reaching the provider. |

## The span boundary

The span covers only Amur's own OAuth work: resolving the provider, calling the
Assent strategy, and normalizing the user. Your `:on_success` and `:on_failure`
callbacks run **outside** the span. This means `duration` measures Amur's work
rather than your database lookups and session writes, and an exception raised by
your callback is not reported as an Amur exception.

## Attaching a handler

Log every completed request and callback:

```elixir
require Logger

:telemetry.attach_many(
  "amur-logger",
  [
    [:amur, :request, :stop],
    [:amur, :callback, :stop]
  ],
  fn event, measurements, metadata, _config ->
    Logger.info(
      "#{inspect(event)} provider=#{inspect(metadata.provider)} " <>
        "result=#{metadata.result} duration=#{measurements.duration}"
    )
  end,
  nil
)
```

Count failures by category:

```elixir
:telemetry.attach(
  "amur-failures",
  [:amur, :callback, :stop],
  fn
    _event, _measurements, %{result: :error} = metadata, _config ->
      :telemetry.execute([:my_app, :auth, :failure], %{count: 1}, %{reason: metadata.reason})

    _event, _measurements, _metadata, _config ->
      :ok
  end,
  nil
)
```

Attach handlers in your application's `start/2` or in a dedicated module, and
detach them with `:telemetry.detach/1` when they are no longer needed.

## A note on `:exception` metadata

The `:exception` event is intended for error reporting. Amur scrubs function
arguments from the stacktrace before it is emitted, so provider configuration
is not exposed in stacktrace argument lists. The `reason` term is passed through
unchanged so that your error handling sees the failure it would have seen
without telemetry; it may embed values from the failing call. Do not log
`:exception` metadata wholesale or forward it to a third party without filtering
it first.

## Collecting OAuth metrics

Add `Amur.Met` to your application's supervision tree to keep per-provider
OAuth metrics in memory. Use `{Amur.Met, retention: 120}` to keep 120
completed minutes plus the current minute. The default is 60 completed minutes.

Use `Amur.Met.summary/1` for totals or `Amur.Met.timeslice/1` for a time
series. For example, this query produces five-minute points for GitHub:

```elixir
Amur.Met.timeslice(
  provider: :github,
  from: ~U[2026-12-07 15:00:00Z],
  until: ~U[2026-12-07 16:00:00Z],
  every: 300
)
```

Label callback successes as **OAuth callback success**. The callback span
covers Amur's OAuth work up to the point where it invokes the host application.
Use `partial` to mark the live point and `coverage` to show gaps. An empty
covered point has zero counts and nil latency estimates. An overflow
percentile can be displayed as **>60 s**. The callback error rate includes
ordinary failures and exceptions. Show failure reasons alongside it so users
can see cancellations such as `:access_denied`.
