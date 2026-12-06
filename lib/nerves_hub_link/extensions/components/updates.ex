# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.Updates do
  @moduledoc false

  # The device's side of component updates: the list NervesHub last sent, and
  # the latest status of each component it named.
  #
  # Started with NervesHubLink.Supervisor, beside the store, so a status
  # reported while the device is detached is kept and sent once NervesHub
  # sends the list again on join. NervesHubLink only carries the messages and
  # keeps the books: which components need each artifact, when to install, and
  # the retries are the installer's.
  #
  # The installer is called from a process of its own (`runner`), one list at
  # a time and in order, so it can report statuses back here while it runs
  # without waiting on itself.

  use GenServer

  alias NervesHubLink.Client
  alias NervesHubLink.Extensions.Components
  alias NervesHubLink.Extensions.Components.Config
  alias NervesHubLink.Extensions.Components.Store
  alias NervesHubLink.Extensions.Components.Update
  alias NervesHubLink.Extensions.Components.UpdateStatus

  require Logger

  # NervesHub takes progress at five a second, with a burst of twenty, per
  # device, and drops what is over. Each component sends at most one a second.
  @progress_per_second 5
  @progress_burst 20
  @progress_interval_ms 1_000

  # How soon to try again when progress is waiting for the bucket.
  @flush_retry_ms 200

  # The statuses a component can still be stopped from: it hasn't started
  # writing anything. `nil` is a component nothing has been reported for.
  @cancellable [nil, "queued", "waiting", "downloading", "retrying"]

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Take `components:target_versions`: the whole list, as NervesHub sent it."
  @spec target_versions(list()) :: :ok
  def target_versions(artifacts), do: cast({:target_versions, artifacts})

  @doc """
  Record a component's status and send it. Refused for a component the
  current list didn't name, and for one already finished with the update.
  """
  @spec report(String.t(), String.t(), term(), keyword()) ::
          :ok | {:error, String.t() | :unknown_update | :cancelled | :finished | :not_running}
  def report(update_id, serial, status, opts \\ []) do
    with {:ok, payload} <- UpdateStatus.new(update_id, serial, status, opts) do
      call({:report, payload})
    end
  end

  @doc "The latest copy of an update NervesHub has sent, with its newest `url`."
  @spec update(String.t()) :: {:ok, Update.t()} | {:error, :unknown_update | :not_running}
  def update(update_id), do: call({:update, update_id})

  @doc """
  The store's components have changed: work out again which components need
  each update, as a list that arrived before the store was filled, or a
  component added since, would otherwise wait for the next list. Does
  nothing when the extension isn't running.
  """
  @spec components_changed() :: :ok
  def components_changed(), do: cast(:components_changed)

  @doc """
  The device is starting a firmware update: stop every component that hasn't
  started installing. Does nothing when the extension isn't running.
  """
  @spec firmware_update_started() :: :ok
  def firmware_update_started(), do: cast(:firmware_update_started)

  defp cast(message) do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.cast(pid, message)
    end
  end

  defp call(message) do
    case GenServer.whereis(__MODULE__) do
      nil -> {:error, :not_running}
      pid -> GenServer.call(pid, message)
    end
  end

  @impl GenServer
  def init(opts) do
    now = System.monotonic_time(:millisecond)

    {:ok,
     %{
       # The current list, by update_id, each with the serials that need it,
       # in the order NervesHub sent them.
       updates: %{},
       order: [],
       # `{update_id, serial}` => the latest status (`nil` before one is
       # reported), whether it has been sent, and when.
       entries: %{},
       tokens: @progress_burst,
       refilled_at: now,
       flush_timer: nil,
       runner: spawn_link(&run_installer/0),
       firmware_updating?: Keyword.get(opts, :firmware_updating?, &firmware_updating?/0)
     }}
  end

  @impl GenServer
  def handle_cast({:target_versions, artifacts}, state) do
    updates = parse(artifacts)
    ids = MapSet.new(updates, & &1.update_id)
    firmware_updating? = state.firmware_updating?.()
    components = Store.components()

    state = forget_finished(state)

    departed =
      state.updates |> Map.keys() |> Enum.reject(&MapSet.member?(ids, &1)) |> MapSet.new()

    state =
      updates
      |> Enum.reduce(%{state | updates: %{}, order: []}, &track(&2, &1, components))
      |> Map.update!(:order, &Enum.reverse/1)
      |> cancel("it is no longer in the release", &MapSet.member?(departed, elem(&1, 0)))
      |> cancel_dropped_serials()
      |> cancel_all_if(firmware_updating?, "the device is updating its firmware")
      |> resend(ids)
      |> flush()

    plan(state, firmware_updating?)

    {:noreply, state}
  end

  def handle_cast(:components_changed, %{order: []} = state), do: {:noreply, state}

  def handle_cast(:components_changed, state) do
    components = Store.components()

    rechecked =
      state.order
      |> Enum.reduce(%{state | updates: %{}, order: []}, fn update_id, acc ->
        track(acc, Map.fetch!(state.updates, update_id), components)
      end)
      |> Map.update!(:order, &Enum.reverse/1)

    # Most changes (a name, whether it's reachable, when it was last seen)
    # don't touch which components need what, and the installer isn't
    # bothered for them.
    if serials(rechecked) == serials(state) do
      {:noreply, state}
    else
      firmware_updating? = state.firmware_updating?.()

      state =
        rechecked
        |> cancel_dropped_serials()
        |> cancel_all_if(firmware_updating?, "the device is updating its firmware")
        |> flush()

      plan(state, firmware_updating?)

      {:noreply, state}
    end
  end

  def handle_cast(:firmware_update_started, state) do
    state =
      state
      |> cancel("the device started a firmware update", fn _key -> true end)
      |> flush()

    plan(state, true)

    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:report, payload}, _from, state) do
    key = {payload["update_id"], payload["serial"]}

    case Map.fetch(state.entries, key) do
      :error ->
        {:reply, {:error, :unknown_update}, state}

      {:ok, %{payload: %{"status" => status} = last}} when status in ["installed", "failed"] ->
        {:reply, refuse(last, payload), state}

      {:ok, entry} ->
        # Starting to install once the device has started a firmware update
        # is refused, as the cancelling would have refused it had it got here
        # first. A component already installing carries on.
        if payload["status"] == "installing" and status(entry) in @cancellable and
             state.firmware_updating?.() do
          state = cancel(state, "the device is updating its firmware", &(&1 == key))
          {:reply, {:error, :cancelled}, flush(state)}
        else
          entries = Map.put(state.entries, key, %{entry | payload: payload, sent?: false})
          {:reply, :ok, flush(%{state | entries: entries})}
        end
    end
  end

  def handle_call({:update, update_id}, _from, state) do
    case Map.fetch(state.updates, update_id) do
      {:ok, update} -> {:reply, {:ok, update}, state}
      :error -> {:reply, {:error, :unknown_update}, state}
    end
  end

  @impl GenServer
  def handle_info({:flush, timer}, %{flush_timer: timer} = state),
    do: {:noreply, flush(%{state | flush_timer: nil})}

  # A timer replaced by a later one.
  def handle_info(_message, state), do: {:noreply, state}

  # Repeating what ended it is fine, as a device does after a restart. Anything
  # else is too late: `failed` is for good, and `installed` is settled by the
  # component's version, not by another status.
  defp refuse(last, payload) do
    cond do
      last["status"] == payload["status"] and last["reason"] == payload["reason"] -> :ok
      last["reason"] == "cancelled" -> {:error, :cancelled}
      true -> {:error, :finished}
    end
  end

  defp parse(artifacts) when is_list(artifacts) do
    artifacts
    |> Enum.flat_map(fn artifact ->
      case Update.parse(artifact) do
        {:ok, update} ->
          [update]

        {:error, reason} ->
          Logger.warning("[NervesHubLink.Extensions.Components] ignoring an update: #{reason}")
          []
      end
    end)
    |> Enum.uniq_by(& &1.update_id)
  end

  defp parse(artifacts) do
    Logger.warning(
      "[NervesHubLink.Extensions.Components] ignoring target_versions: artifacts must be a list, " <>
        "got #{inspect(artifacts, limit: 5)}"
    )

    []
  end

  # The components of the update's model that don't report its version yet,
  # less any already finished with this update_id. Each gets an entry, so a
  # status about it is known and it can be cancelled.
  defp track(state, update, components) do
    serials =
      for component <- components,
          Update.for_model?(update, component),
          not Update.up_to_date?(update, component),
          not finished?(state, {update.update_id, component["serial"]}),
          do: component["serial"]

    entries =
      Enum.reduce(serials, state.entries, fn serial, entries ->
        Map.put_new(entries, {update.update_id, serial}, %{
          payload: nil,
          sent?: true,
          sent_at: nil
        })
      end)

    %{
      state
      | updates: Map.put(state.updates, update.update_id, %{update | serials: serials}),
        order: [update.update_id | state.order],
        entries: entries
    }
  end

  defp serials(state), do: Map.new(state.updates, fn {id, update} -> {id, update.serials} end)

  defp finished?(state, key) do
    case state.entries[key] do
      %{payload: %{"status" => status}} -> UpdateStatus.final?(status)
      _entry -> false
    end
  end

  # Every matching component that hasn't started installing is reported
  # `failed` with `cancelled`. One already installing finishes.
  defp cancel(state, detail, cancel?) do
    entries =
      Map.new(state.entries, fn {{update_id, serial} = key, entry} ->
        if cancel?.(key) and status(entry) in @cancellable do
          payload = %{
            "update_id" => update_id,
            "serial" => serial,
            "status" => "failed",
            "reason" => "cancelled",
            "detail" => detail
          }

          {key, %{entry | payload: payload, sent?: false}}
        else
          {key, entry}
        end
      end)

    %{state | entries: entries}
  end

  # A component its update still names, but no longer in its `serials`: it
  # has gone from the device, or reports the version some other way.
  defp cancel_dropped_serials(state) do
    cancel(state, "the component is up to date or no longer on the device", fn {id, serial} ->
      case state.updates do
        %{^id => update} -> serial not in update.serials
        _updates -> false
      end
    end)
  end

  defp cancel_all_if(state, true, detail), do: cancel(state, detail, fn _key -> true end)
  defp cancel_all_if(state, false, _detail), do: state

  defp status(%{payload: nil}), do: nil
  defp status(%{payload: payload}), do: payload["status"]

  # NervesHub sends the list when the device joins, and the device answers
  # with the latest status it has for each component the list names.
  defp resend(state, ids) do
    entries =
      Map.new(state.entries, fn {{update_id, _serial} = key, entry} ->
        if MapSet.member?(ids, update_id) and entry.payload != nil,
          do: {key, %{entry | sent?: false}},
          else: {key, entry}
      end)

    %{state | entries: entries}
  end

  # What hasn't been sent goes now: a component's last status, never dropped,
  # and progress as the device's bucket and the second per component allow,
  # the component that has waited longest first, so every one gets a turn.
  # A push that fails means the extension is detached; everything waits for
  # the list NervesHub sends when it attaches again.
  defp flush(state) do
    now = System.monotonic_time(:millisecond)
    state = refill(state, now)

    {progress, never_held} =
      state.entries
      |> Enum.filter(fn {_key, entry} -> not entry.sent? end)
      |> Enum.sort_by(fn {key, entry} -> {entry.sent_at != nil, entry.sent_at, key} end)
      |> Enum.split_with(fn {_key, entry} -> UpdateStatus.progress?(status(entry)) end)

    {state, result} =
      Enum.reduce_while(never_held ++ progress, {state, :sent}, fn {key, entry},
                                                                   {state, result} ->
        cond do
          not UpdateStatus.progress?(status(entry)) -> send_entry(state, key, entry, now, result)
          ready?(state, entry, now) -> send_entry(state, key, entry, now, result)
          true -> {:cont, {state, :waiting}}
        end
      end)

    if result == :waiting, do: schedule_flush(state), else: state
  end

  defp ready?(state, entry, now) do
    state.tokens >= 1 and (entry.sent_at == nil or now - entry.sent_at >= @progress_interval_ms)
  end

  defp send_entry(state, key, entry, now, result) do
    case push("update_status", entry.payload) do
      {:ok, _ref} ->
        tokens =
          if UpdateStatus.progress?(status(entry)), do: state.tokens - 1, else: state.tokens

        entries = Map.put(state.entries, key, %{entry | sent?: true, sent_at: now})
        {:cont, {%{state | entries: entries, tokens: tokens}, result}}

      {:error, reason} ->
        Logger.debug(
          "[NervesHubLink.Extensions.Components] update status not sent: #{inspect(reason)}"
        )

        {:halt, {state, :detached}}
    end
  end

  defp refill(state, now) do
    tokens =
      min(
        @progress_burst,
        state.tokens + (now - state.refilled_at) * @progress_per_second / 1_000
      )

    %{state | tokens: tokens, refilled_at: now}
  end

  defp schedule_flush(%{flush_timer: nil} = state) do
    timer = make_ref()
    _ = Process.send_after(self(), {:flush, timer}, @flush_retry_ms)
    %{state | flush_timer: timer}
  end

  defp schedule_flush(state), do: state

  # An update that has left the list is kept until every component of it has
  # finished and said so, and then until the next list, so an installer that
  # was about to start a cancelled one is told it was cancelled. Its
  # components can't be reported on after that.
  defp forget_finished(state) do
    entries =
      Map.reject(state.entries, fn {{update_id, _serial}, entry} ->
        not Map.has_key?(state.updates, update_id) and entry.sent? and
          (entry.payload == nil or UpdateStatus.final?(status(entry)))
      end)

    %{state | entries: entries}
  end

  # What the installer has left to do: each update in the list's order, with
  # the components that haven't finished it. Nothing while the device is
  # updating its firmware.
  defp plan(state, true = _firmware_updating?), do: send(state.runner, {:plan, []})

  defp plan(state, false) do
    updates =
      state.order
      |> Enum.map(&Map.fetch!(state.updates, &1))
      |> Enum.map(fn update ->
        %{
          update
          | serials: Enum.reject(update.serials, &finished?(state, {update.update_id, &1}))
        }
      end)
      |> Enum.reject(&(&1.serials == []))

    send(state.runner, {:plan, updates})
  end

  # The runner: calls the installer with each plan in turn. Plans that arrive
  # while it is busy are skipped for the latest, which is the whole list.
  defp run_installer() do
    receive do
      {:plan, updates} ->
        updates |> latest_plan() |> install()
        run_installer()
    end
  end

  defp latest_plan(updates) do
    receive do
      {:plan, newer} -> latest_plan(newer)
    after
      0 -> updates
    end
  end

  defp install(updates) do
    installer = Config.installer()

    case call_installer(installer, updates) do
      :ok -> :ok
      :unsupported -> not_applicable(updates)
      other -> warn_installer(installer, "returned #{inspect(other)}")
    end
  catch
    kind, reason -> warn_installer(Config.installer(), "#{kind}: #{inspect(reason)}")
  end

  defp call_installer(:client, updates), do: Client.components_updates_available(updates)

  defp call_installer({module, function, args}, updates),
    do: apply(module, function, args ++ [updates])

  defp call_installer(module, updates), do: module.updates_available(updates)

  defp not_applicable(updates) do
    for update <- updates, serial <- update.serials do
      _ =
        report(update.update_id, serial, :failed,
          reason: :not_applicable,
          detail: "the device has no installer for component updates"
        )
    end

    :ok
  end

  defp warn_installer(installer, message) do
    Logger.warning(
      "[NervesHubLink.Extensions.Components] installer #{inspect(installer)} #{message}"
    )
  end

  defp push(event, payload) do
    Components.push(event, payload)
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp firmware_updating?() do
    case GenServer.whereis(NervesHubLink.UpdateManager) do
      nil -> false
      pid -> NervesHubLink.UpdateManager.status(pid) == :updating
    end
  catch
    :exit, _reason -> false
  end
end
