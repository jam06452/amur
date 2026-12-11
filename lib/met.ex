defmodule Amur.Met do
  @moduledoc """
  Collects local OAuth metrics when added to the host application's children
  as `Amur.Met` or `{Amur.Met, retention: 120}`. Retention is measured in
  completed minutes and defaults to 60, plus the current minute.

  Queries return lists of points over a half-open range of UTC minutes.
  Provide `:from` and `:until` as minute-aligned DateTimes. Omit `:provider`
  for configured and observed providers, including the unresolved group.
  Use `provider: nil` to select just the unresolved group.

  Set `include_current: true` to include the ongoing minute. Points that
  include it have `partial: true`. A point has `coverage: :unknown` when
  any of its window is outside the collector's fully observed minutes,
  including the startup minute if collection began partway through it.
  If the telemetry registry restarts, the collector reattaches and marks the
  minutes from its last confirmed subscription through recovery as unknown.
  Unknown points can contain observed counts. Covered points without traffic
  have zero counts and nil percentiles.

  The maximum range is 24 hours and the maximum output is 1,525 points per
  query. Invalid query options or a query exceeding either limit raise
  `ArgumentError`.

  Callback success describes Amur's OAuth callback. Callback latency includes
  successful OAuth callbacks only and excludes the host's callbacks.
  """

  alias Amur.Met.{Bucket, Collector}

  @max_range 86_400
  @max_points 1_525

  @query_keys [:from, :until, :provider, :include_current]

  @doc false
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Starts the local metrics collector.

  A demo can supply `:event_clock`, a function that returns Unix time when
  called with `:second`, to record fixtures into historical minutes. It runs
  in the telemetry emitter. Retention and coverage still use the system clock.
  """
  def start_link(opts \\ []), do: Collector.start_link(opts)

  @doc "Returns the running local collector process, or nil when collection is disabled."
  @spec collector_pid() :: pid() | nil
  def collector_pid, do: Process.whereis(Collector)

  @doc "Returns one point per selected provider."
  def summary(opts), do: query(Keyword.validate!(opts, @query_keys), :summary)

  @doc "Returns points ordered by slice start and provider, with widths given by `:every` in seconds."
  def timeslice(opts), do: query(Keyword.validate!(opts, [:every | @query_keys]), :timeslice)

  defp query(opts, kind) do
    from = aligned_time!(opts[:from])
    until = aligned_time!(opts[:until])
    range = until - from

    validate_range!(range)

    every = slice_width!(kind, opts, range)
    filter = provider_filter!(Keyword.fetch(opts, :provider))
    include_current = Keyword.get(opts, :include_current, false)

    unless is_boolean(include_current) do
      raise ArgumentError, "expected :include_current to be a boolean"
    end

    {rows, covered_from, current, gaps} = Collector.snapshot(from, until, filter, include_current)
    providers = providers(filter, rows)
    starts = from..(until - 60)//every

    if Range.size(starts) * length(providers) > @max_points do
      raise ArgumentError, "query exceeds the limit of #{@max_points} points"
    end

    buckets =
      Enum.reduce(rows, %{}, fn row, buckets ->
        {minute, provider} = elem(row, 0)
        key = {from + div(minute - from, every) * every, provider}
        Map.update(buckets, key, row, &Bucket.merge(&1, row))
      end)

    covered_until = current + if(include_current, do: 60, else: 0)

    for start <- starts, provider <- providers do
      finish = min(start + every, until)
      key = {start, provider}

      buckets
      |> Map.get_lazy(key, fn -> Bucket.empty(key) end)
      |> Bucket.point()
      |> Map.merge(%{
        from: DateTime.from_unix!(start),
        until: DateTime.from_unix!(finish),
        provider: provider,
        coverage: coverage(start, finish, covered_from, covered_until, gaps),
        partial: include_current and start <= current and current < finish
      })
    end
  end

  defp validate_range!(range) when range > 0 and range <= @max_range, do: :ok

  defp validate_range!(_range),
    do: raise(ArgumentError, "expected a positive range of at most 24 hours")

  defp coverage(start, finish, from, until, gaps)
       when is_integer(from) and start >= from and finish <= until do
    if Enum.any?(gaps, fn {a, b} -> start < b and a < finish end), do: :unknown, else: :covered
  end

  defp coverage(_start, _finish, _from, _until, _gaps), do: :unknown

  defp aligned_time!(%DateTime{microsecond: {0, _}} = time) do
    seconds = DateTime.to_unix(time)
    if rem(seconds, 60) == 0, do: seconds, else: invalid_time!()
  end

  defp aligned_time!(_), do: invalid_time!()

  defp invalid_time!,
    do: raise(ArgumentError, "expected minute-aligned :from and :until DateTimes")

  defp slice_width!(:summary, _opts, range), do: range

  defp slice_width!(:timeslice, opts, _range) do
    case opts[:every] do
      every when is_integer(every) and every > 0 and rem(every, 60) == 0 -> every
      _ -> raise ArgumentError, "expected :every to be a positive multiple of 60 seconds"
    end
  end

  defp provider_filter!(:error), do: :all
  defp provider_filter!({:ok, provider}) when is_atom(provider), do: {:provider, provider}
  defp provider_filter!(_), do: raise(ArgumentError, "expected :provider to be an atom or nil")

  defp providers({:provider, provider}, _rows), do: [provider]

  defp providers(:all, rows) do
    observed = Enum.map(rows, fn row -> elem(elem(row, 0), 1) end)
    [nil | Amur.Config.configured_providers() ++ observed] |> Enum.uniq() |> Enum.sort()
  end
end
