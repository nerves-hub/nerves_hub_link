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

  use GenServer

  alias NervesHubLink.Alarms
  alias NervesHubLink.ArchiveManager
  alias NervesHubLink.Client
  alias NervesHubLink.Configurator
  alias NervesHubLink.Configurator.SharedSecret
  alias NervesHubLink.Connection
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

  defmodule State do
    @moduledoc false

    defstruct [
      :config,
      :connection,
      :console_file,
      :data_path,
      :firmware_validation_timer,
      :heartbeat_timer,
      :iex_pid,
      :iex_timer,
      :params,
      :reconnect_timer,
      :remote_iex,
      :signing_time_hint,
      :update_mode,
      :uploader_pid,
      :wake_timer,
      asleep: false,
      managed_updates_allowed: false,
      pending_update_requests: %{},
      redirect_count: 0
    ]

    @type t :: %__MODULE__{
            config: NervesHubLink.Configurator.Config.t(),
            connection: NervesHubLink.Connection.t(),
            console_file: map() | nil,
            data_path: Path.t(),
            firmware_validation_timer: reference() | nil,
            heartbeat_timer: reference() | nil,
            iex_pid: pid() | nil,
            iex_timer: reference() | nil,
            params: map(),
            reconnect_timer: reference() | nil,
            remote_iex: boolean(),
            signing_time_hint: DateTime.t() | nil,
            update_mode: NervesHubLink.update_mode() | nil,
            uploader_pid: pid() | nil,
            wake_timer: reference() | nil,
            asleep: boolean(),
            managed_updates_allowed: boolean(),
            pending_update_requests: map(),
            redirect_count: non_neg_integer()
          }
  end

  @console_topic "console"
  @device_topic "device"
  @extensions_topic "extensions"

  @firmware_validation_check_interval :timer.seconds(10)

  # How long to wait for NervesHub's answer to a device-initiated update request.
  # Generous: the answer involves the platform resolving a deployment group and,
  # for a request, signing a firmware URL.
  @update_request_timeout :timer.seconds(30)
  @update_request_call_timeout @update_request_timeout + :timer.seconds(5)

  @max_redirects 2

  # The protocol version is part of the URL rather than of the serializer
  # module, because the server picks its serializer from the `vsn` query
  # parameter. The two are decided together so they cannot disagree.
  @json_vsn "2.0.0"
  @msgpack_vsn "3.0.0"

  # A payload to push over the socket: either a term the configured serializer
  # can encode, or an already encoded binary frame.
  @type push_payload :: term() | {:binary, binary()}

  # The `ref` a push was sent with. The server's reply to that push carries the
  # same ref, which is how the two are matched up.
  @type push_ref :: String.t()

  # How long a caller waits for a device to say it is going to sleep. The push
  # is written here rather than queued, so this has to outlast a write that
  # stalls, which `send_timeout_msec` bounds at 30 seconds by default - a
  # shorter wait than that would have the caller give up while the socket was
  # still writing. A device that raises `send_timeout_msec` should expect this
  # call to be able to take that long too.
  @sleep_call_timeout :timer.seconds(35)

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
          message :: push_payload()
        ) :: {:ok, push_ref()} | {:error, reason :: term()}
  def push_extensions_message(server \\ __MODULE__, event, message) do
    GenServer.call(server, {:push, @extensions_topic, event, message})
  end

  @impl GenServer
  def init(config) do
    # The console and the file uploader are linked to this process, and their
    # exits are handled below rather than taken as a reason to go down too.
    Process.flag(:trap_exit, true)

    Alarms.set_alarm({NervesHubLink.Disconnected, []})

    alarm_if_firmware_auto_reverted()

    {uri, serializer} = serializer_for(config)

    connection =
      Connection.new(
        uri: uri,
        serializer: serializer,
        mint_opts: mint_opts(config),
        extensions: mint_extensions(config),
        upgrade_timeout_msec: config.upgrade_timeout_msec,
        reconnect_after_msec: backoff_list(config.socket[:reconnect_after_msec], 1_000),
        rejoin_after_msec: backoff_list(config.rejoin_after, 5_000)
      )

    socket = %State{
      config: config,
      connection: connection,
      data_path: config.data_path,
      params: config.params,
      remote_iex: config.remote_iex
    }

    if config.connect_wait_for_network do
      schedule_network_availability_check()
      {:ok, socket}
    else
      {:ok, socket, {:continue, :connect}}
    end
  end

  @impl GenServer
  def handle_continue(:connect, socket) do
    {:noreply, connect(socket)}
  end

  # The headers are made here, per attempt, rather than once at startup. A
  # shared-secret signature is only good for a window around the time it was
  # made, so signing when the last attempt failed - which may have been a long
  # backoff ago - produces one the server has already aged out.
  defp connect(socket) do
    connection =
      socket.connection
      |> Connection.put_endpoint(socket.connection.uri, headers(socket))
      |> Connection.put_reconnect_after_msec(Client.reconnect_backoff())

    Logger.info("[NervesHubLink] connecting to #{connection.uri.host}")

    case Connection.connect(connection) do
      {:ok, connection} ->
        put_connection(socket, connection)

      # Nothing is listening for this connection, so no event will report it
      # failing; the disconnect handling has to be run here.
      {:error, reason, connection} ->
        socket |> put_connection(connection) |> disconnected({:error, reason})
    end
  end

  defp headers(socket) do
    config = socket.config
    configured = config.socket[:headers] || []

    # An app may build the shared-secret headers in its own configurator, which
    # runs once at startup. Headers carrying a signature are signed again for
    # every attempt, whoever made them, or they would be refused as expired
    # from the first reconnect. Only those are replaced: everything else the
    # configurator put there is kept, which is how the `User-Agent` and
    # anything an app added survive a reconnect.
    if Configurator.fetch_configurator() == SharedSecret or
         List.keymember?(configured, "x-nh-signature", 0) do
      SharedSecret.headers(config, socket.signing_time_hint)
      |> Stream.concat(configured)
      |> Enum.uniq_by(&elem(&1, 0))
    else
      configured
    end
  end

  defp handle_connect(%State{config: config} = socket) do
    Logger.info("[NervesHubLink] connection to #{config.socket[:url].host} succeeded")

    device_join_params = device_join_params(socket)

    socket =
      %{socket | params: device_join_params, redirect_count: 0}
      |> cancel_reconnect()
      |> join(@device_topic, device_join_params)
      |> maybe_join_console()

    # A join whose write fails takes the connection down with it, and `join/3`
    # has already reported that: the alarm is raised, the timers are cancelled
    # and a reconnect is scheduled. Everything below announces a connection
    # that is up, so none of it may run. Clearing that alarm and reporting the
    # device connected would have it claim to be online for the whole backoff,
    # and the timers would outlive the connection they were started for.
    if connected?(socket) do
      Alarms.clear_alarm(NervesHubLink.Disconnected)

      Client.connected()

      {:ok, socket |> schedule_heartbeat() |> schedule_firmware_validation_status_check()}
    else
      {:ok, socket}
    end
  end

  defp handle_join(@device_topic, _reply, socket) do
    Logger.debug("[#{inspect(__MODULE__)}] Joined Device channel")

    send(self(), :get_network_interface)

    {:ok, socket}
  end

  defp handle_join(@console_topic, _reply, socket) do
    Logger.debug("[#{inspect(__MODULE__)}] Joined Console channel")
    {:ok, socket}
  end

  defp handle_join(@extensions_topic, extensions, socket) do
    Extensions.attach(extensions)
    Logger.debug("[#{inspect(__MODULE__)}] Joined Extensions channel")
    {:ok, socket}
  end

  # Unreachable while every joined topic has a clause above. Without it a new
  # topic would crash the device's only connection process rather than log.
  defp handle_join(topic, _reply, socket) do
    Logger.warning("[#{inspect(__MODULE__)}] Joined an unexpected topic : #{topic}")

    {:ok, socket}
  end

  @impl GenServer
  def handle_call({:check_connection, :device}, _from, socket) do
    {:reply, joined?(socket, @device_topic), socket}
  end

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
    {:reply, socket.iex_pid != nil, socket}
  end

  def handle_call(:update_mode, _from, socket) do
    {:reply, socket.update_mode, socket}
  end

  def handle_call(:managed_updates_allowed?, _from, socket) do
    {:reply, socket.managed_updates_allowed, socket}
  end

  def handle_call(:check_for_update, from, socket) do
    start_update_request(socket, :check_for_update, from, "check_update", %{})
  end

  def handle_call(:start_update, from, socket) do
    # UpdateManager ignores a second update while one is in flight, so asking
    # NervesHub for another firmware URL would only waste a deployment slot.
    # When it cannot be asked at all, saying so is better than spending the
    # slot on firmware nothing is in a position to apply.
    case ask_sibling("ask UpdateManager for its status", &UpdateManager.status/0, :unavailable) do
      :updating ->
        {:reply, {:error, :updating}, socket}

      :unavailable ->
        {:reply, {:error, :unavailable}, socket}

      _ ->
        start_update_request(socket, :start_update, from, "request_update", %{})
    end
  end

  def handle_call({:set_update_mode, mode}, from, socket) do
    start_update_request(socket, :set_update_mode, from, "set_update_mode", %{mode: mode})
  end

  def handle_call({:going_to_sleep, mode, duration_ms}, _from, socket) do
    payload = %{"mode" => Atom.to_string(mode), "duration_ms" => duration_ms}

    case push_message(socket, @device_topic, "sleeping", payload) do
      {{:ok, _ref}, socket} ->
        Logger.info("[NervesHubLink] going to sleep (#{mode}), closing the connection")

        # The push is on the wire before it returns, so the message has gone by
        # the time the connection closes. Closing here rather than leaving it to
        # the disconnect handling is the point of this: a device about to sleep
        # must not have a reconnect scheduled behind it.
        socket =
          socket
          |> cancel_reconnect()
          |> cancel_heartbeat()
          |> cancel_firmware_validation_check()
          |> fail_pending_update_requests()
          |> put_connection(Connection.close(socket.connection))

        Alarms.set_alarm({NervesHubLink.Disconnected, [reason: :asleep]})

        {:reply, :ok, %{socket | asleep: true, wake_timer: schedule_wake(duration_ms)}}

      # Nothing was told, because there was nothing to tell it over. The
      # connection is left as it was rather than closed and slept on.
      {{:error, reason}, socket} when reason in [:not_connected, :not_joined] ->
        {:reply, {:error, :disconnected}, socket}

      {{:error, reason}, socket} ->
        {:reply, {:error, reason}, socket}
    end
  end

  def handle_call({:push, topic, event, payload}, _from, socket) do
    {result, socket} = push_message(socket, topic, event, payload)

    {:reply, result, socket}
  end

  def handle_call({:send_file, file_path}, _from, socket) do
    case File.stat(file_path) do
      {:ok, %{size: size}} when size < 10_485_760 ->
        {:ok, uploader_pid} = UploadFile.start_link(file_path, self())
        {:reply, :ok, %{socket | uploader_pid: uploader_pid}}

      {:ok, _} ->
        {:reply, {:error, :too_large}, socket}

      {:error, posix} ->
        {:reply, {:error, posix}, socket}
    end
  end

  def handle_call({:start_uploading, filename}, _from, socket) do
    if socket.uploader_pid do
      socket = push(socket, @console_topic, "file-data/start", %{filename: filename})

      {:reply, :ok, socket}
    else
      {:reply, :error, socket}
    end
  end

  def handle_call({:upload_data, filename, index, chunk}, _from, socket) do
    if socket.uploader_pid do
      socket =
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
    if socket.uploader_pid do
      socket = push(socket, @console_topic, "file-data/stop", %{filename: filename})

      {:reply, :ok, %{socket | uploader_pid: nil}}
    else
      {:reply, :error, socket}
    end
  end

  def handle_call(:cancel_upload, _from, socket) do
    if socket.uploader_pid do
      true = Process.exit(socket.uploader_pid, :kill)
      {:reply, :ok, socket}
    else
      {:reply, :error, socket}
    end
  end

  @impl GenServer
  def handle_cast(:reconnect, %State{asleep: true} = socket) do
    {:noreply, wake(socket)}
  end

  def handle_cast(:reconnect, socket) do
    # Closing is silent by design - the caller already knows - so the
    # disconnect handling, and with it the next connection, is run from here.
    socket =
      socket
      |> put_connection(Connection.close(socket.connection))
      |> disconnected(:client_disconnect_requested)

    {:noreply, socket}
  end

  # The downloader, the updater and the app don't say which update a report is
  # about, so it's about the one the update manager is working on.
  def handle_cast({:send_update_status, status}, socket) do
    {:noreply, push_update_status(socket, status, current_update_id())}
  end

  def handle_cast({:send_update_status, status, update_id}, socket) do
    {:noreply, push_update_status(socket, status, update_id)}
  end

  ##
  # Device API messages
  #
  defp handle_message(@device_topic, "fwup_public_keys", params, socket) do
    config =
      update_public_keys(
        socket.config,
        :fwup_public_keys,
        params["keys"],
        "firmware"
      )

    {:ok, %{socket | config: config}}
  end

  defp handle_message(@device_topic, "archive_public_keys", params, socket) do
    config =
      update_public_keys(
        socket.config,
        :archive_public_keys,
        params["keys"],
        "archive"
      )

    {:ok, %{socket | config: config}}
  end

  defp handle_message(@device_topic, "reboot", _params, socket) do
    Logger.warning("[NervesHubLink] Reboot Request from NervesHub")
    socket = push(socket, @device_topic, "rebooting", %{})
    # TODO: Maybe allow delayed reboot
    Client.initiate_reboot()
    {:ok, socket}
  end

  defp handle_message(@device_topic, "identify", _params, socket) do
    Client.identify()
    {:ok, socket}
  end

  defp handle_message(@device_topic, "scripts/run", params, socket) do
    # See related handle_info for pushing back the script result
    :ok = SupportScriptsManager.start_task(params["ref"], params["text"], params["timeout"])
    {:ok, socket}
  end

  defp handle_message(@device_topic, "archive", params, socket) do
    {:ok, info} = ArchiveInfo.parse(params)

    _ =
      ask_sibling(
        "hand the archive to ArchiveManager",
        fn -> ArchiveManager.apply_archive(info, socket.config.archive_public_keys) end,
        nil
      )

    {:ok, socket}
  end

  defp handle_message(@device_topic, "update", update, socket) do
    case UpdateInfo.parse(update) do
      {:ok, %UpdateInfo{} = info} ->
        _ =
          ask_sibling(
            "hand the update to UpdateManager",
            fn -> UpdateManager.apply_update(info, socket.config.fwup_public_keys) end,
            nil
          )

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

  defp handle_message(@device_topic, "update_mode", params, socket) do
    socket =
      %{
        socket
        | update_mode: parse_update_mode(params["mode"]),
          managed_updates_allowed: params["managed_updates_allowed"] == true
      }

    result =
      case params["error"] do
        nil -> :ok
        error -> {:error, update_request_error(error)}
      end

    {:ok, resolve_update_request(socket, :set_update_mode, result)}
  end

  defp handle_message(@device_topic, "update_available", params, socket) do
    result =
      {:ok,
       %{
         available?: params["available"] == true,
         firmware_meta: params["firmware_meta"]
       }}

    {:ok, resolve_update_request(socket, :check_for_update, result)}
  end

  defp handle_message(@device_topic, "update_rejected", params, socket) do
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
  defp handle_message(@device_topic, "extensions:get", payload, socket) do
    # Asked for rather than called. `NervesHubLink.Extensions` pushes back
    # through this process, so calling it from here would be one half of a
    # cycle: this process waiting on Extensions while Extensions waits on it,
    # until both give up on a call timeout and exit. The answer arrives as
    # `{:extensions_offered, chosen}` below.
    :ok = Extensions.request_offer(payload["extensions"], self())

    {:ok, socket}
  end

  ##
  # Console API messages
  #
  # `remote_iex` is the device's answer about whether anyone gets a shell on
  # it, so it has to hold against whatever answers the socket rather than
  # against a well-behaved NervesHub. It stops the console topic being joined,
  # but a server that sends console messages anyway is not stopped by that,
  # and the handlers below start an IEx shell and write and delete files under
  # `data_path`. `nil` counts as off here, as it does when deciding whether to
  # join: the config is built straight from application environment with no
  # type check, so an unset value reaches this as `nil` rather than `false`.
  defp handle_message(@console_topic, event, _payload, %State{remote_iex: remote_iex} = socket)
       when remote_iex in [false, nil] do
    Logger.warning(
      "[#{inspect(__MODULE__)}] Ignoring console message #{inspect(event)}, remote IEx is disabled"
    )

    {:ok, socket}
  end

  defp handle_message(@console_topic, "restart", _payload, socket) do
    Logger.warning("[#{inspect(__MODULE__)}] Restarting IEx process from web request")

    socket = push(socket, @console_topic, "up", %{data: "\r*** Restarting IEx ***\r"})

    socket =
      socket
      |> stop_iex()
      |> start_iex()

    {:ok, set_iex_timer(socket)}
  end

  defp handle_message(@console_topic, message, payload, %State{iex_pid: nil} = socket) do
    handle_message(@console_topic, message, payload, start_iex(socket))
  end

  defp handle_message(@console_topic, "dn", %{"data" => data}, socket) do
    _ = ExTTY.send_text(socket.iex_pid, data)
    {:ok, set_iex_timer(socket)}
  end

  defp handle_message(
         @console_topic,
         "window_size",
         %{"height" => height, "width" => width},
         socket
       ) do
    _ = ExTTY.window_change(socket.iex_pid, width, height)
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
  defp handle_message(@console_topic, "file-data/start", params, socket) do
    file = %{name: params["filename"], ack?: params["ack"] == true, bytes: 0, failed?: false}

    {socket, file} = saved(socket, file, create_data_file(socket, file.name))

    {:ok, %{socket | console_file: file}}
  end

  defp handle_message(@console_topic, "file-data", params, socket) do
    case receiving_file(socket, params["filename"]) do
      %{failed?: true} ->
        {:ok, socket}

      file ->
        {socket, file} = append_to_data_file(socket, file, params["data"])

        socket =
          report(socket, file, "file-data/ack", %{
            filename: file.name,
            chunk: params["chunk"],
            bytes: file.bytes
          })

        {:ok, track_file(socket, file)}
    end
  end

  defp handle_message(@console_topic, "file-data/stop", params, socket) do
    file = receiving_file(socket, params["filename"])

    socket = report(socket, file, "file-data/saved", %{filename: file.name, bytes: file.bytes})

    {:ok, stop_tracking_file(socket, file.name)}
  end

  defp handle_message(@extensions_topic, event, payload, socket) do
    Extensions.handle_event(event, payload)
    {:ok, socket}
  end

  ##
  # Unknown message
  #
  defp handle_message(topic, event, _params, socket) do
    Logger.warning("Unknown message (\"#{topic}:#{event}\") received")

    {:ok, socket}
  end

  # The filename comes from NervesHub, and the two handlers above turn it into
  # a path they delete and write. `Path.join/2` drops a leading separator, so
  # an absolute name lands under `data_path` harmlessly, but a `..` segment
  # walks out of it: `file-data/start` naming `../../etc/hosts` would delete
  # that file. Only a plain name is accepted, and anything else is refused
  # rather than trimmed down to one - a name built to escape says nothing
  # about what it was meant to be.
  defp data_file_path(socket, filename) do
    if plain_filename?(filename) do
      {:ok, Path.join(socket.data_path, filename)}
    else
      {:error, :not_a_plain_filename}
    end
  end

  defp plain_filename?(filename) do
    is_binary(filename) and filename not in ["", ".", ".."] and
      Path.basename(filename) == filename and not String.contains?(filename, <<0>>)
  end

  defp create_data_file(socket, filename) do
    with {:ok, path} <- data_file_path(socket, filename),
         :ok <- File.mkdir_p(socket.data_path),
         {:ok, _removed} <- File.rm_rf(path) do
      File.touch(path)
    end
  end

  defp append_to_data_file(socket, file, data) do
    with {:ok, path} <- data_file_path(socket, file.name),
         {:ok, chunk} <- decode_chunk(data) do
      saved(
        socket,
        %{file | bytes: file.bytes + byte_size(chunk)},
        File.write(path, chunk, [:append])
      )
    else
      {:error, reason} -> saved(socket, file, {:error, reason})
    end
  end

  defp decode_chunk(data) do
    case Base.decode64(data || "") do
      {:ok, chunk} -> {:ok, chunk}
      :error -> {:error, :invalid_data}
    end
  end

  # The file `file-data/start` began. A chunk for any other file is saved
  # without reporting anything.
  defp receiving_file(socket, name) do
    case socket.console_file do
      %{name: ^name} = file -> file
      _ -> %{name: name, ack?: false, bytes: 0, failed?: false}
    end
  end

  # Only the file `file-data/start` began is kept, so a stray chunk for another
  # file can't replace it and stop its reports.
  defp track_file(socket, %{name: name} = file) do
    case socket.console_file do
      %{name: ^name} -> %{socket | console_file: file}
      _ -> socket
    end
  end

  defp stop_tracking_file(socket, name) do
    case socket.console_file do
      %{name: ^name} -> %{socket | console_file: nil}
      _ -> socket
    end
  end

  # How writing part of a file went. The first failure is logged and, if
  # asked, reported, and the rest of the file is then ignored.
  defp saved(socket, file, :ok), do: {socket, file}

  defp saved(socket, file, {:error, reason, _path}), do: saved(socket, file, {:error, reason})

  defp saved(socket, file, {:error, reason}) do
    message = describe_file_error(reason)

    Logger.warning(
      "[NervesHubLink] Couldn't save #{inspect(file.name)} from the console: #{message}"
    )

    socket = report(socket, file, "file-data/error", %{filename: file.name, reason: message})

    {socket, %{file | failed?: true}}
  end

  # Tells NervesHub how a file is going, if it asked. Once a file has failed,
  # only the failure is told.
  #
  # The socket the push answers with is carried on rather than discarded. It
  # holds the connection, and with it the ref the next push takes and whether
  # the connection is still up. Nothing here is known to go wrong if it is
  # dropped - a report is answered by a message the reader sees, so a dead
  # connection is reported either way - but every other caller of `push/4`
  # threads it and this one has no reason to be the exception.
  defp report(socket, %{ack?: true, failed?: false}, event, payload) do
    push(socket, @console_topic, event, payload)
  end

  defp report(socket, _file, _event, _payload), do: socket

  defp describe_file_error(:invalid_data), do: "a chunk wasn't valid Base64"

  defp describe_file_error(:not_a_plain_filename),
    do: "the filename has to be a plain name, without a path"

  defp describe_file_error(reason), do: reason |> :file.format_error() |> to_string()

  @impl GenServer
  def handle_info(:connect_check_network_availability, socket) do
    uri = URI.parse(socket.config.socket[:url])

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

  def handle_info({:update_request_timeout, kind}, socket) do
    {:noreply, resolve_update_request(socket, kind, {:error, :timeout})}
  end

  # A sleeping device has no connection to report validation over, and this
  # reschedules itself, so one left in the mailbox would poll for the whole
  # sleep - calling the client callback and failing a push every time round.
  # The check is started again by the connection that follows waking.
  def handle_info(:firmware_validation_status_check, %State{asleep: true} = socket) do
    {:noreply, %{socket | firmware_validation_timer: nil}}
  end

  def handle_info(:firmware_validation_status_check, socket) do
    if Client.firmware_validated?() do
      Logger.info("[NervesHubLink] Firmware is validated, notifying NervesHub")
      socket = push(socket, @device_topic, "firmware_validated", %{})

      {:noreply, %{socket | firmware_validation_timer: nil}}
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

    {:noreply, push(socket, @device_topic, "scripts/run", payload)}
  end

  def handle_info({:tty_data, data}, socket) do
    socket = push(socket, @console_topic, "up", %{data: data})

    {:noreply, set_iex_timer(socket)}
  end

  def handle_info({:EXIT, iex_pid, reason}, %State{iex_pid: iex_pid} = socket) do
    msg = "Remote IEx stopped: #{inspect(reason)}"
    socket = push(socket, @console_topic, "up", %{data: "\r******* #{msg} *******\r"})
    Logger.warning("[NervesHubLink] #{msg}")

    socket =
      socket
      |> start_iex()
      |> set_iex_timer()

    {:noreply, socket}
  end

  def handle_info({:EXIT, uploader_pid, reason}, %State{uploader_pid: uploader_pid} = socket) do
    case reason do
      :killed -> Logger.info("[#{inspect(__MODULE__)}] Upload cancelled")
      :normal -> Logger.debug("[#{inspect(__MODULE__)}] Upload finished")
      reason -> Logger.warning("[#{inspect(__MODULE__)}] Upload failed : #{inspect(reason)}")
    end

    {:noreply, %{socket | uploader_pid: nil}}
  end

  # A linked process this socket no longer tracks: an uploader that has already
  # reported itself finished, most often. Exits are trapped for the console and
  # the uploader, so these arrive as messages and are not a surprise.
  def handle_info({:EXIT, pid, reason}, socket) when is_pid(pid) do
    Logger.debug("[#{inspect(__MODULE__)}] #{inspect(pid)} exited : #{inspect(reason)}")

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

    socket = push(socket, @console_topic, "up", %{data: msg})

    {:noreply, stop_iex(socket)}
  end

  def handle_info(:get_network_interface, socket) do
    case network_interface(socket) do
      interface when is_binary(interface) ->
        {:noreply,
         push(socket, @device_topic, "report_network_interface", %{interface: interface})}

      result ->
        Logger.warning(
          "[NervesHubLink] Could not determine network interface: #{inspect(result)}"
        )

        Process.send_after(self(), :get_network_interface, 60_000)
        {:noreply, socket}
    end
  end

  def handle_info({:extensions_offered, chosen}, socket) do
    {:noreply, join(socket, @extensions_topic, chosen)}
  end

  # `cancel_reconnect/1` cannot retract a `:connect` that has already been
  # delivered, so a reconnect timer that fired just before the device went to
  # sleep leaves one here. Opening the connection the device has just closed on
  # purpose is the one thing a sleeping device must not do.
  def handle_info(:connect, %State{asleep: true} = socket) do
    {:noreply, %{socket | reconnect_timer: nil}}
  end

  def handle_info(:connect, socket) do
    {:noreply, connect(%{socket | reconnect_timer: nil})}
  end

  # The fallback for a device that slept for as long as it said it would and
  # whose firmware did not call `reconnect!/1` when it woke.
  def handle_info(:wake, %State{asleep: true} = socket) do
    {:noreply, wake(socket)}
  end

  def handle_info(:wake, socket) do
    {:noreply, socket}
  end

  def handle_info({:rejoin, topic}, socket) do
    {:noreply, rejoin_now(socket, topic)}
  end

  def handle_info(:heartbeat, socket) do
    case Connection.send_heartbeat(socket.connection) do
      {:ok, connection} ->
        {:noreply, socket |> put_connection(connection) |> schedule_heartbeat()}

      # A heartbeat already in the mailbox when the connection went cannot be
      # retracted, so one arrives for a connection that is already down. There
      # is nothing to report about a connection that is gone already.
      {:error, _reason, connection} ->
        {:noreply, put_connection(socket, connection)}

      # An unanswered heartbeat is how a connection that is dead but still open
      # is found, and closing it is this clause's doing, so this is where it
      # gets reported.
      {:disconnected, reason, connection} ->
        {:noreply, socket |> put_connection(connection) |> disconnected(reason)}
    end
  end

  # Anything left is either the connection's or nobody's. The connection claims
  # what belongs to it and says so when a message is not its own, which is what
  # keeps the clauses above working.
  def handle_info(message, socket) do
    case Connection.handle_transport(socket.connection, message) do
      {:ok, connection, events} ->
        {:noreply, socket |> put_connection(connection) |> apply_events(events)}

      :unknown ->
        Logger.warning("[#{inspect(__MODULE__)}] Unhandled handle_info: #{inspect(message)}")

        {:noreply, socket}
    end
  end

  defp handle_reply(ref, {:error, "detach"}, socket) do
    Extensions.detach(ref)
    {:ok, socket}
  end

  defp handle_reply(ref, reply, socket) do
    Logger.debug("[#{inspect(__MODULE__)}] Reply to #{ref} : #{inspect(reply)}")

    {:ok, socket}
  end

  defp handle_topic_close(topic, reason, socket) do
    if topic == @device_topic do
      _ = Client.handle_error(reason)
    end

    rejoin(socket, topic)
  end

  # The connection was closed on purpose and is opened again when the device
  # wakes, so nothing here reconnects it. A disconnect that arrives late - a
  # transport message already in the mailbox when the socket was closed - comes
  # through here too, and is left alone for the same reason.
  defp handle_disconnect(_reason, %State{asleep: true} = socket), do: {:ok, socket}

  defp handle_disconnect(reason, socket) do
    _ = Client.handle_error(reason)
    Alarms.set_alarm({NervesHubLink.Disconnected, [reason: reason]})

    socket =
      socket
      |> cancel_heartbeat()
      |> cancel_firmware_validation_check()
      |> fail_pending_update_requests()

    # When the failed upgrade response carried a `Date` header, the next
    # attempt signs with that time instead of the device clock, which recovers
    # a device whose RTC or NTP is not trustworthy yet. The signing itself
    # happens in `connect/1`, so what is kept here is only the hint.
    socket = %{socket | signing_time_hint: SharedSecret.server_time_hint(reason)}

    handle_redirect(socket, reason)
  end

  defp wake(socket) do
    Logger.info("[NervesHubLink] awake, reconnecting")

    maybe_cancel_timer(socket.wake_timer)

    # Straight into connecting rather than through the backoff: the connection
    # was closed on purpose, so there is nothing here to back off from.
    connect(%{socket | asleep: false, wake_timer: nil})
  end

  defp schedule_wake(nil), do: nil

  defp schedule_wake(duration_ms),
    do: Process.send_after(self(), :wake, min(duration_ms, @max_timer_ms))

  # A 3xx answer to the upgrade request is NervesHub pointing this device at
  # another host. Anything else is an ordinary disconnect, and just reconnects.
  defp handle_redirect(socket, reason) do
    with {:ok, status, headers} <- upgrade_failure(reason),
         true <- redirect_status?(status) do
      follow_redirect(socket, headers, reason)
    else
      _ -> reconnect(socket)
    end
  end

  # Past this many hops the server is redirecting in a loop, so the redirect is
  # not followed - but the device still has to keep trying, at backoff pace and
  # against the URL it has. Going quiet instead leaves it off the air with
  # nothing running that would ever bring it back.
  defp follow_redirect(%State{redirect_count: count} = socket, _headers, reason)
       when count >= @max_redirects do
    Logger.error("[NervesHubLink] maximum redirect count reached : #{inspect(reason)}")

    reconnect(socket)
  end

  defp follow_redirect(socket, headers, _reason) do
    case redirect_uri(socket.connection.uri, headers) do
      {:ok, uri} ->
        Logger.info("[NervesHubLink] redirect received : #{URI.to_string(uri)}")

        connection = Connection.put_endpoint(socket.connection, uri, socket.connection.headers)

        reconnect(%{
          socket
          | connection: connection,
            redirect_count: socket.redirect_count + 1
        })

      :error ->
        # A 3xx with nothing to redirect to. Nothing to follow, so this is
        # treated as the plain disconnect it effectively is.
        Logger.error("[NervesHubLink] redirect received without a usable location header")
        reconnect(socket)
    end
  end

  # The one place that knows how a failed HTTP upgrade is reported to us.
  # Everything else works from `{:ok, status, headers}`.
  @doc false
  @spec upgrade_failure(term()) :: {:ok, non_neg_integer(), [{binary(), binary()}]} | :error
  def upgrade_failure(
        {:upgrade_failure, %UpgradeFailureError{status_code: status, headers: headers}}
      )
      when is_integer(status) and is_list(headers) do
    {:ok, status, headers}
  end

  def upgrade_failure(_reason), do: :error

  defp redirect_status?(status), do: status >= 300 and status < 400

  # `Location` is allowed to be relative, so it is merged onto the URL the
  # device just tried. The redirect answers an HTTP request and so names an
  # http(s) scheme, but the next attempt is still a websocket upgrade.
  #
  # `URI.merge/2` takes its query from the `Location` whenever that carries a
  # path, so a bare `/socket/websocket` would drop the `vsn` the serializer was
  # chosen for and leave Phoenix reading these frames with its default one. A
  # redirect that names no query of its own keeps the current one.
  @doc false
  @spec redirect_uri(URI.t(), [{binary(), binary()}]) :: {:ok, URI.t()} | :error
  def redirect_uri(%URI{} = current_uri, headers) when is_list(headers) do
    case List.keyfind(headers, "location", 0) do
      {_name, location} when is_binary(location) and location != "" ->
        uri = current_uri |> URI.merge(location) |> websocket_scheme()

        {:ok, %{uri | query: uri.query || current_uri.query}}

      _ ->
        :error
    end
  end

  defp websocket_scheme(%URI{scheme: "http"} = uri), do: %{uri | scheme: "ws"}
  defp websocket_scheme(%URI{scheme: "https"} = uri), do: %{uri | scheme: "wss"}
  defp websocket_scheme(%URI{} = uri), do: uri

  @impl GenServer
  def terminate(_reason, socket) do
    _ = Connection.close(socket.connection)

    :ok
  end

  ##
  # The connection
  #

  # Each event the connection produced, in the order it happened, handed to the
  # function that handles it.
  defp apply_events(socket, events), do: Enum.reduce(events, socket, &apply_event/2)

  defp apply_event(:connected, socket), do: unwrap(handle_connect(socket))

  defp apply_event({:joined, topic, reply}, socket), do: unwrap(handle_join(topic, reply, socket))

  defp apply_event({:join_failed, topic, reason}, socket),
    do: unwrap(handle_topic_close(topic, reason, socket))

  defp apply_event({:topic_closed, topic, reason}, socket),
    do: unwrap(handle_topic_close(topic, reason, socket))

  # Phoenix sends this whenever a channel terminates normally, so a graceful
  # shutdown on NervesHub's side arrives here rather than as an error. The
  # device still has no channel until it joins again, and nothing else is going
  # to notice: the connection itself is healthy, so no reconnect is coming.
  defp apply_event({:topic_left, topic}, socket) do
    Logger.info("[#{inspect(__MODULE__)}] #{topic} was closed by NervesHub, rejoining")

    unwrap(rejoin(socket, topic))
  end

  defp apply_event({:message, topic, event, payload}, socket),
    do: unwrap(handle_message(topic, event, payload, socket))

  defp apply_event({:reply, ref, reply}, socket), do: unwrap(handle_reply(ref, reply, socket))

  defp apply_event({:disconnected, reason}, socket), do: disconnected(socket, reason)

  defp unwrap({:ok, %State{} = socket}), do: socket

  # Runs what a `{:disconnected, reason}` event would have run, for the cases
  # where the connection is lost without anything arriving to announce it: a
  # write that failed, an unanswered heartbeat, a connection that never opened.
  defp disconnected(socket, reason), do: unwrap(handle_disconnect(reason, socket))

  defp put_connection(socket, connection), do: %{socket | connection: connection}

  defp join(socket, topic, params) do
    case Connection.join(socket.connection, topic, params) do
      {:ok, connection} ->
        put_connection(socket, connection)

      {:error, reason, connection} ->
        Logger.warning("[NervesHubLink] could not join #{topic} : #{inspect(reason)}")

        put_connection(socket, connection)

      # The join is the first thing written after an upgrade, so it is the
      # write that finds a connection the server has already dropped. Nothing
      # else will report it: no event arrives for a write that failed, and the
      # heartbeat that would otherwise notice stops with the connection.
      {:disconnected, reason, connection} ->
        Logger.warning("[NervesHubLink] could not join #{topic} : #{inspect(reason)}")

        socket |> put_connection(connection) |> disconnected(reason)
    end
  end

  # Pushes and reports what happened, for the callers that need the ref or the
  # error. Everything else uses `push/4`.
  defp push_message(socket, topic, event, payload) do
    case Connection.push(socket.connection, topic, event, payload) do
      {:ok, ref, connection} ->
        {{:ok, ref}, put_connection(socket, connection)}

      # Refused before anything was written, so nothing has happened that the
      # rest of the socket needs to hear about.
      {:error, reason, connection} ->
        {{:error, reason}, put_connection(socket, connection)}

      # This push took the connection with it, and nothing arrived from the
      # network to announce that, so the disconnect handling runs from here or
      # not at all. It belongs here rather than in `push/4` so that the callers
      # who want the error get it too.
      {:disconnected, reason, connection} ->
        {{:error, reason}, socket |> put_connection(connection) |> disconnected(reason)}
    end
  end

  defp push(socket, topic, event, payload) do
    case push_message(socket, topic, event, payload) do
      {{:ok, _ref}, socket} ->
        socket

      {{:error, reason}, socket} ->
        Logger.warning("[NervesHubLink] could not send #{topic}:#{event} : #{inspect(reason)}")

        socket
    end
  end

  # The delay comes from the connection's own backoff, so repeated failures back
  # off and a connection that succeeds starts the next one over from the
  # shortest wait. A reconnect already due stands: more than one path can decide
  # the connection has gone - a failed write and the heartbeat that follows it,
  # say - and rescheduling would only move it one step further along the backoff.
  defp reconnect(%State{reconnect_timer: timer} = socket) when is_reference(timer) do
    {:ok, socket}
  end

  defp reconnect(socket) do
    {delay, connection} = Connection.reconnect_delay(socket.connection)

    socket = put_connection(socket, connection)

    {:ok, %{socket | reconnect_timer: Process.send_after(self(), :connect, delay)}}
  end

  # A reconnect scheduled before this connection succeeded has to go, or it
  # fires later and closes it: `connect/1` closes whatever is open first.
  defp cancel_reconnect(socket) do
    maybe_cancel_timer(socket.reconnect_timer)

    %{socket | reconnect_timer: nil}
  end

  defp rejoin(socket, topic) do
    {delay, connection} = Connection.rejoin_delay(socket.connection, topic)

    _ = Process.send_after(self(), {:rejoin, topic}, delay)

    {:ok, put_connection(socket, connection)}
  end

  defp rejoin_now(socket, topic) do
    {socket, result} = send_rejoin(socket, topic)

    case result do
      {:ok, connection} ->
        put_connection(socket, connection)

      # Not worth retrying from here: the topics are joined again when the next
      # connection succeeds.
      {:error, reason, connection} ->
        Logger.warning("[NervesHubLink] could not rejoin #{topic} : #{inspect(reason)}")

        put_connection(socket, connection)

      # As in `join/3`: this write is what closed the connection, so the
      # reconnect is scheduled here or never.
      {:disconnected, reason, connection} ->
        Logger.warning("[NervesHubLink] could not rejoin #{topic} : #{inspect(reason)}")

        socket |> put_connection(connection) |> disconnected(reason)
    end
  end

  # `Connection.rejoin/2` repeats the params the topic was joined with, which
  # is right for every topic but the device one: an update may have started or
  # finished during the backoff, and the device join is what tells NervesHub
  # which update to keep going. So that one is sent as a fresh join, built now.
  # A topic that was never joined still goes through `Connection`, so that it
  # answers `:never_joined` rather than this sending a first join for it.
  defp send_rejoin(%State{} = socket, @device_topic) do
    if Connection.join_status(socket.connection, @device_topic) do
      params = device_join_params(socket)

      {%{socket | params: params}, Connection.join(socket.connection, @device_topic, params)}
    else
      {socket, Connection.rejoin(socket.connection, @device_topic)}
    end
  end

  defp send_rejoin(socket, topic), do: {socket, Connection.rejoin(socket.connection, topic)}

  # Phoenix drops a connection that has been quiet for 60 seconds, and an
  # unanswered one is how a connection that is dead without either end noticing
  # gets found out.
  defp schedule_heartbeat(socket) do
    case socket.config.heartbeat_interval_msec do
      interval when is_integer(interval) and interval > 0 ->
        socket = cancel_heartbeat(socket)

        %{socket | heartbeat_timer: Process.send_after(self(), :heartbeat, interval)}

      _ ->
        socket
    end
  end

  # The notification it exists to send can only go over a connection, so a
  # timer left running past one fires while disconnected, fails to push, and
  # clears itself - spending the notification. `handle_connect/1` schedules it
  # again if the firmware still needs it.
  defp cancel_firmware_validation_check(socket) do
    maybe_cancel_timer(socket.firmware_validation_timer)

    %{socket | firmware_validation_timer: nil}
  end

  defp cancel_heartbeat(socket) do
    maybe_cancel_timer(socket.heartbeat_timer)

    %{socket | heartbeat_timer: nil}
  end

  ##
  # State
  #

  defp joined?(%State{} = socket, topic), do: Connection.joined?(socket.connection, topic)

  defp connected?(%State{} = socket), do: Connection.connected?(socket.connection)

  # A delay list may be configured as a bare number, and has to have at least
  # one entry for the backoff to index into.
  defp backoff_list(nil, default), do: [default]

  defp backoff_list(delays, default) do
    case List.flatten([delays]) do
      [] -> [default]
      delays -> delays
    end
  end

  defp network_interface(socket) do
    case Connection.mint_socket(socket.connection) do
      nil -> nil
      mint_socket -> NetworkInterface.from_socket(mint_socket)
    end
  end

  # Falling back to JSON rather than raising: a serializer the device can't use
  # is a configuration mistake, and refusing to connect over it would leave the
  # device unreachable, including for the update that would fix the mistake.
  @doc false
  @spec serializer_for(Configurator.Config.t()) :: {URI.t(), module()}
  def serializer_for(%{serializer: :msgpack} = config) do
    if Code.ensure_loaded?(NervesHubLink.Connection.Serializer.MsgPack) do
      {url_with_vsn(config, @msgpack_vsn), NervesHubLink.Connection.Serializer.MsgPack}
    else
      Logger.error(
        "[NervesHubLink] the :msgpack serializer needs the :msgpax dependency, using JSON instead"
      )

      json_serializer(config)
    end
  end

  def serializer_for(%{serializer: :json} = config), do: json_serializer(config)

  def serializer_for(config) do
    Logger.error(
      "[NervesHubLink] unknown serializer #{inspect(config.serializer)}, using JSON instead"
    )

    json_serializer(config)
  end

  defp json_serializer(config) do
    {url_with_vsn(config, @json_vsn), Connection.Serializer.JSON}
  end

  # The `vsn` we ask for has to be the one matching the serializer we chose, so
  # it is set here rather than left to a default further down, and it overrides
  # a `vsn` in a configured URL. Any other query parameters are kept.
  defp url_with_vsn(config, vsn) do
    url = config.socket[:url]

    query =
      (url.query || "")
      |> URI.decode_query()
      |> Map.put("vsn", vsn)
      |> URI.encode_query()

    %{url | query: query}
  end

  # A device-initiated request is answered by a separate message rather than a
  # reply to the push, so the caller is parked here until that message arrives —
  # or until the timeout does, so a lost answer cannot leak a stuck caller.
  defp start_update_request(socket, kind, from, event, payload) do
    cond do
      not joined?(socket, @device_topic) ->
        {:reply, {:error, :disconnected}, socket}

      Map.has_key?(socket.pending_update_requests, kind) ->
        {:reply, {:error, :already_in_progress}, socket}

      true ->
        case push_message(socket, @device_topic, event, payload) do
          {{:ok, _ref}, socket} ->
            timer =
              Process.send_after(self(), {:update_request_timeout, kind}, @update_request_timeout)

            pending = Map.put(socket.pending_update_requests, kind, {from, timer})

            {:noreply, %{socket | pending_update_requests: pending}}

          {{:error, reason}, socket} ->
            {:reply, {:error, reason}, socket}
        end
    end
  end

  # Nothing can answer these once the connection has gone, and waiting out the
  # timeout would report one as a timeout rather than what it was.
  defp fail_pending_update_requests(%State{pending_update_requests: pending} = socket)
       when map_size(pending) == 0,
       do: socket

  defp fail_pending_update_requests(socket) do
    Enum.each(socket.pending_update_requests, fn {_kind, {from, timer}} ->
      _ = Process.cancel_timer(timer)
      GenServer.reply(from, {:error, :disconnected})
    end)

    %{socket | pending_update_requests: %{}}
  end

  defp resolve_update_request(socket, kind, result) do
    case Map.pop(socket.pending_update_requests, kind) do
      {nil, _pending} ->
        socket

      {{from, timer}, pending} ->
        _ = Process.cancel_timer(timer)
        GenServer.reply(from, result)
        %{socket | pending_update_requests: pending}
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

  # `UpdateManager` and `ArchiveManager` are siblings under a `:one_for_one`
  # supervisor, so a restart of either does not restart this process. Calling a
  # name that is momentarily not there exits the caller, which would take the
  # connection down over something local - and losing the connection is how the
  # device would have been told about it.
  defp ask_sibling(description, fun, unavailable) do
    fun.()
  catch
    :exit, reason ->
      Logger.warning("[NervesHubLink] could not #{description} : #{inspect(reason)}")

      unavailable
  end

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
    ssl_opts = if config.socket[:url].scheme == "wss", do: config.ssl, else: []

    transport_opts =
      send_timeout_opts(config)
      |> Keyword.merge(connect_timeout_opts(config))
      |> Keyword.merge(ssl_opts)

    base =
      case transport_opts do
        [] -> [protocols: [:http1]]
        opts -> [protocols: [:http1], transport_opts: opts]
      end

    merge_http_opts(base, config.socket[:http_opts] || [])
  end

  # Bounds how long a write to the socket may block. Without this a stalled
  # write - a server that has stopped reading, so the send buffer never
  # drains - blocks the connection indefinitely, and takes the heartbeat that
  # would otherwise notice the dead link down with it. The device then sits
  # there believing it is connected until something reboots it.
  #
  # `send_timeout_close` closes the socket when the timeout trips, so the
  # ordinary disconnect and reconnect path takes over.
  defp send_timeout_opts(%{send_timeout_msec: timeout}) when timeout in [0, nil], do: []

  defp send_timeout_opts(%{send_timeout_msec: timeout}),
    do: [send_timeout: timeout, send_timeout_close: true]

  # Bounds how long opening the connection - DNS, TCP, and the TLS handshake -
  # may take. `Mint` allows 30 seconds, and the connect runs in this process,
  # so until it returns every call into the socket queues behind it and callers
  # waiting the default 5 seconds exit instead. 10 seconds is what
  # `upgrade_timeout_msec` allows: the handshake and the upgrade that follows
  # it get the same budget before the device gives up and backs off.
  defp connect_timeout_opts(%{connect_timeout_msec: timeout}) when timeout in [0, nil], do: []

  defp connect_timeout_opts(%{connect_timeout_msec: timeout}), do: [timeout: timeout]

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
    if socket.params["meta"]["firmware_validated"] == true do
      Logger.debug("[NervesHubLink] Firmware validated and information sent during connection")
      socket
    else
      maybe_cancel_timer(socket.firmware_validation_timer)

      timer =
        Process.send_after(
          self(),
          :firmware_validation_status_check,
          @firmware_validation_check_interval
        )

      %{socket | firmware_validation_timer: timer}
    end
  end

  defp device_join_params(socket) do
    currently_downloading_uuid =
      ask_sibling(
        "ask UpdateManager what it is downloading",
        &UpdateManager.currently_downloading_uuid/0,
        nil
      )

    socket.params
    |> Map.put("currently_downloading_uuid", currently_downloading_uuid)
    |> put_current_update_id(current_update_id())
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

    push(socket, @device_topic, "fwup_progress", payload)
  end

  defp push_update_status(socket, status, update_id) do
    payload =
      case status do
        :received ->
          %{status: :received}

        {:started, downloader_network_interface} ->
          %{status: :started, downloader_network_interface: downloader_network_interface}

        :completed ->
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

    socket =
      if status == :completed do
        # Make sure older versions of Hub get the final 100% message
        final_progress = with_update_id(%{stage: :updating, value: 100}, update_id)

        push(socket, @device_topic, "fwup_progress", final_progress)
      else
        socket
      end

    push(socket, @device_topic, "status_update", with_update_id(payload, update_id))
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
    ask_sibling(
      "ask UpdateManager which update it is working on",
      &UpdateManager.current_update_id/0,
      nil
    )
  end

  # The console only needs to know which protocol versions it is talking to.
  # The rest of the join params describe the device and its firmware, and the
  # device channel has already sent them.
  @console_join_params ["console_version", "device_api_version"]

  defp maybe_join_console(socket) do
    if socket.remote_iex do
      join(socket, @console_topic, Map.take(socket.params, @console_join_params))
    else
      socket
    end
  end

  defp set_iex_timer(socket) do
    timeout = socket.config.remote_iex_timeout * 1000

    maybe_cancel_timer(socket.iex_timer)

    %{socket | iex_timer: Process.send_after(self(), :iex_timeout, timeout)}
  end

  defp start_iex(socket) do
    shell_opts = [[dot_iex_path: dot_iex_path()]]
    {:ok, iex_pid} = ExTTY.start_link(handler: self(), type: :elixir, shell_opts: shell_opts)
    %{socket | iex_pid: iex_pid}
  end

  defp dot_iex_path() do
    [".iex.exs", "~/.iex.exs", "/etc/iex.exs"]
    |> Enum.map(&Path.expand/1)
    |> Enum.find("", &File.regular?/1)
  end

  defp stop_iex(%State{iex_pid: nil} = socket), do: socket

  defp stop_iex(%State{iex_pid: iex} = socket) do
    _ = Process.unlink(iex)
    GenServer.stop(iex, :normal, 10_000)
    %{socket | iex_pid: nil}
  end

  defp maybe_cancel_timer(nil), do: :ok

  defp maybe_cancel_timer(pid) do
    _ = Process.cancel_timer(pid)
    :ok
  end
end
