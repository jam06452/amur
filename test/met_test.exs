defmodule Amur.MetTest do
  use ExUnit.Case, async: false

  alias Amur.Met
  alias Amur.Met.{Bucket, Collector}

  setup do
    pid = start_supervised!({Met, retention: 10})
    now = div(System.system_time(:second), 60) * 60
    from = now - 480

    # Seed covered history without waiting for the collector's first complete minute.
    state = :sys.replace_state(pid, &%{&1 | covered_from: from, gaps: []})
    %{pid: pid, table: state.table, now: now, from: from}
  end

  test "reports the collector PID only while it is running", %{pid: pid} do
    assert Met.collector_pid() == pid
    stop_supervised!(Met)
    assert Met.collector_pid() == nil
  end

  test "rejects an event clock with the wrong arity" do
    stop_supervised!(Met)

    assert_raise ArgumentError, "expected :event_clock to be a function of arity 1", fn ->
      Met.start_link(event_clock: fn -> 0 end)
    end
  end

  test "rolls up weighted latency, empty intervals and overflow", %{table: table, from: from} do
    for _ <- 1..5, do: record(table, from + 59, :callback, :ok, 5)
    for _ <- 1..95, do: record(table, from + 60, :callback, :ok, 750)
    record(table, from + 300, :callback, :ok, 60_001)

    opts = range(from, from + 360) ++ [provider: :github]
    minutes = Met.timeslice(opts ++ [every: 60])
    assert Enum.map(minutes, & &1.callbacks.successful) == [5, 95, 0, 0, 0, 1]

    assert [first, last] = Met.timeslice(opts ++ [every: 300])
    assert first.callbacks.successful == 100
    assert first.callbacks.latency_ms == %{count: 100, p10: 750, p50: 750, p99: 750, overflow: []}
    assert last.until == DateTime.from_unix!(from + 360)
    assert last.callbacks.latency_ms.overflow == [:p10, :p50, :p99]
    assert last.callbacks.latency_ms.p99 == 60_000

    assert [summary] = Met.summary(opts)
    assert summary.callbacks.successful == Enum.sum(Enum.map(minutes, & &1.callbacks.successful))
    assert summary.callbacks.latency_ms.p99 == 750

    empty = Enum.at(minutes, 2)
    assert empty.coverage == :covered
    assert empty.callbacks.latency_ms == %{count: 0, p10: nil, p50: nil, p99: nil, overflow: []}
    assert empty.callbacks.error_rate == nil
  end

  test "records concurrent failures and isolates reasons by provider and phase", %{
    table: table,
    from: from
  } do
    1..200
    |> Task.async_stream(
      fn _ -> record(table, from + 60, :callback, :error, 20, :access_denied) end,
      max_concurrency: 16
    )
    |> Enum.each(fn {:ok, _} -> :ok end)

    record(table, from + 60, :callback, :error, 20, :unrecognized)
    record(table, from + 60, :request, :error, 20, :unknown_provider, nil)
    record(table, from + 60, :callback, :error, 20, :unknown_provider, nil)

    opts = range(from + 60, from + 120)

    assert [github] = Met.summary(opts ++ [provider: :github])
    assert github.callbacks.failed == 201
    assert github.callbacks.failure_reasons == %{access_denied: 200, other: 1}
    assert github.callbacks.latency_ms.count == 0
    assert github.callbacks.error_rate == 1.0

    assert [unresolved] = Met.summary(opts ++ [provider: nil])
    assert unresolved.requests.failure_reasons == %{unknown_provider: 1}
    assert unresolved.callbacks.failure_reasons == %{unknown_provider: 1}
    assert Enum.map(Met.summary(opts), & &1.provider) == [:github, nil]
  end

  test "prunes expired minutes and exposes live and unavailable windows", %{
    pid: pid,
    table: table,
    now: now
  } do
    expired = now - 660
    record(table, expired, :callback, :ok, 5)
    send(pid, :prune)
    :sys.get_state(pid)
    assert :ets.lookup(table, {expired, :github}) == []

    assert [old] = Met.summary(range(expired, expired + 60) ++ [provider: :github])
    assert old.coverage == :unknown

    # Seed both possible live buckets so the assertions also work across a minute boundary.
    for at <- [now, now + 60], do: record(table, at, :callback, :ok, 5)
    opts = range(now, now + 120) ++ [provider: :github, every: 60]

    closed = Met.timeslice(opts)

    assert Enum.all?(closed, fn point ->
             point.partial == false and
               point.callbacks.successful == if(point.coverage == :covered, do: 1, else: 0)
           end)

    live = Met.timeslice(opts ++ [include_current: true])
    assert [%{callbacks: %{successful: 1}, coverage: :covered}] = Enum.filter(live, & &1.partial)
  end

  test "rejects invalid or oversized queries", %{now: now} do
    assert_raise ArgumentError, fn -> Met.summary(range(now - 59, now)) end
    assert_raise ArgumentError, fn -> Met.summary(range(now - 86_460, now)) end
    assert_raise ArgumentError, fn -> Met.timeslice(range(now - 60, now) ++ [every: 30]) end

    opts = range(now - 60, now)
    assert_raise ArgumentError, fn -> Met.summary(opts ++ [provder: :github]) end
    assert_raise ArgumentError, fn -> Met.summary(opts ++ [every: 60]) end
    assert_raise ArgumentError, fn -> Met.timeslice(opts ++ [every: 60, provder: :github]) end

    record(:sys.get_state(Collector).table, now - 60, :callback, :ok, 5)

    assert_raise ArgumentError, "query exceeds the limit of 1525 points", fn ->
      Met.timeslice(range(now - 86_400, now) ++ [every: 60])
    end
  end

  test "fits 61 minute slices across 24 providers and the unresolved group", %{
    now: now,
    table: table
  } do
    providers = [:custom | Amur.Config.built_in_providers()]

    for provider <- Enum.take(providers, 24),
        do: record(table, now - 60, :request, :ok, 0, nil, provider)

    points = Met.timeslice(range(now - 3600, now + 60) ++ [every: 60, include_current: true])
    assert length(points) == 1525
  end

  test "merges failure and exception durations into separate bins", %{from: from, table: table} do
    rows =
      for at <- [from, from + 60] do
        record(table, at, :callback, :error, 10)

        Collector.record(
          table,
          at,
          :callback,
          :exception,
          %{duration: System.convert_time_unit(60_001, :millisecond, :native)},
          %{provider: :github}
        )

        [row] = :ets.lookup(table, {at, :github})
        row
      end

    merged = Enum.reduce(rows, &Bucket.merge/2)
    assert Bucket.histogram(merged, :failed) == List.replace_at(List.duplicate(0, 23), 1, 2)
    assert Bucket.histogram(merged, :exceptions) == List.duplicate(0, 22) ++ [2]
  end

  test "rejects invalid query dimensions, flags and timestamps", %{from: from} do
    opts = range(from, from + 60)

    assert_raise ArgumentError, ~r/:include_current/, fn ->
      Met.summary(opts ++ [include_current: 1])
    end

    assert_raise ArgumentError, ~r/:provider/, fn -> Met.summary(opts ++ [provider: "github"]) end

    assert_raise ArgumentError, ~r/minute-aligned/, fn ->
      Met.summary(Keyword.delete(opts, :from))
    end

    assert_raise ArgumentError, ~r/minute-aligned/, fn ->
      Met.summary(Keyword.update!(opts, :until, &DateTime.add(&1, 1, :microsecond)))
    end

    assert_raise ArgumentError, ~r/:retention/, fn -> Met.start_link(retention: -1) end
  end

  test "a corrupt counter row surfaces the write error", %{table: table, from: from} do
    :ets.insert(table, {{from, :github}, :bad_counter})
    assert_raise ArgumentError, fn -> record(table, from, :request, :ok, 0) end
    assert :ets.lookup(table, {from, :github}) == [{{from, :github}, :bad_counter}]
  end

  test "duplicate attachment merges overlapping gaps and ignores an empty gap", %{
    pid: pid,
    now: now
  } do
    state = :sys.get_state(pid)
    previous = {now - 180, now}
    interrupted = %{state | confirmed: now - 60, gaps: [previous]}
    assert {:noreply, recovered} = Collector.handle_info(:reattach, interrupted)
    assert [{start, finish}] = recovered.gaps
    assert start == now - 180 and finish >= now

    # A backwards clock adjustment can put the last confirmation after recovery.
    assert {:noreply, again} =
             Collector.handle_info(:reattach, %{recovered | confirmed: finish + 3600})

    assert again.gaps == recovered.gaps

    assert [%{id: id}] =
             Enum.filter(
               :telemetry.list_handlers([:amur, :request, :stop]),
               &(&1.id == state.handler)
             )

    assert id == state.handler
  end

  test "collector survives registry shutdown during registration and can stop while offline" do
    stop_supervised!(Met)
    registry = Process.whereis(:telemetry_handler_table)
    :ok = :sys.suspend(registry)
    parent = self()

    # The trace puts shutdown precisely after the insert call, while the registry is suspended.
    starter =
      Task.async(fn ->
        :erlang.trace(self(), true, [:set_on_spawn, :send, {:tracer, parent}])
        {:ok, pid} = Met.start_link()
        GenServer.stop(pid)
      end)

    try do
      assert_receive {:trace, _, :send, {:"$gen_call", _, {:insert, _, _, _, _}}, _}, 2000
      :ok = Supervisor.terminate_child(:telemetry_sup, :telemetry_handler_table)
      assert :ok = Task.await(starter)
    after
      if Process.alive?(registry),
        do: :sys.resume(registry),
        else: Supervisor.restart_child(:telemetry_sup, :telemetry_handler_table)
    end
  end

  test "returns unknown coverage if the collector dies during a query", %{pid: pid, from: from} do
    :ok =
      :sys.install(
        pid,
        {fn
           _state, {:in, {:"$gen_call", _, {:snapshot, _, _, _, _}}}, _name ->
             Process.exit(self(), :kill)

           state, _event, _name ->
             state
         end, nil}
      )

    assert [%{coverage: :unknown}] = Met.summary(range(from, from + 60) ++ [provider: :github])
  end

  test "rejects misspelled retention options" do
    stop_supervised!(Met)

    assert_raise ArgumentError, ~r/retention_minutes/, fn ->
      Met.start_link(retention_minutes: 120)
    end
  end

  test "recovers from registry loss and marks interrupted minutes unknown", %{
    pid: pid,
    now: now,
    from: from
  } do
    event = [:amur, :callback, :stop]

    emit = fn ->
      :telemetry.execute(event, %{duration: 100}, %{provider: :github, result: :ok})
    end

    emit.()
    :ok = Supervisor.terminate_child(:telemetry_sup, :telemetry_handler_table)

    try do
      emit.()
      current = div(System.system_time(:second), 60) * 60
      opts = range(now, current + 60) ++ [provider: :github, include_current: true]
      assert [%{coverage: :unknown, callbacks: %{successful: 1}}] = Met.summary(opts)
    after
      {:ok, _} = Supervisor.restart_child(:telemetry_sup, :telemetry_handler_table)
    end

    assert Enum.find_value(1..100, fn _ ->
             Process.sleep(10)
             Enum.any?(:telemetry.list_handlers(event), &(&1.id == {Collector, pid}))
           end)

    emit.()
    current = div(System.system_time(:second), 60) * 60

    assert [%{coverage: :unknown, callbacks: %{successful: 2}}] =
             Met.summary(range(now, current + 60) ++ [provider: :github, include_current: true])

    assert [%{coverage: :covered}] = Met.summary(range(from, from + 60) ++ [provider: :github])
  end

  test "contains writes from handlers that outlive the table", %{table: table} do
    stop_supervised!(Met)
    assert :ok = record(table, 0, :callback, :ok, 5)
  end

  test "cleans stale telemetry registrations when restarted", %{pid: pid} do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}

    replacement = Process.whereis(Collector) || wait_for_collector()
    :sys.get_state(replacement)
    event = [:amur, :callback, :stop]
    ids = for %{id: {Collector, _} = id} <- :telemetry.list_handlers(event), do: id

    assert ids == [{Collector, replacement}]
  end

  defp wait_for_collector do
    # The supervisor handles the exit independently of the test's monitor.
    Enum.find_value(1..100, fn _ ->
      Process.sleep(1)
      Process.whereis(Collector)
    end)
  end

  defp range(from, until),
    do: [from: DateTime.from_unix!(from), until: DateTime.from_unix!(until)]

  defp record(table, at, phase, result, ms, reason \\ nil, provider \\ :github) do
    duration = System.convert_time_unit(ms, :millisecond, :native)

    Collector.record(table, at, phase, :stop, %{duration: duration}, %{
      provider: provider,
      result: result,
      reason: reason
    })
  end
end
