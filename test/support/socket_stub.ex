# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Support.SocketStub do
  @moduledoc """
  Stands in for `NervesHubLink.Socket` so that tests can observe the status
  updates that would otherwise be pushed to NervesHub.

  `NervesHubLink.send_update_status/1` casts to the process registered as
  `NervesHubLink.Socket`. Without a process under that name the cast is silently
  dropped, so anything that reports progress looks like it is working even when
  it isn't. Registering this stub instead forwards each status to the test
  process as `{:update_status, status}`.

  Connection checks answer that every channel is joined, until a test says
  otherwise with `set_connected/1`.
  """

  use GenServer

  @spec start_link(pid()) :: GenServer.on_start()
  def start_link(test_pid) do
    GenServer.start_link(__MODULE__, test_pid, name: NervesHubLink.Socket)
  end

  @doc "Make connection checks answer `connected?`."
  @spec set_connected(boolean()) :: :ok
  def set_connected(connected?) do
    GenServer.call(NervesHubLink.Socket, {:set_connected, connected?})
  end

  @impl GenServer
  def init(test_pid) do
    {:ok, %{test_pid: test_pid, connected?: true}}
  end

  @impl GenServer
  def handle_cast({:send_update_status, status}, state) do
    send(state.test_pid, {:update_status, status})
    {:noreply, state}
  end

  def handle_cast(message, state) do
    send(state.test_pid, {:socket_cast, message})
    {:noreply, state}
  end

  @impl GenServer
  def handle_call({:push, topic, event, payload}, _from, state) do
    send(state.test_pid, {:pushed, topic, event, payload})
    {:reply, {:ok, make_ref()}, state}
  end

  def handle_call({:check_connection, _channel}, _from, state) do
    {:reply, state.connected?, state}
  end

  def handle_call({:set_connected, connected?}, _from, state) do
    {:reply, :ok, %{state | connected?: connected?}}
  end
end
