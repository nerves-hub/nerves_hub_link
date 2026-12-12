# SPDX-FileCopyrightText: 2021 Connor Rigby
# SPDX-FileCopyrightText: 2021 Frank Hunleth
# SPDX-FileCopyrightText: 2021 Jon Carstens
# SPDX-FileCopyrightText: 2023 Ben Youngblood
# SPDX-FileCopyrightText: 2023 Eric Oestrich
# SPDX-FileCopyrightText: 2024 Josh Kalderimis
# SPDX-FileCopyrightText: 2024 Lars Wikman
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Socket do
  @moduledoc false

  use Slipstream

  alias NervesHubLink.Alarms
  alias NervesHubLink.ArchiveManager
  alias NervesHubLink.Client
  alias NervesHubLink.Configurator
  alias NervesHubLink.Configurator.SharedSecret
  alias NervesHubLink.Extensions
  alias NervesHubLink.FwupConfig
  alias NervesHubLink.Message.ArchiveInfo
  alias NervesHubLink.Message.UpdateInfo
  alias NervesHubLink.NetworkInterface
  alias NervesHubLink.SupportScriptsManager
  alias NervesHubLink.UpdateManager
  alias NervesHubLink.UploadFile

  alias Mint.WebSocket.UpgradeFailureError

  require Logger

  @console_topic "console"
  @device_topic "device"
  @extensions_topic "extensions"

  @firmware_validation_check_interval :timer.seconds(10)

  # How long to wait for NervesHub's answer to a device-initiated update request.
  # Generous: the answer involves the platform resolving a deployment group and,
  # for a request, signing a firmware URL.
  @update_request_timeout :timer.seconds(30)
  @update_request_call_timeout @update_request_timeout + :timer.seconds(5)

  # How long to wait on the connection process when working out which network
  # interface is in use. Short, because nothing depends on the answer.
  @connection_state_timeout 500

  @max_redirects 2

  # How long to wait for the connection to close once a device has said it is
  # going to sleep, and for the whole call: the push, the close, and a margin.
  @sleep_close_timeout :timer.seconds(5)
  @sleep_call_timeout :timer.seconds(15)

  # The longest delay `Process.send_after/3` takes, about 49 days. A device
  # can say it will sleep for longer than that.
  @max_timer_ms 4_294_967_295

  @spec start_link(Configurator.Config.t(), GenServer.options()) :: GenServer.on_start()
  def start_link(config, opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, config, opts)
  end

  @spec reconnect!(GenServer.server()) :: :ok
  def reconnect!(server \\ __MODULE__) do
    GenServer.cast(server, :reconnect)
  end

  @spec send_update_status(GenServer.server(), NervesHubLink.update_status()) :: :ok
  def send_update_status(server \\ __MODULE__, status) do
    GenServer.cast(server, {:send_update_status, status})
  end

  # A report about a particular update, named by the `update_id` NervesHub sent
  # with it, or nil when it sent none. `send_update_status/2` is for reports
  # that don't say, which are about the update in progress.
  @doc false
  @spec send_update_status(GenServer.server(), NervesHubLink.update_status(), String.t() | nil) ::
          :ok
  def send_update_status(server, status, update_id) do
    GenServer.cast(server, {:send_update_status, status, update_id})
  end

  @spec check_connection(GenServer.server(), atom()) :: boolean()
  def check_connection(server \\ __MODULE__, type) do
    GenServer.call(server, {:check_connection, type})
  end

  @spec send_file(GenServer.server(), Path.t()) :: :ok | {:error, :too_large | File.posix()}
  def send_file(server \\ __MODULE__, file_path) do
    GenServer.call(server, {:send_file, file_path})
  end

  @doc false
  @spec start_uploading(GenServer.server(), String.t()) :: :ok | :error
  def start_uploading(server \\ __MODULE__, filename) do
    GenServer.call(server, {:start_uploading, filename})
  end

  @doc false
  @spec upload_data(GenServer.server(), String.t(), any(), any()) :: :ok | :error
  def upload_data(server \\ __MODULE__, filename, index, chunk) do
    GenServer.call(server, {:upload_data, filename, index, chunk})
  end

  @doc false
  @spec finish_uploading(GenServer.server(), String.t()) :: :ok | :error
  def finish_uploading(server \\ __MODULE__, filename) do
    GenServer.call(server, {:finish_uploading, filename})
  end

  @doc """
  Cancel an ongoing upload

  Escape hatch for uploading files via the console, kill the upload
  process to stop uploading.
  """
  @spec cancel_upload(GenServer.server()) :: :ok | :error
  def cancel_upload(server \\ __MODULE__) do
    GenServer.call(server, :cancel_upload)
  end

  @doc """
  Return whether an IEx or other console session is active
  """
  @spec console_active?(GenServer.server()) :: boolean()
  def console_active?(server \\ __MODULE__) do
    GenServer.call(server, :console_active?)
  end

  @doc """
  How this device receives firmware, as NervesHub last reported it.

  `nil` until NervesHub says — a server too old to know about update modes never
  will, and the device keeps taking updates exactly as it did before.
  """
  @spec update_mode(GenServer.server()) :: NervesHubLink.update_mode() | nil
  def update_mode(server \\ __MODULE__) do
    GenServer.call(server, :update_mode)
  end

  @doc """
  Whether NervesHub allows this device to manage its own updates.
  """
  @spec managed_updates_allowed?(GenServer.server()) :: boolean()
  def managed_updates_allowed?(server \\ __MODULE__) do
    GenServer.call(server, :managed_updates_allowed?)
  end

  @doc """
  Ask NervesHub whether there is firmware waiting for this device.
  """
  @spec check_for_update(GenServer.server()) ::
          {:ok, %{available?: boolean(), firmware_meta: map() | nil}} | {:error, term()}
  def check_for_update(server \\ __MODULE__) do
    GenServer.call(server, :check_for_update, @update_request_call_timeout)
  end

  @doc """
  Ask NervesHub for the firmware itself, and start applying it.
  """
  @spec start_update(GenServer.server()) :: :ok | {:error, term()}
  def start_update(server \\ __MODULE__) do
    GenServer.call(server, :start_update, @update_request_call_timeout)
  end

  @doc """
  Ask NervesHub to change how this device receives firmware.
  """
  @spec set_update_mode(GenServer.server(), :automatic | :device_managed) ::
          :ok | {:error, term()}
  def set_update_mode(server \\ __MODULE__, mode) when mode in [:automatic, :device_managed] do
    GenServer.call(server, {:set_update_mode, mode}, @update_request_call_timeout)
  end

  @doc """
  Tell NervesHub this device is about to sleep, then close the connection.

  The connection stays closed until `reconnect!/1`, or until `duration_ms` has
  passed when one was given.
  """
  @spec going_to_sleep(GenServer.server(), :deep | :light, pos_integer() | nil) ::
          :ok | {:error, term()}
  def going_to_sleep(server \\ __MODULE__, mode, duration_ms) do
    GenServer.call(server, {:going_to_sleep, mode, duration_ms}, @sleep_call_timeout)
  end

  @spec push_extensions_message(
          GenServer.server(),
          event :: String.t(),
          message :: Slipstream.json_serializable() | {:binary, binary()}
        ) :: {:ok, Slipstream.push_reference()} | {:error, reason :: term()}
  def push_extensions_message(server \\ __MODULE__, event, message) do
    GenServer.call(server, {:push, @extensions_topic, event, message})
  end

  @impl Slipstream
  def init(config) do
    Alarms.set_alarm({NervesHubLink.Disconnected, []})

    alarm_if_firmware_auto_reverted()

    socket =
      new_socket()
      |> assign(config: config)
      |> assign(params: config.params)
      |> assign(remote_iex: config.remote_iex)
      |> assign(iex_pid: nil)
      |> assign(iex_timer: nil)
      |> assign(uploader_pid: nil)
      |> assign(data_path: config.data_path)
      |> assign(started_at: System.monotonic_time(:millisecond))
      |> assign(connected_at: nil)
      |> assign(joined_at: nil)
      |> assign(firmware_validation_timer_pid: nil)
      |> assign(redirect_count: 0)
      |> assign(update_mode: nil)
      |> assign(managed_updates_allowed: false)
      |> assign(pending_update_requests: %{})
      |> assign(asleep: false)
      |> assign(wake_timer: nil)
      |> assign(credential_failures: 0)
      |> assign(credentials_timer: nil)

    if config.connect_wait_for_network do
      schedule_network_availability_check()
      {:ok, socket}
    else
      {:ok, socket, {:continue, :connect}}
    end
  end

  @impl Slipstream
  def handle_continue(:connect, socket) do
    case with_usable_credentials(socket, false) do
      {:ok, socket} -> {:noreply, open_connection(socket)}
      {:wait, socket} -> {:noreply, socket}
    end
  end

  defp open_connection(%{assigns: %{config: config}} = socket) do
    Logger.info("[NervesHubLink] connecting to #{config.socket[:url].host}")

    {uri, serializer} = serializer_for(config)

    opts = [
      mint_opts: mint_opts(config),
      extensions: mint_extensions(config),
      headers: config.socket[:headers] || [],
      uri: uri,
      rejoin_after_msec: List.flatten([config.rejoin_after]),
      reconnect_after_msec: config.socket[:reconnect_after_msec],
      heartbeat_interval_msec: config.heartbeat_interval_msec,
      serializer: serializer,
      # Lets tests drive this client with `Slipstream.SocketTest` instead of
      # opening a real connection.
      test_mode?: config.socket[:test_mode?] == true
    ]

    socket = connect!(socket, opts)

    Process.flag(:trap_exit, true)

    socket
  end

  @impl Slipstream
  def handle_connect(%{assigns: %{config: config}} = socket) do
    Logger.info("[NervesHubLink] connection to #{config.socket[:url].host} succeeded")

    device_join_params = device_join_params(socket)

    socket =
      socket
      |> assign(params: device_join_params)
      |> join(@device_topic, device_join_params)
      |> maybe_join_console()
      |> assign(connected_at: System.monotonic_time(:millisecond))
      |> assign(redirect_count: 0)
      |> assign(credential_failures: 0)

    Alarms.clear_alarm(NervesHubLink.Disconnected)

    Client.connected()

    socket = schedule_firmware_validation_status_check(socket)

    {:ok, socket}
  end

  @impl Slipstream
  def handle_join(@device_topic, _reply, socket) do
    Logger.debug("[#{inspect(__MODULE__)}] Joined Device channel")

    send(self(), :get_network_interface)

    {:ok, assign(socket, joined_at: System.monotonic_time(:millisecond))}
  end

  def handle_join(@console_topic, _reply, socket) do
    Logger.debug("[#{inspect(__MODULE__)}] Joined Console channel")
    {:ok, socket}
  end

  def handle_join(@extensions_topic, extensions, socket) do
    Extensions.attach(extensions)
    Logger.debug("[#{inspect(__MODULE__)}] Joined Extensions channel")
    {:ok, socket}
  end

  def handle_call({:check_connection, :device}, _from, socket) do
    {:reply, joined?(socket, @device_topic), socket}
  end

  @impl Slipstream
  def handle_call({:check_connection, :console}, _from, socket) do
    {:reply, joined?(socket, @console_topic), socket}
  end

  def handle_call({:check_connection, :extensions}, _from, socket) do
    {:reply, joined?(socket, @extensions_topic), socket}
  end

  def handle_call({:check_connection, :socket}, _from, socket) do
    {:reply, connected?(socket), socket}
  end

  def handle_call(:console_active?, _from, socket) do
    {:reply, socket.assigns.iex_pid != nil, socket}
  end

  def handle_call(:update_mode, _from, socket) do
    {:reply, socket.assigns.update_mode, socket}
  end

  def handle_call(:managed_updates_allowed?, _from, socket) do
    {:reply, socket.assigns.managed_updates_allowed, socket}
  end

  def handle_call(:check_for_update, from, socket) do
    start_update_request(socket, :check_for_update, from, "check_update", %{})
  end

  def handle_call(:start_update, from, socket) do
    # UpdateManager ignores a second update while one is in flight, so asking
    # NervesHub for another firmware URL would only waste a deployment slot.
    if UpdateManager.status() == :updating do
      {:reply, {:error, :updating}, socket}
    else
      start_update_request(socket, :start_update, from, "request_update", %{})
    end
  end

  def handle_call({:set_update_mode, mode}, from, socket) do
    start_update_request(socket, :set_update_mode, from, "set_update_mode", %{mode: mode})
  end

  def handle_call({:going_to_sleep, mode, duration_ms}, _from, socket) do
    payload = %{"mode" => Atom.to_string(mode), "duration_ms" => duration_ms}

    case push(socket, @device_topic, "sleeping", payload) do
      {:ok, _ref} ->
        Logger.info("[NervesHubLink] going to sleep (#{mode}), closing the connection")

        socket =
          socket
          |> assign(asleep: true)
          |> assign(wake_timer: schedule_wake(duration_ms))
          |> disconnect()

        # A push returns once it is written to the connection, and the close
        # is queued behind it, so by the time the close is through the message
        # has gone. A close that takes longer still reaches handle_disconnect/2,
        # which leaves a sleeping device disconnected.
        case await_disconnect(socket, @sleep_close_timeout) do
          {:ok, socket} ->
            Alarms.set_alarm({NervesHubLink.Disconnected, [reason: :asleep]})
            {:reply, :ok, socket}

          {:error, :timeout} ->
            {:reply, :ok, socket}
        end

      {:error, :not_joined} ->
        {:reply, {:error, :disconnected}, socket}

      {:error, reason} ->
        {:reply, {:error, reason}, socket}
    end
  end

  def handle_call({:push, topic, event, payload}, _from, socket) do
    {:reply, push(socket, topic, event, payload), socket}
  end

  def handle_call({:send_file, file_path}, _from, socket) do
    case File.stat(file_path) do
      {:ok, %{size: size}} when size < 10_485_760 ->
        {:ok, uploader_pid} = UploadFile.start_link(file_path, self())
        {:reply, :ok, assign(socket, :uploader_pid, uploader_pid)}

      {:ok, _} ->
        {:reply, {:error, :too_large}, socket}

      {:error, posix} ->
        {:reply, {:error, posix}, socket}
    end
  end

  def handle_call({:start_uploading, filename}, _from, socket) do
    if socket.assigns.uploader_pid do
      _ = push(socket, @console_topic, "file-data/start", %{filename: filename})
      {:reply, :ok, socket}
    else
      {:reply, :error, socket}
    end
  end

  def handle_call({:upload_data, filename, index, chunk}, _from, socket) do
    if socket.assigns.uploader_pid do
      _ =
        push(socket, @console_topic, "file-data", %{
          filename: filename,
          chunk: index,
          data: Base.encode64(chunk)
        })

      {:reply, :ok, socket}
    else
      {:reply, :error, socket}
    end
  end

  def handle_call({:finish_uploading, filename}, _from, socket) do
    if socket.assigns.uploader_pid do
      _ = push(socket, @console_topic, "file-data/stop", %{filename: filename})
      {:reply, :ok, assign(socket, :uploader_pid, nil)}
    else
      {:reply, :error, socket}
    end
  end

  def handle_call(:cancel_upload, _from, socket) do
    if socket.assigns.uploader_pid do
      true = Process.exit(socket.assigns.uploader_pid, :kill)
      {:reply, :ok, socket}
    else
      {:reply, :error, socket}
    end
  end

  @impl Slipstream
  def handle_cast(:reconnect, %{assigns: %{asleep: true}} = socket) do
    {:noreply, wake(socket)}
  end

  def handle_cast(:reconnect, socket) do
    # See handle_disconnect/2 for the reconnect call once the connection is closed.
    {:noreply, disconnect(socket)}
  end

  # The downloader, the updater and the app don't say which update a report is
  # about, so it's about the one the update manager is working on.
  def handle_cast({:send_update_status, status}, socket) do
    push_update_status(socket, status, current_update_id())
    {:noreply, socket}
  end

  def handle_cast({:send_update_status, status, update_id}, socket) do
    push_update_status(socket, status, update_id)
    {:noreply, socket}
  end

  @impl Slipstream
  ##
  # Device API messages
  #
  def handle_message(@device_topic, "fwup_public_keys", params, socket) do
    config =
      update_public_keys(
        socket.assigns.config,
        :fwup_public_keys,
        params["keys"],
        "firmware"
      )

    {:ok, assign(socket, config: config)}
  end

  def handle_message(@device_topic, "archive_public_keys", params, socket) do
    config =
      update_public_keys(
        socket.assigns.config,
        :archive_public_keys,
        params["keys"],
        "archive"
      )

    {:ok, assign(socket, config: config)}
  end

  def handle_message(@device_topic, "reboot", _params, socket) do
    Logger.warning("[NervesHubLink] Reboot Request from NervesHub")
    _ = push(socket, @device_topic, "rebooting", %{})
    # TODO: Maybe allow delayed reboot
    Client.initiate_reboot()
    {:ok, socket}
  end

  def handle_message(@device_topic, "identify", _params, socket) do
    Client.identify()
    {:ok, socket}
  end

  def handle_message(@device_topic, "scripts/run", params, socket) do
    # See related handle_info for pushing back the script result
    :ok = SupportScriptsManager.start_task(params["ref"], params["text"], params["timeout"])
    {:ok, socket}
  end

  def handle_message(@device_topic, "archive", params, socket) do
    {:ok, info} = ArchiveInfo.parse(params)
    _ = ArchiveManager.apply_archive(info, socket.assigns.config.archive_public_keys)
    {:ok, socket}
  end

  def handle_message(@device_topic, "update", update, socket) do
    case UpdateInfo.parse(update) do
      {:ok, %UpdateInfo{} = info} ->
        _ = UpdateManager.apply_update(info, socket.assigns.config.fwup_public_keys)
        # The same message answers a `request_update` and carries a deployment's
        # own push; resolving is a no-op when nothing asked.
        {:ok, resolve_update_request(socket, :start_update, :ok)}

      error ->
        Logger.error(
          "[NervesHubLink] Error parsing update data: #{inspect(update)} error: #{inspect(error)}"
        )

        {:ok, socket}
    end
  end

  def handle_message(@device_topic, "update_mode", params, socket) do
    socket =
      socket
      |> assign(update_mode: parse_update_mode(params["mode"]))
      |> assign(managed_updates_allowed: params["managed_updates_allowed"] == true)

    result =
      case params["error"] do
        nil -> :ok
        error -> {:error, update_request_error(error)}
      end

    {:ok, resolve_update_request(socket, :set_update_mode, result)}
  end

  def handle_message(@device_topic, "update_available", params, socket) do
    result =
      {:ok,
       %{
         available?: params["available"] == true,
         firmware_meta: params["firmware_meta"]
       }}

    {:ok, resolve_update_request(socket, :check_for_update, result)}
  end

  def handle_message(@device_topic, "update_rejected", params, socket) do
    result =
      case {params["reason"], params["delay_for"]} do
        {"busy", delay} when is_integer(delay) -> {:error, {:busy, delay}}
        {reason, _} -> {:error, update_request_error(reason)}
      end

    {:ok, resolve_update_request(socket, :start_update, result)}
  end

  # The platform's half of the negotiation: which extensions it has, and which
  # versions of each. Offering only what it named means this device never
  # declares a version nothing can serve, and never declares an extension an
  # operator has switched off.
  def handle_message(@device_topic, "extensions:get", payload, socket) do
    {:ok, join(socket, @extensions_topic, Extensions.offer(payload["extensions"]))}
  end

  ##
  # Console API messages
  #
  def handle_message(@console_topic, "restart", _payload, socket) do
    Logger.warning("[#{inspect(__MODULE__)}] Restarting IEx process from web request")

    _ = push(socket, @console_topic, "up", %{data: "\r*** Restarting IEx ***\r"})

    socket =
      socket
      |> stop_iex()
      |> start_iex()

    {:ok, set_iex_timer(socket)}
  end

  def handle_message(@console_topic, message, payload, %{assigns: %{iex_pid: nil}} = socket) do
    handle_message(@console_topic, message, payload, start_iex(socket))
  end

  def handle_message(@console_topic, "dn", %{"data" => data}, socket) do
    _ = ExTTY.send_text(socket.assigns.iex_pid, data)
    {:ok, set_iex_timer(socket)}
  end

  def handle_message(
        @console_topic,
        "window_size",
        %{"height" => height, "width" => width},
        socket
      ) do
    _ = ExTTY.window_change(socket.assigns.iex_pid, width, height)
    {:ok, set_iex_timer(socket)}
  end

  # `file-data/start`, its chunks, then `file-data/stop` write a file to the
  # data path. Each chunk is saved before the next message is read, typing
  # included, so the console doesn't answer until the file is saved.
  #
  # With `"ack" => true` in `file-data/start`, the device pushes `file-data/ack`
  # after each chunk with the bytes saved so far, then `file-data/saved` at
  # stop, or `file-data/error` if the file can't be written. Otherwise nothing
  # is pushed, since an older NervesHub closes the console on an unknown event.
  def handle_message(@console_topic, "file-data/start", params, socket) do
    file = %{name: params["filename"], ack?: params["ack"] == true, bytes: 0, failed?: false}
    path = Path.join(socket.assigns.data_path, file.name)

    result =
      with :ok <- File.mkdir_p(socket.assigns.data_path),
           {:ok, _removed} <- File.rm_rf(path) do
        File.touch(path)
      end

    {:ok, assign(socket, :console_file, saved(socket, file, result))}
  end

  def handle_message(@console_topic, "file-data", params, socket) do
    case receiving_file(socket, params["filename"]) do
      %{failed?: true} ->
        {:ok, socket}

      file ->
        path = Path.join(socket.assigns.data_path, file.name)

        file =
          case Base.decode64(params["data"] || "") do
            {:ok, chunk} ->
              saved(
                socket,
                %{file | bytes: file.bytes + byte_size(chunk)},
                File.write(path, chunk, [:append])
              )

            :error ->
              saved(socket, file, {:error, :invalid_data})
          end

        :ok =
          report(socket, file, "file-data/ack", %{
            filename: file.name,
            chunk: params["chunk"],
            bytes: file.bytes
          })

        {:ok, track_file(socket, file)}
    end
  end

  def handle_message(@console_topic, "file-data/stop", params, socket) do
    file = receiving_file(socket, params["filename"])

    :ok = report(socket, file, "file-data/saved", %{filename: file.name, bytes: file.bytes})

    {:ok, stop_tracking_file(socket, file.name)}
  end

  def handle_message(@extensions_topic, event, payload, socket) do
    Extensions.handle_event(event, payload)
    {:ok, socket}
  end

  ##
  # Unknown message
  #
  def handle_message(topic, event, _params, socket) do
    Logger.warning("Unknown message (\"#{topic}:#{event}\") received")

    {:ok, socket}
  end

  @impl Slipstream
  def handle_info(:connect_check_network_availability, socket) do
    uri = URI.parse(socket.assigns.config.socket[:url])

    case :gen_tcp.connect(to_charlist(uri.host), uri.port, [active: false, packet: 0], 2_000) do
      {:ok, tcp_socket} ->
        :gen_tcp.close(tcp_socket)
        {:noreply, socket, {:continue, :connect}}

      {:error, _reason} ->
        Logger.info("[NervesHubLink] waiting for network to become available")
        schedule_network_availability_check(3_000)
        {:noreply, socket}
    end
  end

  # The fallback for a device that slept for as long as it said and nobody
  # called reconnect!/1 when it woke.
  def handle_info(:wake, %{assigns: %{asleep: true}} = socket) do
    {:noreply, wake(socket)}
  end

  def handle_info(:wake, socket) do
    {:noreply, socket}
  end

  def handle_info({:update_request_timeout, kind}, socket) do
    {:noreply, resolve_update_request(socket, kind, {:error, :timeout})}
  end

  def handle_info(:firmware_validation_status_check, socket) do
    if Client.firmware_validated?() do
      Logger.info("[NervesHubLink] Firmware is validated, notifying NervesHub")
      _ = push(socket, @device_topic, "firmware_validated", %{})
      {:noreply, assign(socket, :firmware_validation_timer_pid, nil)}
    else
      Logger.debug(
        "[NervesHubLink] Firmware is not marked as validated, checking again in #{@firmware_validation_check_interval / 1000} seconds"
      )

      {:noreply, schedule_firmware_validation_status_check(socket)}
    end
  end

  def handle_info({"scripts/result", identifier, result}, socket) do
    payload =
      case result do
        {:ok, result, output} ->
          %{
            ref: identifier,
            result: "completed",
            output: output,
            return: inspect(result, pretty: true)
          }

        {:error, :timeout} ->
          %{
            ref: identifier,
            result: "error",
            reason: "timeout",
            output: "Error running script: timeout exceeded",
            return: ""
          }

        {:error, reason} ->
          %{
            ref: identifier,
            result: "error",
            reason: inspect(reason, pretty: true),
            output: "Error running script: #{inspect(reason, pretty: true)}",
            return: ""
          }
      end

    _ = push(socket, @device_topic, "scripts/run", payload)

    {:noreply, socket}
  end

  def handle_info({:tty_data, data}, socket) do
    _ = push(socket, @console_topic, "up", %{data: data})
    {:noreply, set_iex_timer(socket)}
  end

  def handle_info({:EXIT, iex_pid, reason}, %{assigns: %{iex_pid: iex_pid}} = socket) do
    msg = "Remote IEx stopped: #{inspect(reason)}"
    _ = push(socket, @console_topic, "up", %{data: "\r******* #{msg} *******\r"})
    Logger.warning("[NervesHubLink] #{msg}")

    socket =
      socket
      |> start_iex()
      |> set_iex_timer()

    {:noreply, socket}
  end

  def handle_info(
        {:EXIT, uploader_pid, :killed},
        %{assigns: %{uploader_pid: uploader_pid}} = socket
      ) do
    Logger.info("[#{inspect(__MODULE__)}] Upload cancelled")

    {:noreply, assign(socket, :uploader_pid, nil)}
  end

  def handle_info({:EXIT, port, reason}, socket) when is_port(port) do
    Logger.debug(
      "[NervesHubLink] Ignoring :Exit message from Slipstream connection Port (#{inspect(port)} : #{reason})"
    )

    {:noreply, socket}
  end

  def handle_info(:iex_timeout, socket) do
    msg = """
    \r
    ****************************************\r
    *   Session timeout due to inactivity  *\r
    *                                      *\r
    *   Press any key to continue...       *\r
    ****************************************\r
    """

    _ = push(socket, @console_topic, "up", %{data: msg})

    {:noreply, stop_iex(socket)}
  end

  def handle_info(:get_network_interface, socket) do
    case network_interface(socket) do
      interface when is_binary(interface) ->
        _ = push(socket, @device_topic, "report_network_interface", %{interface: interface})
        {:noreply, assign(socket, network_interface: interface)}

      result ->
        Logger.warning(
          "[NervesHubLink] Could not determine network interface: #{inspect(result)}"
        )

        Process.send_after(self(), :get_network_interface, 60_000)
        {:noreply, socket}
    end
  end

  # Sent by wait_for_credentials/3. A device that went to sleep meanwhile
  # reconnects when it wakes, and the credentials are checked then.
  def handle_info(:retry_credentials, %{assigns: %{asleep: true}} = socket) do
    {:noreply, assign(socket, credentials_timer: nil)}
  end

  def handle_info(:retry_credentials, socket) do
    socket = assign(socket, credentials_timer: nil)

    case with_usable_credentials(socket, true) do
      # It has never connected, so there's nothing for Slipstream to reconnect.
      {:ok, %{channel_config: nil} = socket} -> {:noreply, open_connection(socket)}
      {:ok, socket} -> {:noreply, resume_connecting(socket)}
      {:wait, socket} -> {:noreply, socket}
    end
  end

  def handle_info(msg, socket) do
    Logger.warning("[#{inspect(__MODULE__)}] Unhandled handle_info: #{inspect(msg)}")
    {:noreply, socket}
  end

  @impl Slipstream
  def handle_reply(ref, {:error, "detach"}, socket) do
    Extensions.detach(ref)
    {:ok, socket}
  end

  @impl Slipstream
  def handle_topic_close(@device_topic, reason, socket) when reason != :left do
    _ = Client.handle_error(reason)

    # Slipstream would rejoin with the params from the last join, but an update
    # may have started or ended since, and the join tells NervesHub which one to
    # keep going.
    device_join_params = device_join_params(socket)

    socket
    |> assign(params: device_join_params)
    |> rejoin(@device_topic, device_join_params)
  end

  def handle_topic_close(topic, reason, socket) when reason != :left do
    rejoin(socket, topic)
  end

  @impl Slipstream
  def handle_disconnect(_reason, %{assigns: %{asleep: true}} = socket) do
    # Closed on purpose, and reopened when the device wakes.
    Alarms.set_alarm({NervesHubLink.Disconnected, [reason: :asleep]})
    {:ok, socket}
  end

  def handle_disconnect(reason, socket) do
    _ = Client.handle_error(reason)
    :alarm_handler.set_alarm({NervesHubLink.Disconnected, [reason: reason]})

    socket = prepare_reconnect(socket, reason)

    case after_failed_attempt(socket, reason) do
      {:ok, socket} -> handle_redirect(socket, reason)
      {:wait, socket} -> {:ok, socket}
    end
  end

  # A handshake that failed with credentials that passed the check may still be
  # their fault: a key the hardware can no longer sign with, or a certificate
  # read wrong. That shows as an alert the server sent, the alert the device
  # sends when its key can't sign, or SSL options :ssl refused. Any other alert
  # the device sent, such as refusing the server's certificate before its clock
  # is set, says nothing about its credentials, and is an ordinary failed
  # attempt.
  #
  # Building the credentials again doesn't fix every refusal: a chip that can no
  # longer sign passes the check every time. So a refusal counts as an attempt
  # they didn't work, as one the check refused does. The client hears about it
  # before they're built again, so a recovery it makes, such as resetting the
  # chip, is what they're built from.
  defp after_failed_attempt(socket, {:error, %Mint.TransportError{reason: reason}}) do
    if credentials_refused?(reason) do
      socket
      |> count_credential_failure({:handshake_failed, reason})
      |> with_usable_credentials(true, counted: true)
    else
      with_usable_credentials(socket, false)
    end
  end

  defp after_failed_attempt(socket, _reason), do: with_usable_credentials(socket, false)

  # :ssl words an alert the server sent as "received SERVER ALERT", and one the
  # device sent as "generated CLIENT ALERT". When signing with the key raises,
  # in an engine or a sign_fun, the device sends a handshake failure that names
  # the key as unacceptable (unacceptable_ecdsa_key, say).
  defp credentials_refused?({:tls_alert, {alert, description}}) do
    description = IO.chardata_to_string(description)

    String.contains?(description, "received SERVER ALERT") or
      (alert == :handshake_failure and description =~ ~r/unacceptable_\w+_key/)
  end

  defp credentials_refused?({:options, _option}), do: true
  defp credentials_refused?(_reason), do: false

  defp count_credential_failure(socket, reason) do
    attempts = socket.assigns.credential_failures + 1
    :ok = Client.handle_unusable_credentials(reason, attempts)
    assign(socket, credential_failures: attempts)
  end

  # Checks the credentials before a connection attempt. Unusable ones are built
  # again, and if that doesn't fix them the socket doesn't dial: a handshake
  # with them can only fail, and the server can't tell which device it was. It
  # waits out the reconnect backoff and builds them again (`:retry_credentials`).
  #
  # `rebuild?` builds them again before checking, for a retry or an attempt
  # whose credentials failed in the handshake, since the check can't see every
  # bad credential.
  # `counted: true` says that attempt has been counted already, so the check
  # refusing what's built after it isn't counted again.
  defp with_usable_credentials(socket, rebuild?, opts \\ []) do
    socket = if rebuild?, do: rebuild_credentials(socket), else: socket

    case Configurator.check_credentials(socket.assigns.config) do
      :ok ->
        {:ok, socket}

      {:error, _reason} when not rebuild? ->
        with_usable_credentials(socket, true)

      {:error, reason} ->
        {:wait, wait_for_credentials(socket, reason, Keyword.get(opts, :counted, false))}
    end
  end

  defp rebuild_credentials(%{assigns: %{config: config}} = socket) do
    case Configurator.refresh_credentials(config) do
      {:ok, rebuilt} ->
        use_rebuilt_config(socket, config, rebuilt)

      # Not built by Configurator.build/0, so there's no configurator to ask.
      {:error, :no_configurator} ->
        socket

      {:error, reason} ->
        Logger.warning(
          "[NervesHubLink] couldn't build the connection's credentials again: #{inspect(reason)}"
        )

        socket
    end
  end

  # A config the configurator couldn't build when NervesHubLink started is
  # replaced whole. It never connected, so there's no connection to update, but
  # init/1 took some of the socket's assigns from it.
  defp use_rebuilt_config(socket, %{build: %{failed: true}}, rebuilt) do
    assign(socket,
      config: rebuilt,
      params: rebuilt.params,
      remote_iex: rebuilt.remote_iex,
      data_path: rebuilt.data_path
    )
  end

  defp use_rebuilt_config(socket, _config, rebuilt) do
    socket
    |> assign(config: rebuilt)
    |> put_mint_opts(rebuilt)
  end

  # Slipstream reconnects with the options the connection was first opened
  # with, so new credentials have to go there too.
  defp put_mint_opts(%{channel_config: nil} = socket, _config), do: socket

  defp put_mint_opts(socket, config) do
    %{socket | channel_config: %{socket.channel_config | mint_opts: mint_opts(config)}}
  end

  defp wait_for_credentials(socket, reason, counted?) do
    socket = if counted?, do: socket, else: count_credential_failure(socket, reason)
    attempts = socket.assigns.credential_failures
    backoff = Client.reconnect_backoff()
    delay = Enum.at(backoff, attempts - 1) || List.last(backoff) || 5_000

    Logger.error(
      "[NervesHubLink] not connecting with unusable credentials, building them again in #{delay}ms: #{inspect(reason)}"
    )

    Alarms.set_alarm({NervesHubLink.Disconnected, [reason: {:unusable_credentials, reason}]})

    maybe_cancel_timer(socket.assigns.credentials_timer)
    timer = Process.send_after(self(), :retry_credentials, delay)

    assign(socket, credentials_timer: timer)
  end

  defp resume_connecting(socket) do
    case reconnect(socket) do
      {:ok, socket} ->
        socket

      # Still connected: the close the device asked for before sleeping hasn't
      # come through yet, and handle_disconnect/2 reconnects when it does.
      {:error, _reason} ->
        socket
    end
  end

  defp prepare_reconnect(socket, reason) do
    channel_config = %{socket.channel_config | reconnect_after_msec: Client.reconnect_backoff()}

    # A connection signed with a shared secret is signed again for every attempt,
    # whichever configurator built it.
    channel_config =
      if List.keymember?(channel_config.headers, "x-nh-signature", 0) do
        # TODO: I don't know when reconnect/1 actually gets validated. It could be that
        # the signature we create here will be too old before the headers are used
        # in a connection attempt again.
        #
        # When the failed upgrade response carried a `Date` header, sign
        # with that time instead of the device clock — recovers devices
        # whose RTC/NTP isn't trustworthy yet.
        hint = SharedSecret.server_time_hint(reason)

        headers =
          SharedSecret.headers(socket.assigns.config, hint)
          |> Stream.concat(channel_config.headers)
          |> Enum.uniq_by(&elem(&1, 0))

        %{channel_config | headers: headers}
      else
        channel_config
      end

    %{socket | channel_config: channel_config}
  end

  defp wake(socket) do
    Logger.info("[NervesHubLink] awake, reconnecting")
    maybe_cancel_timer(socket.assigns.wake_timer)

    socket =
      socket
      |> assign(asleep: false)
      |> assign(wake_timer: nil)
      |> prepare_reconnect(:awake)

    case with_usable_credentials(socket, false) do
      {:ok, socket} -> resume_connecting(socket)
      {:wait, socket} -> socket
    end
  end

  defp schedule_wake(nil), do: nil

  defp schedule_wake(duration_ms),
    do: Process.send_after(self(), :wake, min(duration_ms, @max_timer_ms))

  defp handle_redirect(
         %{assigns: %{redirect_count: redirect_count}} = socket,
         {:error,
          {:upgrade_failure,
           %{reason: %UpgradeFailureError{status_code: status, headers: headers}}}} = error
       )
       when status >= 300 and status < 400 do
    if redirect_count < @max_redirects do
      {_, location} = Enum.find(headers, fn {k, _v} -> k == "location" end)

      uri = URI.merge(socket.channel_config.uri, URI.parse(location))

      uri =
        case uri.scheme do
          "http" -> %{uri | scheme: "ws"}
          "https" -> %{uri | scheme: "wss"}
          _ -> uri
        end

      channel_config = %{socket.channel_config | uri: uri}

      Logger.info("[NervesHubLink] redirect received : #{URI.to_string(uri)}")

      %{socket | channel_config: channel_config}
      |> update(:redirect_count, &(&1 + 1))
      |> reconnect()
    else
      Logger.error("[NervesHubLink] maximum redirect count reached : #{inspect(error)}")
      {:ok, socket}
    end
  end

  defp handle_redirect(socket, _reason) do
    reconnect(socket)
  end

  @impl Slipstream
  def terminate(_reason, socket) do
    disconnect(socket)
  end

  # The connection process is inspected with `:sys.get_state/2` rather than
  # asked, so everything here has to be treated as best-effort: a connection
  # process that is busy or gone, or that holds a state shape this code doesn't
  # know, must not take this socket down with it. Reporting the interface
  # is informational, losing the connection over it is not a trade worth making.
  defp network_interface(socket) do
    with pid when is_pid(pid) <- Slipstream.Socket.channel_pid(socket),
         %{conn: conn} <- :sys.get_state(pid, @connection_state_timeout) do
      NetworkInterface.from_socket(Mint.HTTP.get_socket(conn))
    end
  catch
    kind, reason -> {kind, reason}
  end

  # Falling back to JSON rather than raising: a serializer the device can't use
  # is a configuration mistake, and refusing to connect over it would leave the
  # device unreachable, including for the update that would fix the mistake.
  defp serializer_for(%{serializer: :msgpack} = config) do
    if Code.ensure_loaded?(NervesHubLink.MsgPackSerializer) do
      uri = %{config.socket[:url] | query: URI.encode_query(%{vsn: "3.0.0"})}
      {uri, NervesHubLink.MsgPackSerializer}
    else
      Logger.error(
        "[NervesHubLink] the :msgpack serializer needs the :msgpax dependency, using JSON instead"
      )

      json_serializer(config)
    end
  end

  defp serializer_for(%{serializer: :json} = config), do: json_serializer(config)

  defp serializer_for(config) do
    Logger.error(
      "[NervesHubLink] unknown serializer #{inspect(config.serializer)}, using JSON instead"
    )

    json_serializer(config)
  end

  defp json_serializer(config) do
    {config.socket[:url], Slipstream.Serializer.PhoenixSocketV2Serializer}
  end

  # A device-initiated request is answered by a separate message rather than a
  # reply to the push, so the caller is parked here until that message arrives —
  # or until the timeout does, so a lost answer cannot leak a stuck caller.
  defp start_update_request(socket, kind, from, event, payload) do
    cond do
      not joined?(socket, @device_topic) ->
        {:reply, {:error, :disconnected}, socket}

      Map.has_key?(socket.assigns.pending_update_requests, kind) ->
        {:reply, {:error, :already_in_progress}, socket}

      true ->
        case push(socket, @device_topic, event, payload) do
          {:ok, _ref} ->
            timer =
              Process.send_after(self(), {:update_request_timeout, kind}, @update_request_timeout)

            pending = Map.put(socket.assigns.pending_update_requests, kind, {from, timer})

            {:noreply, assign(socket, pending_update_requests: pending)}

          {:error, reason} ->
            {:reply, {:error, reason}, socket}
        end
    end
  end

  defp resolve_update_request(socket, kind, result) do
    case Map.pop(socket.assigns.pending_update_requests, kind) do
      {nil, _pending} ->
        socket

      {{from, timer}, pending} ->
        _ = Process.cancel_timer(timer)
        GenServer.reply(from, result)
        assign(socket, pending_update_requests: pending)
    end
  end

  defp parse_update_mode("automatic"), do: :automatic
  defp parse_update_mode("device_managed"), do: :device_managed
  defp parse_update_mode("off"), do: :off

  defp parse_update_mode(mode) do
    Logger.warning("[NervesHubLink] unknown update mode from NervesHub : #{inspect(mode)}")
    nil
  end

  # Mapped rather than converted, so a reason NervesHub invents later cannot grow
  # this device's atom table.
  defp update_request_error("not_permitted"), do: :not_permitted
  defp update_request_error("unknown_mode"), do: :unknown_mode
  defp update_request_error("no_update"), do: :no_update
  defp update_request_error("no_deployment_group"), do: :no_deployment_group
  defp update_request_error(_other), do: :error

  defp alarm_if_firmware_auto_reverted() do
    if Client.firmware_auto_revert_detected?() do
      Alarms.set_alarm({NervesHubLink.FirmwareReverted, []})
    else
      :ok
    end
  end

  @doc false
  @spec mint_opts(Configurator.Config.t()) :: keyword()
  def mint_opts(config) do
    base =
      if config.socket[:url].scheme == "wss" do
        [protocols: [:http1], transport_opts: config.ssl]
      else
        [protocols: [:http1]]
      end

    merge_http_opts(base, config.socket[:http_opts] || [])
  end

  # NervesHub distributes signing keys over the socket, but it also supplies the
  # firmware those keys verify. Letting it replace a locally configured key list
  # with an empty one would let the server turn off signature verification, so
  # an empty list never clears keys we already hold.
  @spec update_public_keys(Configurator.Config.t(), atom(), any(), String.t()) ::
          Configurator.Config.t()
  defp update_public_keys(config, field, received_keys, label) do
    received_keys =
      if is_list(received_keys), do: Enum.filter(received_keys, &is_binary/1), else: []

    existing_keys = Map.fetch!(config, field)

    cond do
      keys_not_requested?(config, field) ->
        Logger.warning(
          "[NervesHubLink] Ignoring public keys for #{label} verification that were not requested : keeping the #{length(existing_keys)} locally configured key(s)"
        )

        config

      received_keys != [] ->
        Logger.info(
          "[NervesHubLink] Public keys for #{label} verification updated - #{length(received_keys)} key(s) received"
        )

        Map.put(config, field, received_keys)

      FwupConfig.signing_keys_available?(existing_keys) ->
        Logger.error(
          "[NervesHubLink] NervesHub sent no public keys for #{label} verification : keeping the #{length(existing_keys)} locally configured key(s)"
        )

        config

      true ->
        Logger.error(
          "[NervesHubLink] No public keys for #{label} verification are available : #{label} updates will be refused"
        )

        config
    end
  end

  # The configurator asks for keys by putting "on_connect" in the join params
  # under the field's name. Without it the device didn't ask for keys.
  defp keys_not_requested?(config, field) do
    config.params[Atom.to_string(field)] != "on_connect"
  end

  # Shallow-merge user-supplied opts on top of the base, but for :transport_opts
  # specifically merge the nested keyword list so callers who only want to add
  # e.g. a :timeout don't accidentally clobber our SSL config.
  defp merge_http_opts(base, user_opts) do
    Keyword.merge(base, user_opts, fn
      :transport_opts, base_v, user_v -> Keyword.merge(base_v, user_v)
      _key, _base_v, user_v -> user_v
    end)
  end

  defp mint_extensions(config) do
    if config.compress do
      [Mint.WebSocket.PerMessageDeflate]
    else
      []
    end
  end

  defp schedule_network_availability_check(delay \\ 100) do
    Process.send_after(self(), :connect_check_network_availability, delay)
  end

  defp schedule_firmware_validation_status_check(socket) do
    if socket.assigns.params["meta"]["firmware_validated"] == true do
      Logger.debug("[NervesHubLink] Firmware validated and information sent during connection")
      socket
    else
      maybe_cancel_timer(socket.assigns[:firmware_validation_timer_pid])

      pid =
        Process.send_after(
          self(),
          :firmware_validation_status_check,
          @firmware_validation_check_interval
        )

      assign(socket, :firmware_validation_timer_pid, pid)
    end
  end

  defp device_join_params(socket) do
    socket.assigns.params
    |> Map.put("currently_downloading_uuid", UpdateManager.currently_downloading_uuid())
    |> put_current_update_id(UpdateManager.current_update_id())
    |> Map.put("meta", %{
      "firmware_auto_revert_detected" => Client.firmware_auto_revert_detected?(),
      "firmware_validated" => Client.firmware_validated?()
    })
  end

  # Joining with the update's ID keeps that update going on NervesHub, which
  # otherwise abandons any update in progress when a device joins without
  # downloading, including one that installed and is waiting for its reboot.
  # `currently_downloading_uuid` stays for servers that don't read this.
  # Without an ID the key is left out, rather than kept from an earlier join.
  defp put_current_update_id(params, nil), do: Map.delete(params, "current_update_id")

  defp put_current_update_id(params, update_id),
    do: Map.put(params, "current_update_id", update_id)

  defp push_update_status(socket, {stage, progress}, update_id)
       when stage in [:downloading, :updating] do
    payload = with_update_id(%{stage: stage, value: progress}, update_id)
    _ = push(socket, @device_topic, "fwup_progress", payload)
    :ok
  end

  defp push_update_status(socket, status, update_id) do
    payload =
      case status do
        :received ->
          %{status: :received}

        {:started, downloader_network_interface} ->
          %{status: :started, downloader_network_interface: downloader_network_interface}

        :completed ->
          # Make sure older versions of Hub get the final 100% message
          final_progress = with_update_id(%{stage: :updating, value: 100}, update_id)
          _ = push(socket, @device_topic, "fwup_progress", final_progress)
          %{status: :completed}

        {:ignored, reason} ->
          %{status: :ignored, reason: reason}

        {:reschedule, delay_for} ->
          %{status: :rescheduled, delay_for: delay_for}

        {:reschedule, delay_for, reason} ->
          %{status: :rescheduled, delay_for: delay_for, reason: reason}

        {:failed, reason} ->
          %{status: :failed, reason: reason}
      end

    _ = push(socket, @device_topic, "status_update", with_update_id(payload, update_id))
    :ok
  end

  # NervesHub applies a report that names no update to whatever update is in
  # progress, as it did before it sent IDs, so the key is left out rather than
  # sent empty.
  defp with_update_id(payload, nil), do: payload
  defp with_update_id(payload, update_id), do: Map.put(payload, :update_id, update_id)

  # Best effort: a report the update manager can't place is sent without an ID,
  # as it would have been before, rather than taking the socket down while the
  # manager restarts.
  defp current_update_id() do
    UpdateManager.current_update_id()
  catch
    :exit, _reason -> nil
  end

  # The console only needs to know which protocol versions it is talking to.
  # The rest of the join params describe the device and its firmware, and the
  # device channel has already sent them.
  @console_join_params ["console_version", "device_api_version"]

  defp maybe_join_console(socket) do
    if socket.assigns.remote_iex do
      join(socket, @console_topic, Map.take(socket.assigns.params, @console_join_params))
    else
      socket
    end
  end

  # The file `file-data/start` began. A chunk for any other file is saved
  # without reporting anything.
  defp receiving_file(socket, name) do
    case socket.assigns[:console_file] do
      %{name: ^name} = file -> file
      _ -> %{name: name, ack?: false, bytes: 0, failed?: false}
    end
  end

  # Only the file `file-data/start` began is kept, so a stray chunk for another
  # file can't replace it and stop its reports.
  defp track_file(socket, %{name: name} = file) do
    case socket.assigns[:console_file] do
      %{name: ^name} -> assign(socket, :console_file, file)
      _ -> socket
    end
  end

  defp stop_tracking_file(socket, name) do
    case socket.assigns[:console_file] do
      %{name: ^name} -> assign(socket, :console_file, nil)
      _ -> socket
    end
  end

  # How writing part of a file went. The first failure is logged and, if
  # asked, reported, and the rest of the file is then ignored.
  defp saved(_socket, file, :ok), do: file

  defp saved(socket, file, {:error, reason, _path}), do: saved(socket, file, {:error, reason})

  defp saved(socket, file, {:error, reason}) do
    message = describe_file_error(reason)

    Logger.warning(
      "[NervesHubLink] Couldn't save #{inspect(file.name)} from the console: #{message}"
    )

    :ok = report(socket, file, "file-data/error", %{filename: file.name, reason: message})

    %{file | failed?: true}
  end

  # Tells NervesHub how a file is going, if it asked. Once a file has failed,
  # only the failure is told.
  defp report(socket, %{ack?: true, failed?: false}, event, payload) do
    _ = push(socket, @console_topic, event, payload)
    :ok
  end

  defp report(_socket, _file, _event, _payload), do: :ok

  defp describe_file_error(:invalid_data), do: "a chunk wasn't valid Base64"
  defp describe_file_error(reason), do: reason |> :file.format_error() |> to_string()

  defp set_iex_timer(socket) do
    timeout = socket.assigns.config.remote_iex_timeout * 1000

    maybe_cancel_timer(socket.assigns[:iex_timer])

    assign(socket, iex_timer: Process.send_after(self(), :iex_timeout, timeout))
  end

  defp start_iex(socket) do
    shell_opts = [[dot_iex_path: dot_iex_path()]]
    {:ok, iex_pid} = ExTTY.start_link(handler: self(), type: :elixir, shell_opts: shell_opts)
    assign(socket, iex_pid: iex_pid)
  end

  defp dot_iex_path() do
    [".iex.exs", "~/.iex.exs", "/etc/iex.exs"]
    |> Enum.map(&Path.expand/1)
    |> Enum.find("", &File.regular?/1)
  end

  defp stop_iex(%{assigns: %{iex_pid: nil}} = socket), do: socket

  defp stop_iex(%{assigns: %{iex_pid: iex}} = socket) do
    _ = Process.unlink(iex)
    GenServer.stop(iex, :normal, 10_000)
    assign(socket, iex_pid: nil)
  end

  defp maybe_cancel_timer(nil), do: :ok

  defp maybe_cancel_timer(pid) do
    _ = Process.cancel_timer(pid)
    :ok
  end
end
