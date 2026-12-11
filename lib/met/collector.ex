defmodule Amur.Met.Collector do
  @moduledoc false
  use GenServer

  alias Amur.Met.Bucket

  @events for phase <- [:request, :callback],
              terminal <- [:stop, :exception],
              do: [:amur, phase, terminal]

  def start_link(opts) do
    opts = Keyword.validate!(opts, retention: 60, event_clock: &System.system_time/1)
    retention = opts[:retention]

    unless is_function(opts[:event_clock], 1) do
      raise ArgumentError, "expected :event_clock to be a function of arity 1"
    end

    unless is_integer(retention) and retention >= 0 do
      raise ArgumentError, "expected :retention to be a non-negative number of minutes"
    end

    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def snapshot(from, until, filter, include_current) do
    GenServer.call(__MODULE__, {:snapshot, from, until, filter, include_current})
  catch
    :exit, {reason, {GenServer, :call, _}}
    when reason in [:noproc, :normal, :shutdown, :killed] or
           (is_tuple(reason) and tuple_size(reason) == 2 and elem(reason, 0) == :shutdown) ->
      {[], nil, minute(System.system_time(:second)), []}
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    table = :ets.new(__MODULE__, [:set, :public, write_concurrency: true])
    handler = {__MODULE__, self()}

    now = minute(System.system_time(:second))

    state = %{
      table: table,
      handler: handler,
      retention: opts[:retention],
      event_clock: opts[:event_clock],
      registry: nil,
      covered_from: now,
      confirmed: now,
      gaps: []
    }

    schedule_prune()
    {:ok, attach(state)}
  end

  # Monitor before attaching so a registry restart cannot lose the subscription unnoticed.
  defp attach(state) do
    case Process.whereis(:telemetry_handler_table) do
      nil ->
        Process.send_after(self(), :reattach, 100)
        state

      pid ->
        state = %{state | registry: {pid, Process.monitor(pid)}}
        register_handler(state, pid)
        if Process.alive?(pid), do: close_gap(state), else: state
    end
  end

  defp register_handler(state, pid) do
    for %{id: {__MODULE__, owner} = stale} <- :telemetry.list_handlers(hd(@events)),
        is_pid(owner) and node(owner) == node() and not Process.alive?(owner) do
      :telemetry.detach(stale)
    end

    # A previous attach can reach the new registry while its predecessor is exiting.
    config = {state.table, state.event_clock}

    case :telemetry.attach_many(state.handler, @events, &__MODULE__.handle_event/4, config) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  catch
    :exit, reason ->
      if Process.alive?(pid), do: exit(reason)
  end

  defp close_gap(state) do
    now = System.system_time(:microsecond)
    until = Integer.floor_div(now + 59_999_999, 60_000_000) * 60
    gaps = add_gap(state.confirmed, until, state.gaps)
    %{state | confirmed: minute(Integer.floor_div(now, 1_000_000)), gaps: gaps}
  end

  defp add_gap(start, finish, gaps) when start >= finish, do: gaps

  defp add_gap(start, finish, [{prev, last} | rest]) when start <= last and finish >= prev,
    do: [{min(prev, start), max(last, finish)} | rest]

  defp add_gap(start, finish, gaps), do: [{start, finish} | gaps]

  @impl true
  def terminate(_reason, state) do
    :telemetry.detach(state.handler)
  catch
    :exit, {:noproc, _} -> :ok
  end

  defp registry_alive?(%{registry: {pid, _ref}}), do: Process.alive?(pid)
  defp registry_alive?(_state), do: false

  def handle_event([:amur, phase, terminal], measurements, metadata, {table, event_clock}) do
    completed_at = event_clock.(:second)
    record(table, completed_at, phase, terminal, measurements, metadata)
  end

  def record(table, completed_at, phase, terminal, measurements, metadata) do
    key = {minute(completed_at), Map.fetch!(metadata, :provider)}
    outcome = outcome(terminal, metadata)
    increments = Bucket.increments(phase, outcome, Map.get(metadata, :reason), measurements)
    write(table, key, increments, Bucket.empty(key))
  end

  defp outcome(:exception, _metadata), do: :exceptions
  defp outcome(:stop, %{result: :ok}), do: :successful
  defp outcome(:stop, %{result: :error}), do: :failed

  defp write(table, key, increments, default) do
    :ets.update_counter(table, key, increments, default)
  rescue
    error in ArgumentError ->
      case __STACKTRACE__ do
        [{:ets, :update_counter, _, [error_info: %{cause: :id}]} | _] -> :ok
        stacktrace -> reraise error, stacktrace
      end
  end

  @impl true
  def handle_call({:snapshot, from, until, filter, include_current}, _caller, state) do
    current = minute(System.system_time(:second))
    cutoff = current - state.retention * 60
    until = min(until, current + if(include_current, do: 60, else: 0))

    guards = [
      {:>=, :"$1", max(from, cutoff)},
      {:<, :"$1", until}
      | provider_guard(filter)
    ]

    rows = :ets.select(state.table, [{Bucket.match_head(), guards, [:"$_"]}])
    state = confirm(state, current)

    gaps =
      if registry_alive?(state),
        do: state.gaps,
        else: [{state.confirmed, current + 60} | state.gaps]

    {:reply, {rows, max(cutoff, state.covered_from), current, gaps}, state}
  end

  defp provider_guard(:all), do: []
  defp provider_guard({:provider, provider}), do: [{:"=:=", :"$2", {:const, provider}}]

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{registry: {_, ref}} = state) do
    {:noreply, attach(%{state | registry: nil})}
  end

  def handle_info(:reattach, state), do: {:noreply, attach(state)}

  def handle_info(:prune, state) do
    current = minute(System.system_time(:second))
    cutoff = current - state.retention * 60
    :ets.select_delete(state.table, [{Bucket.match_head(), [{:<, :"$1", cutoff}], [true]}])
    schedule_prune()
    gaps = Enum.reject(state.gaps, fn {_start, finish} -> finish <= cutoff end)

    {:noreply,
     confirm(%{state | gaps: gaps, covered_from: max(state.covered_from, cutoff)}, current)}
  end

  defp confirm(state, current) do
    if registry_alive?(state), do: %{state | confirmed: current}, else: state
  end

  defp schedule_prune do
    Process.send_after(
      self(),
      :prune,
      60_000 - Integer.mod(System.system_time(:millisecond), 60_000)
    )
  end

  defp minute(seconds), do: Integer.floor_div(seconds, 60) * 60
end
