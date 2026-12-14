defmodule Amur.Met.Bucket do
  @moduledoc false

  @phases [:request, :callback]
  @outcomes [:successful, :failed, :exceptions]
  @reasons [
    :unknown_provider,
    :invalid_session_params,
    :state_mismatch,
    :access_denied,
    :provider_error,
    :network_error,
    :other
  ]
  @bounds_ms [
    5,
    10,
    20,
    35,
    50,
    75,
    100,
    150,
    200,
    300,
    500,
    750,
    1_000,
    1_500,
    2_000,
    3_000,
    5_000,
    7_500,
    10_000,
    15_000,
    30_000,
    60_000
  ]
  @bounds_us Enum.map(@bounds_ms, &(&1 * 1_000))
  @bins 0..length(@bounds_ms)

  @fields for(phase <- @phases, outcome <- @outcomes, do: {phase, outcome}) ++
            for(phase <- @phases, reason <- @reasons, do: {phase, :reason, reason}) ++
            for(outcome <- @outcomes, bin <- @bins, do: {:latency, outcome, bin})
  @positions @fields |> Enum.with_index(2) |> Map.new()
  @field_count length(@fields)
  @empty List.duplicate(0, @field_count) |> List.to_tuple()
  @match_head List.to_tuple([{:"$1", :"$2"} | List.duplicate(:_, @field_count)])

  def empty(key), do: Tuple.insert_at(@empty, 0, key)
  def match_head, do: @match_head

  def increments(phase, outcome, reason, measurements) do
    [
      increment({phase, outcome})
      | reason_increment(phase, outcome, reason) ++
          latency_increment(phase, outcome, measurements)
    ]
  end

  defp increment(field), do: {Map.fetch!(@positions, field), 1}

  defp reason_increment(phase, :failed, reason) do
    reason = if reason in @reasons, do: reason, else: :other
    [increment({phase, :reason, reason})]
  end

  defp reason_increment(_phase, _outcome, _reason), do: []

  defp latency_increment(:callback, outcome, %{duration: duration}) do
    micros = System.convert_time_unit(duration, :native, :microsecond)
    bin = Enum.find_index(@bounds_us, &(micros <= &1)) || length(@bounds_us)
    [increment({:latency, outcome, bin})]
  end

  defp latency_increment(:request, _outcome, _measurements), do: []

  def merge(left, right) do
    [key | left_counts] = Tuple.to_list(left)
    [_key | right_counts] = Tuple.to_list(right)
    List.to_tuple([key | Enum.zip_with(left_counts, right_counts, &Kernel.+/2)])
  end

  def point(row) do
    callbacks = counts(row, :callback)
    failures = callbacks.failed + callbacks.exceptions
    total = callbacks.successful + failures

    %{
      requests: counts(row, :request),
      callbacks:
        Map.merge(callbacks, %{
          error_rate: if(total == 0, do: nil, else: failures / total),
          latency_ms: latency(row)
        })
    }
  end

  defp counts(row, phase) do
    reasons =
      for reason <- @reasons,
          count = value(row, {phase, :reason, reason}),
          count > 0,
          into: %{} do
        {reason, count}
      end

    %{
      successful: value(row, {phase, :successful}),
      failed: value(row, {phase, :failed}),
      exceptions: value(row, {phase, :exceptions}),
      failure_reasons: reasons
    }
  end

  def histogram(row, outcome), do: Enum.map(@bins, &value(row, {:latency, outcome, &1}))

  defp latency(row) do
    bins = histogram(row, :successful)
    count = Enum.sum(bins)
    cumulative = Enum.scan(bins, &Kernel.+/2)

    {estimates, overflow} =
      Enum.map_reduce([p10: 10, p50: 50, p99: 99], [], fn {key, percent}, overflow ->
        case estimate(cumulative, count, percent) do
          {bound, true} -> {{key, bound}, [key | overflow]}
          {bound, false} -> {{key, bound}, overflow}
        end
      end)

    Map.new([count: count, overflow: Enum.reverse(overflow)] ++ estimates)
  end

  def estimate(_cumulative, 0, _percent), do: {nil, false}

  def estimate(cumulative, count, percent) do
    rank = div(percent * count + 99, 100)
    index = Enum.find_index(cumulative, &(&1 >= rank))

    case Enum.at(@bounds_ms, index) do
      nil -> {List.last(@bounds_ms), true}
      bound -> {bound, false}
    end
  end

  defp value(row, field), do: elem(row, Map.fetch!(@positions, field) - 1)
end
