# SPDX-FileCopyrightText: 2023 Eric Oestrich
# SPDX-FileCopyrightText: 2024 Connor Rigby
# SPDX-FileCopyrightText: 2024 Frank Hunleth
# SPDX-FileCopyrightText: 2024 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.UpdateManager do
  @moduledoc """
  GenServer responsible for brokering messages between:
    * an external controlling process
    * FWUP
    * HTTP

  Should be started in a supervision tree
  """
  use GenServer

  alias NervesHubLink.Alarms
  alias NervesHubLink.Client
  alias NervesHubLink.Extensions.Components.Updates, as: ComponentUpdates
  alias NervesHubLink.FwupConfig
  alias NervesHubLink.Message.UpdateInfo
  alias NervesHubLink.Socket
  alias NervesHubLink.UpdateManager
  alias NervesHubLink.UpdateManager.Updater

  require Logger

  @type status :: :idle | :updating

  defmodule State do
    @moduledoc false

    @type t :: %__MODULE__{
            current_update_id: nil | String.t(),
            fwup_config: FwupConfig.t(),
            status: UpdateManager.status(),
            update_info: nil | UpdateInfo.t(),
            updater: nil | Updater.t(),
            updater_pid: nil | pid()
          }

    defstruct current_update_id: nil,
              fwup_config: nil,
              status: :idle,
              update_info: nil,
              updater: nil,
              updater_pid: nil
  end

  @doc """
  Must be called when an update payload is dispatched from
  NervesHub. The map must contain a `"firmware_url"` key.
  """
  @spec apply_update(GenServer.server(), UpdateInfo.t(), list(String.t())) ::
          UpdateManager.status()
  def apply_update(manager \\ __MODULE__, %UpdateInfo{} = update_info, fwup_public_keys) do
    GenServer.call(manager, {:apply_update, update_info, fwup_public_keys})
  end

  @doc """
  Returns the current status of the update manager
  """
  @spec status(GenServer.server()) :: UpdateManager.status()
  def status(manager \\ __MODULE__) do
    GenServer.call(manager, :status)
  end

  @doc """
  Returns the UUID of the currently downloading firmware, or nil.
  """
  @spec currently_downloading_uuid(GenServer.server()) :: uuid :: String.t() | nil
  def currently_downloading_uuid(manager \\ __MODULE__) do
    GenServer.call(manager, :currently_downloading_uuid)
  end

  @doc """
  Returns the `update_id` of the update this device is working on, or nil.

  That is from taking the update until the device reboots, so an update that
  installed and is waiting for its reboot still counts. It is nil when the
  update fails, or when NervesHub didn't send an `update_id` with it.
  """
  @spec current_update_id(GenServer.server()) :: String.t() | nil
  def current_update_id(manager \\ __MODULE__) do
    GenServer.call(manager, :current_update_id)
  end

  @doc """
  Change `Updater` used for the next firmware update.

  `Updater`s orchestrate firmware downloads and installation.
  """
  @spec change_updater(GenServer.server(), Updater.t()) :: :ok
  def change_updater(manager \\ __MODULE__, updater) do
    GenServer.cast(manager, {:change_updater, updater})
  end

  @doc false
  @spec child_spec({FwupConfig.t(), Updater.t()}) :: Supervisor.child_spec()
  def child_spec({%FwupConfig{} = fwup_config, updater}) do
    %{
      start: {__MODULE__, :start_link, [{fwup_config, updater}, [name: __MODULE__]]},
      id: __MODULE__
    }
  end

  @doc false
  @spec start_link({FwupConfig.t(), Updater.t()}, GenServer.options()) :: GenServer.on_start()
  def start_link({%FwupConfig{} = fwup_config, updater}, opts \\ []) do
    GenServer.start_link(__MODULE__, [fwup_config, updater], opts)
  end

  @impl GenServer
  def init([%FwupConfig{} = fwup_config, updater]) do
    fwup_config = FwupConfig.validate!(fwup_config)

    # listen for updaters dying
    Process.flag(:trap_exit, true)

    {:ok, %State{fwup_config: fwup_config, updater: updater}}
  end

  @impl GenServer
  def handle_call(
        {:apply_update, %UpdateInfo{} = update, fwup_public_keys},
        _from,
        %State{} = state
      ) do
    state = maybe_update_firmware(update, fwup_public_keys, state)
    {:reply, state.status, state}
  end

  def handle_call(:currently_downloading_uuid, _from, %State{update_info: nil} = state) do
    {:reply, nil, state}
  end

  def handle_call(:currently_downloading_uuid, _from, %State{} = state) do
    {:reply, state.update_info.firmware_meta.uuid, state}
  end

  def handle_call(:current_update_id, _from, %State{} = state) do
    {:reply, state.current_update_id, state}
  end

  def handle_call(:status, _from, %State{} = state) do
    {:reply, state.status, state}
  end

  @impl GenServer
  def handle_cast({:change_updater, updater}, state) do
    {:noreply, %{state | updater: updater}}
  end

  @impl GenServer
  def handle_info(
        {:EXIT, updater_pid, {:shutdown, :update_complete}},
        %State{updater_pid: updater_pid} = state
      ) do
    Alarms.clear_alarm(NervesHubLink.UpdateInProgress)
    Logger.info("[NervesHubLink:UpdateManager] Update completed successfully")
    send_update_status(:completed, state.update_info)
    Client.initiate_reboot()

    # NervesHub keeps the update in progress until the device rejoins on the new
    # firmware, so `current_update_id` stays until the reboot, however long the
    # client puts it off.
    {:noreply, %State{state | status: :idle, updater_pid: nil, update_info: nil}}
  end

  def handle_info(
        {:EXIT, updater_pid, {:shutdown, {:error, reason}}},
        %State{updater_pid: updater_pid} = state
      ) do
    Alarms.clear_alarm(NervesHubLink.UpdateInProgress)
    Logger.error("[NervesHubLink:UpdateManager] Update failed with reason : #{inspect(reason)}")
    {:noreply, update_failed(state, "Update failed : #{inspect(reason)}")}
  end

  def handle_info(
        {:EXIT, updater_pid, {:shutdown, {:download_error, reason}}},
        %State{updater_pid: updater_pid} = state
      ) do
    Alarms.clear_alarm(NervesHubLink.UpdateInProgress)
    Logger.error("[NervesHubLink:UpdateManager] Download failed with reason : #{inspect(reason)}")
    {:noreply, update_failed(state, "Download failed : #{inspect(reason)}")}
  end

  def handle_info(
        {:EXIT, updater_pid, {:shutdown, {:fwup_error, reason}}},
        %State{updater_pid: updater_pid} = state
      ) do
    Alarms.clear_alarm(NervesHubLink.UpdateInProgress)
    Logger.error("[NervesHubLink:UpdateManager] FWUP failed with reason : #{inspect(reason)}")
    {:noreply, update_failed(state, "FWUP error : #{inspect(reason)}")}
  end

  def handle_info({:EXIT, _, _} = msg, state) do
    Alarms.clear_alarm(NervesHubLink.UpdateInProgress)

    Logger.error(
      "[NervesHubLink:UpdateManager] Unexpected :EXIT : pid #{inspect(msg)}, state #{inspect(state)}"
    )

    {:noreply, update_failed(state, "Unexpected error : #{inspect(msg)}")}
  end

  # Reports the failure against the update that failed, and forgets it, so a
  # later join doesn't ask NervesHub to keep it going.
  @spec update_failed(State.t(), String.t()) :: State.t()
  defp update_failed(%State{} = state, reason) do
    send_update_status({:failed, reason}, state.update_info)

    %State{
      state
      | status: :idle,
        updater_pid: nil,
        update_info: nil,
        current_update_id: nil
    }
  end

  @spec maybe_update_firmware(UpdateInfo.t(), [binary()], State.t()) :: State.t()
  defp maybe_update_firmware(
         %UpdateInfo{} = _update_info,
         _fwup_public_keys,
         %State{status: :updating} = state
       ) do
    # Received an update message from NervesHub, but we're already in progress.
    # It could be because the deployment/device was edited making a duplicate
    # update message or a new deployment was created. Either way, lets not
    # interrupt FWUP and let the task finish. After update and reboot, the
    # device will check-in and get an update message if it was actually new and
    # required
    state
  end

  defp maybe_update_firmware(%UpdateInfo{} = update_info, fwup_public_keys, %State{} = state) do
    if FwupConfig.signing_keys_available?(fwup_public_keys) do
      update_firmware(update_info, fwup_public_keys, state)
    else
      # Without a public key `fwup` applies the firmware without checking its
      # signature, so refuse the update rather than install an unverified image.
      Logger.error(
        "[NervesHubLink:UpdateManager] Refusing firmware update : no public keys are available to verify the firmware signature"
      )

      send_update_status(
        {:failed, "Refusing unverified firmware : no public keys available"},
        update_info
      )

      state
    end
  end

  @spec update_firmware(UpdateInfo.t(), [binary()], State.t()) :: State.t()
  defp update_firmware(%UpdateInfo{} = update_info, fwup_public_keys, %State{} = state) do
    send_update_status(:received, update_info)

    case Client.update_available(update_info) do
      :apply ->
        Logger.info("[NervesHubLink:UpdateManager] Starting firmware update")

        # Component updates that haven't started installing stop for the
        # firmware, as the components contract asks.
        ComponentUpdates.firmware_update_started()

        {:ok, updater_pid} =
          state.updater.start_update(update_info, state.fwup_config, fwup_public_keys)

        Alarms.set_alarm({NervesHubLink.UpdateInProgress, []})

        %State{
          state
          | status: :updating,
            updater_pid: updater_pid,
            update_info: update_info,
            current_update_id: update_info.update_id
        }

      :ignore ->
        send_update_status({:ignored, ""}, update_info)
        Logger.info("[NervesHubLink:UpdateManager] Ignoring firmware update")
        state

      {:ignore, reason} ->
        send_update_status({:ignored, reason}, update_info)
        Logger.info("[NervesHubLink:UpdateManager] Ignoring firmware update : #{reason}")
        state

      {:reschedule, ms} ->
        mins = round(ms / 60_000)
        delay_for = if(mins < 5, do: 5, else: mins)
        send_update_status({:reschedule, delay_for}, update_info)

        Logger.info(
          "[NervesHubLink:UpdateManager] Requesting Hub reschedule firmware update for #{delay_for} minutes"
        )

        state

      {:reschedule, mins, reason} ->
        delay_for = if(mins < 5, do: 5, else: mins) |> round()
        send_update_status({:reschedule, delay_for, reason}, update_info)

        Logger.info(
          "[NervesHubLink:UpdateManager] Requesting Hub reschedule firmware update for #{delay_for} minutes"
        )

        state
    end
  end

  # Every report the manager sends is about a particular update, so it names
  # that update rather than leaving the socket to assume the one in progress.
  # That matters for an offer that isn't taken, and for a failure, which the
  # socket may push after the manager has moved on.
  @spec send_update_status(NervesHubLink.update_status(), UpdateInfo.t() | nil) :: :ok
  defp send_update_status(status, %UpdateInfo{update_id: update_id}),
    do: Socket.send_update_status(Socket, status, update_id)

  defp send_update_status(status, nil), do: Socket.send_update_status(Socket, status, nil)
end
