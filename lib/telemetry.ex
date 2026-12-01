defmodule Amur.Telemetry do
  @moduledoc false

  # Emits the `:telemetry` spans that instrument Amur's OAuth flow.
  #
  # Two spans are emitted, one per phase of the flow:
  #
  #   * `[:amur, :request, ...]` - starting an authorization request
  #   * `[:amur, :callback, ...]` - completing the provider callback
  #
  # Each span is delegated to `:telemetry.span/3`, so it produces the usual
  # `:start`, `:stop` and `:exception` events with the standard measurements.
  # The span covers only Amur's own OAuth work: resolving the provider, calling
  # the Assent strategy, and normalizing the user. The host application's
  # `:on_success` and `:on_failure` callbacks run outside the span, so their
  # duration and any exceptions they raise are not attributed to Amur.
  #
  # Amur's own metadata fields never carry the connection, the session, tokens,
  # credentials, or the raw user map. Raw exception reasons can contain sensitive
  # values and must be filtered by handlers. The provider is reported as the
  # resolved provider atom, or `nil` when the request names a provider that is not
  # configured or does not resolve, so metric labels stay bounded and a request
  # cannot grow the VM atom table.
  #
  # Failure reasons on `:stop` are reduced to a small set of categories before
  # they are emitted; the raw term is never included. See `sanitize_reason/1`.

  # Runs `fun` inside a span, emitting the `:start`, `:stop` and `:exception`
  # events for `event_prefix`.
  #
  # `fun` must return `{result, stop_metadata}`, matching `:telemetry.span/3`.
  # `start_metadata` is emitted with the `:start` event; `stop_metadata` is merged
  # with it for the `:stop` event. The `:exception` event carries `start_metadata`
  # only, because `fun` raises before it can return any stop metadata.
  #
  # Exceptions raised by `fun` are re-raised unchanged, but with their stacktrace
  # scrubbed of function arguments, so provider configuration is not exposed in
  # stacktrace argument lists in the `:exception` metadata.
  #
  # Public only because `Amur.Controller` calls it; not part of the documented
  # API (the module is `@moduledoc false`).
  def span(event_prefix, start_metadata, fun) do
    :telemetry.span(event_prefix, start_metadata, fn ->
      {result, stop_metadata} = guarded(fun)

      # `:telemetry.span/3` does not carry the start metadata into the stop
      # event, so merge it here. Exception events already carry start_metadata.
      {result, Map.merge(start_metadata, stop_metadata)}
    end)
  end

  # Runs `fun`, re-raising any error, throw or exit with a scrubbed stacktrace.
  #
  # `catch kind, reason` is used rather than `rescue` so that all three failure
  # kinds are covered and the original reason is preserved: the host
  # application's error handling must see exactly the failure it would have seen
  # without telemetry. Only the stacktrace is altered, and only to drop the
  # argument lists that `:telemetry.span/3` would otherwise embed in the
  # `:exception` metadata.
  defp guarded(fun) do
    fun.()
  catch
    kind, reason ->
      :erlang.raise(kind, reason, scrub(__STACKTRACE__))
  end

  # Replaces each frame's argument list with its arity. Only the top frame
  # carries arguments, but the pattern is written to handle any frame that does.
  # Module, function, arity and location are preserved, so debugging is barely
  # affected.
  defp scrub(stacktrace) do
    Enum.map(stacktrace, fn
      {module, function, args, location} when is_list(args) ->
        {module, function, length(args), location}

      frame ->
        frame
    end)
  end

  @doc """
  Reduces a failure reason to a bounded category for telemetry metadata.

  The raw reason is deliberately not emitted: strategy errors may embed HTTP
  response bodies, and handlers routinely log telemetry metadata wholesale.
  Unknown reasons fall back to `:provider_error`.
  """
  def sanitize_reason(:unknown_provider), do: :unknown_provider
  def sanitize_reason(:invalid_session_params), do: :invalid_session_params

  def sanitize_reason({:error, reason}), do: sanitize_reason(reason)

  # Assent reports a state mismatch as an `Assent.Strategy.CallbackCSRFError`.
  def sanitize_reason(%{__struct__: Assent.Strategy.CallbackCSRFError}), do: :state_mismatch

  # The provider declined the request, usually because the user cancelled. Assent
  # carries the OAuth error code in `:params` (as `"error"`) on a `CallbackError`.
  def sanitize_reason(%{
        __struct__: Assent.Strategy.CallbackError,
        params: %{"error" => "access_denied"}
      }),
      do: :access_denied

  # OAuth 1.0 (Twitter) reports a cancellation as a `CallbackError` with no
  # `:error` code, only this message, so the code alone would misclassify it as a
  # generic provider error. The message is Assent's, so this clause is coupled to
  # Assent's wording; the test derives the message from Assent rather than
  # hardcoding it, so a reword fails the suite instead of silently degrading to
  # `:provider_error`. Matching `error: nil` instead would be too broad: Telegram
  # also raises `CallbackError` without an `:error` code for unrelated failures.
  def sanitize_reason(%{
        __struct__: Assent.Strategy.CallbackError,
        message: "user denied the authorization request"
      }),
      do: :access_denied

  def sanitize_reason(%{__struct__: Assent.Strategy.CallbackError}), do: :provider_error

  # Transport-level failures, which are worth distinguishing from a provider
  # that answered with an error. Adapter failures raised through
  # `Assent.HTTPAdapter` (including `Mint.TransportError`, `Mint.HTTPError` and
  # `:timeout`) are wrapped in this struct, so matching it here covers them; the
  # raw terms never reach Amur. `Mint` is only a transitive dependency, so
  # matching its structs directly would also be a latent compile-order hazard.
  def sanitize_reason(%{__struct__: Assent.HTTPAdapter.ServerUnreachableError}),
    do: :network_error

  def sanitize_reason(_reason), do: :provider_error
end
