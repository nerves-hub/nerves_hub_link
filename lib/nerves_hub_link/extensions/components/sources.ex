# SPDX-FileCopyrightText: 2026 Lars Wikman
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.Sources do
  @moduledoc false

  # Asks each source (see `Components.Source`) for its components and
  # readings: once at start, every `sources_interval_seconds` after that, and
  # whenever NervesHub asks for the set, so the snapshot answering it is
  # current.
  #
  # Started with the store, from application start, so a source's components
  # are in the set before NervesHub first asks for it.
  #
  # Readings are only reported while they can be sent: the extension is
  # attached and the extensions channel is joined. Both, because a dropped
  # connection doesn't detach extensions. A source's readings are taken on a
  # timer whether anyone is listening or not, and held readings share a buffer
  # with the application's: a device that spent a day offline would otherwise
  # fill it with interface counters and drop the application's readings to
  # make room. Network interface counters are totals, so a reading not taken
  # while offline loses nothing.

  use GenServer

  alias NervesHubLink.Extensions.Components
  alias NervesHubLink.Extensions.Components.Component
  alias NervesHubLink.Extensions.Components.Config
  alias NervesHubLink.Extensions.Components.Store
  alias NervesHubLink.Socket

  require Logger

  @doc """
  Start asking the sources.

  ## Options

    * `:sources` - as `{module, opts}`. Defaults to `Config.sources/0`.
    * `:interval_ms` - how often to ask. Defaults to `Config.sources_interval/0`.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Ask every source now, and return once their answers are in the store.

  Returns straight away when no sources are running, and gives up after
  `timeout` milliseconds: NervesHub is answered with the set as it stands
  either way.
  """
  @spec refresh(timeout()) :: :ok
  def refresh(timeout) do
    case GenServer.whereis(__MODULE__) do
      nil -> :ok
      pid -> GenServer.call(pid, :refresh, timeout)
    end
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init(opts) do
    sources =
      opts
      |> Keyword.get_lazy(:sources, &Config.sources/0)
      |> Enum.filter(&usable?/1)

    state = %{
      sources: sources,
      interval: Keyword.get_lazy(opts, :interval_ms, &Config.sources_interval/0),
      timer: nil,
      # The last readings reported for each component, so ones that haven't
      # changed aren't reported again.
      reported: %{}
    }

    {:ok, state, {:continue, :ask}}
  end

  @impl GenServer
  def handle_continue(:ask, state), do: {:noreply, ask_all(state)}

  @impl GenServer
  def handle_call(:refresh, _from, state), do: {:reply, :ok, ask_all(state)}

  @impl GenServer
  def handle_info({:ask, timer}, %{timer: timer} = state), do: {:noreply, ask_all(state)}

  # A timer replaced by an ask NervesHub prompted.
  def handle_info(_message, state), do: {:noreply, state}

  # A socket that is busy, or not running, counts as not connected.
  defp sendable?() do
    GenServer.whereis(Components) != nil and Socket.check_connection(:extensions) == true
  catch
    :exit, _reason -> false
  end

  defp usable?({module, _opts}) do
    if Code.ensure_loaded?(module) and function_exported?(module, :components, 1) do
      true
    else
      Logger.warning(
        "[NervesHubLink.Extensions.Components] ignoring source #{inspect(module)}: " <>
          "it doesn't implement NervesHubLink.Extensions.Components.Source"
      )

      false
    end
  end

  defp ask_all(state) do
    sendable? = sendable?()

    # Forgotten while they can't be sent, so the first readings once they can
    # are all sent, whether or not they changed.
    state = if sendable?, do: state, else: %{state | reported: %{}}

    state =
      Enum.reduce(state.sources, state, fn source, state ->
        :ok = update_components(source)
        if sendable?, do: report_readings(source, state), else: state
      end)

    timer = make_ref()
    _ = Process.send_after(self(), {:ask, timer}, state.interval)
    %{state | timer: timer}
  end

  defp update_components({module, opts} = source) do
    case ask(module, :components, opts) do
      {:ok, components} when is_list(components) ->
        _ = Store.set_source(source, checked(module, components))
        :ok

      {:ok, other} ->
        unexpected(module, :components, other)

      :error ->
        :ok
    end
  end

  defp checked(module, components) do
    Enum.flat_map(components, fn component ->
      case Component.new(component) do
        {:ok, entry} ->
          [entry]

        {:error, reason} ->
          Logger.warning(
            "[NervesHubLink.Extensions.Components] left out a component from #{inspect(module)}: " <>
              "#{reason}: #{inspect(component, limit: 10)}"
          )

          []
      end
    end)
  end

  defp report_readings({module, opts}, state) do
    if function_exported?(module, :readings, 1) do
      case ask(module, :readings, opts) do
        {:ok, readings} when is_list(readings) ->
          Enum.reduce(readings, state, &report(module, &1, &2))

        {:ok, other} ->
          unexpected(module, :readings, other)
          state

        :error ->
          state
      end
    else
      state
    end
  end

  defp report(module, {namespace, serial, readings}, state) when is_map(readings) do
    key = {to_string(namespace), serial}

    if Map.get(state.reported, key) == readings do
      state
    else
      case Components.report_readings(namespace, serial, readings) do
        :ok ->
          put_in(state.reported[key], readings)

        # Something about the readings NervesHub would refuse. Anything else,
        # such as the store not running, isn't the source's doing.
        {:error, reason} when is_binary(reason) ->
          Logger.warning(
            "[NervesHubLink.Extensions.Components] left out readings from #{inspect(module)} " <>
              "for #{namespace} #{serial}: #{reason}"
          )

          state

        {:error, _reason} ->
          state
      end
    end
  end

  defp report(_module, other, state) do
    Logger.warning(
      "[NervesHubLink.Extensions.Components] ignoring readings #{inspect(other, limit: 5)}: " <>
        "expected {namespace, serial, readings}"
    )

    state
  end

  # One source that raises costs its own answer this round, and nobody else's.
  defp ask(module, callback, opts) do
    {:ok, apply(module, callback, [opts])}
  rescue
    error ->
      Logger.warning(
        "[NervesHubLink.Extensions.Components] #{inspect(module)}.#{callback}/1 raised: " <>
          Exception.message(error)
      )

      :error
  catch
    kind, reason ->
      Logger.warning(
        "[NervesHubLink.Extensions.Components] #{inspect(module)}.#{callback}/1 failed: " <>
          Exception.format_banner(kind, reason)
      )

      :error
  end

  defp unexpected(module, callback, other) do
    Logger.warning(
      "[NervesHubLink.Extensions.Components] #{inspect(module)}.#{callback}/1 returned " <>
        "#{inspect(other, limit: 5)}, expected a list"
    )

    :ok
  end
end
