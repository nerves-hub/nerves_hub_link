# SPDX-FileCopyrightText: 2020 Jacob Arellano
# SPDX-FileCopyrightText: 2020 Jon Carstens
# SPDX-FileCopyrightText: 2021 Connor Rigby
# SPDX-FileCopyrightText: 2021 Frank Hunleth
# SPDX-FileCopyrightText: 2023 Eric Oestrich
# SPDX-FileCopyrightText: 2024 Josh Kalderimis
# SPDX-FileCopyrightText: 2024 Lars Wikman
# SPDX-FileCopyrightText: 2024 Nate Shoemaker
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Configurator do
  @moduledoc """
  Behaviour for implementing a configurator.

  Implementing a new one would typically be relevant if you need a new way
  of doing authentication or other configuration. New security hardware or
  a new way to make the private key, shared secret available.

  If you want to control the firmware updates look at `NervesHubLink.Client`
  instead.

  ## When the credentials can't be built

  The hardware holding a device's certificate and key doesn't always answer:
  a crypto chip that's busy at boot, a TPM still initializing. A configurator
  that can't build them returns `{:error, reason}` from `c:build/1`, or raises,
  and NervesHubLink carries on without them rather than stopping. It doesn't
  connect until `c:build/1` succeeds, and then connects with everything it
  built. The firmware update settings (`:fwup_devpath`, `:fwup_task`,
  `:fwup_extra_options`, `:fwup_env`, `:updater`) and `:data_path` are read
  once, as NervesHubLink starts, so until it restarts they're what the config
  held before the configurator ran.

  The socket checks the credentials before every connection attempt with
  `check_credentials/1`, and won't dial with ones it can see are unusable, such
  as an empty `:cert`. When they are, or when they fail in the TLS handshake
  (the server refuses them, or the key can't sign), it builds them again with
  `refresh_credentials/1`, and waits the reconnect backoff between tries. So
  `c:build/1` may run more than once, and has to be safe to run again. A
  configurator that can rebuild its credentials more cheaply than with
  `c:build/1` can implement `c:refresh/1`.

  It builds them in a task of its own, so the socket goes on answering
  meanwhile, and stops a build that takes more than 30 seconds, which counts as
  an attempt that failed. Stopping it may not stop a program it started, so a
  configurator that runs one, such as `p11tool`, should give it a timeout of its
  own.

  A failure's reason is logged, so return `{:error, reason}`, or raise a
  `RuntimeError` with a message, to say what went wrong. Any other exception
  is logged by its module only, and an exit by its kind, since what they carry
  can hold the key or the shared secret.

  Each time building them again doesn't help, or credentials that passed the
  check fail in the TLS handshake, the app's client hears about it
  through `c:NervesHubLink.Client.handle_unusable_credentials/2`, with how many
  times in a row it's happened since the device last connected. That's the
  place to reset the hardware, or to reboot after a limit high enough that a
  network sending TLS alerts can't cause a reboot loop.
  """

  alias __MODULE__.Config
  alias Nerves.Runtime.KV
  alias NervesHubLink.Backoff
  alias NervesHubLink.UpdateManager.StreamingUpdater

  require Logger

  @device_api_version "2.4.0"
  @console_version "2.1.0"

  defmodule Config do
    @moduledoc """
    Data structure for holding configuration information provided by the configurator.
    """

    defstruct archive_public_keys: [],
              build: nil,
              compress: true,
              connect: true,
              connect_wait_for_network: true,
              data_path: "/data/nerves-hub",
              device_api_host: nil,
              device_api_port: nil,
              device_api_sni: nil,
              fwup_devpath: "/dev/mmcblk0",
              fwup_env: [],
              fwup_public_keys: [],
              fwup_extra_options: [],
              fwup_task: "upgrade",
              heartbeat_interval_msec: 30_000,
              host: "localhost",
              nerves_key: [],
              params: %{},
              rejoin_after: [5_000],
              remote_iex: false,
              remote_iex_timeout: 5 * 60,
              request_archive_public_keys: false,
              request_fwup_public_keys: false,
              shared_secret: [],
              serializer: :json,
              sni: nil,
              socket: [],
              ssl: [],
              tpm: [],
              updater: StreamingUpdater

    @typedoc """
    `:build` is how `build/0` built the config, so its credentials can be
    built again from where it started: the `:configurator`, the SSL options as
    they were before it added any (`:base_ssl`), and whether it `:failed`, in
    which case the socket won't connect with the config. It's `nil` for a
    config `build/0` didn't build.

    A config with `:build` has its credentials built again from these, and
    after a failed boot build is replaced whole, so changes an app makes to it
    after `build/0` don't last. Make them in a configurator instead, or set
    `:build` to `nil` to have the config used as given.
    """
    @type build() :: %{
            configurator: module(),
            base_ssl: [:ssl.tls_client_option()],
            failed: boolean()
          }

    @type t() :: %__MODULE__{
            archive_public_keys: [binary()],
            build: build() | nil,
            compress: boolean(),
            connect: boolean(),
            connect_wait_for_network: boolean(),
            data_path: Path.t(),
            device_api_host: String.t(),
            device_api_port: String.t(),
            device_api_sni: charlist(),
            fwup_devpath: Path.t(),
            fwup_env: [{String.t(), String.t()}],
            fwup_public_keys: [binary()],
            fwup_task: String.t(),
            heartbeat_interval_msec: integer(),
            host: String.t(),
            nerves_key: any(),
            params: map(),
            rejoin_after: integer() | [integer()],
            remote_iex: boolean(),
            remote_iex_timeout: integer(),
            request_archive_public_keys: boolean(),
            request_fwup_public_keys: boolean(),
            shared_secret: [product_key: String.t(), product_secret: String.t()],
            serializer: atom(),
            sni: String.t(),
            socket: any(),
            ssl: [:ssl.tls_client_option()],
            tpm: any(),
            updater: NervesHubLink.UpdateManager.Updater.t()
          }
  end

  @doc """
  Builds the config, adding whatever the device authenticates with.

  Return `{:error, reason}` when the credentials can't be built yet. This may
  be called again, before a later connection attempt, so it has to be safe to
  repeat. See "When the credentials can't be built" above.
  """
  @callback build(Config.t()) :: Config.t() | {:error, reason :: term()}

  @doc """
  Builds the credentials again, before a connection attempt, when they were
  unusable or failed in the last attempt's TLS handshake.

  Optional. It receives the current config, and only the `:ssl` options of the
  result are used. Without it, `c:build/1` runs again from the SSL options as
  they were before the configurator added credentials. Until `c:build/1` has
  succeeded once, `c:build/1` runs instead of this.
  """
  @callback refresh(Config.t()) :: Config.t() | {:error, reason :: term()}

  @optional_callbacks refresh: 1

  @fwup_devpath "nerves_fw_devpath"

  @spec build :: Config.t()
  def build() do
    configurator = fetch_configurator()

    case build_with(configurator) do
      {:ok, config} ->
        config

      # A configurator that can't build the config yet doesn't stop
      # NervesHubLink. The socket won't dial with what it has, and builds it
      # again before each attempt until the configurator succeeds.
      {:error, reason, base} ->
        Logger.error(
          "[NervesHubLink] #{inspect(configurator)} couldn't build the connection's config, trying again before connecting: #{inspect(reason)}"
        )

        finish_build(base, %{configurator: configurator, base_ssl: base.ssl, failed: true})
    end
  end

  defp build_with(configurator) do
    base = base_config()

    case call_configurator(configurator, :build, base) do
      {:ok, config} ->
        {:ok,
         finish_build(config, %{configurator: configurator, base_ssl: base.ssl, failed: false})}

      {:error, reason} ->
        {:error, reason, base}
    end
  end

  defp finish_build(config, build) do
    config
    |> struct!(build: build)
    |> add_socket_opts()
    |> add_fwup_public_keys()
    |> add_archive_public_keys()
  end

  @doc """
  Builds the connection's credentials again.

  The socket calls this before a connection attempt when the credentials are
  unusable or failed in the last attempt's TLS handshake. It calls the
  configurator's `c:refresh/1` if it has one, otherwise `c:build/1`
  from the SSL options as they were before the configurator added anything,
  and takes only the `:ssl` options of the result, so public keys NervesHub
  sent since startup are kept. A config whose configurator failed in `build/0`
  has never connected, so it is built again whole and replaced, keeping
  whatever else the configurator sets for the connection, such as a shared
  secret's headers, CA certificates or public keys. Returns
  `{:error, :no_configurator}` for a config with no `:build`, such as one an
  app built without `build/0`.
  """
  @spec refresh_credentials(Config.t()) :: {:ok, Config.t()} | {:error, term()}
  def refresh_credentials(%Config{build: nil}), do: {:error, :no_configurator}

  def refresh_credentials(%Config{build: %{failed: true, configurator: configurator}}) do
    case build_with(configurator) do
      {:ok, config} -> {:ok, config}
      {:error, reason, _base} -> {:error, reason}
    end
  end

  def refresh_credentials(
        %Config{build: %{configurator: configurator, base_ssl: base_ssl}} = config
      ) do
    result =
      if Code.ensure_loaded?(configurator) and function_exported?(configurator, :refresh, 1) do
        call_configurator(configurator, :refresh, config)
      else
        call_configurator(configurator, :build, %{config | ssl: base_ssl})
      end

    with {:ok, %Config{ssl: ssl}} <- result do
      {:ok, put_ssl(config, ssl)}
    end
  end

  # A configurator talks to hardware, so whatever goes wrong in it is an
  # error to try again later, not a crash.
  #
  # The reason is logged, and a term the configurator didn't choose as its
  # reason can hold what it was given, such as the key or the shared secret:
  # an unexpected return, a KeyError or MatchError built from the config, or
  # an exit carrying the call that failed. So only a RuntimeError's message,
  # which the configurator wrote, is kept whole.
  defp call_configurator(configurator, function, config) do
    case apply(configurator, function, [config]) do
      %Config{} = config -> {:ok, config}
      {:error, _reason} = error -> error
      _other -> {:error, :unexpected_return}
    end
  rescue
    exception in RuntimeError -> {:error, exception}
    exception -> {:error, {:raised, exception.__struct__}}
  catch
    :exit, reason -> {:error, {:exit, exit_kind(reason)}}
  end

  defp exit_kind(reason) when is_atom(reason), do: reason
  defp exit_kind({reason, _call}) when is_atom(reason), do: reason
  defp exit_kind(_reason), do: :other

  # The socket's transport options carry a copy of the SSL options; see
  # add_socket_opts/1.
  defp put_ssl(config, ssl) do
    transport_opts =
      (config.socket[:transport_opts] || [])
      |> Keyword.put(:socket_opts, ssl)

    %{config | ssl: ssl, socket: Keyword.put(config.socket, :transport_opts, transport_opts)}
  end

  @doc """
  Checks that the config's credentials are ones a TLS connection can use.

  `:ssl` accepts options it can't use, such as an empty `:cert`, and only fails
  in the handshake, where the server sees no more than an alert and can't tell
  which device it was. This catches what can be seen without the network: a
  certificate that's missing, empty or doesn't decode, a key that's missing or
  empty, and a `:certfile` or `:keyfile` that doesn't exist or is empty. As
  `:ssl` does, it takes a `:certfile` with no key given to hold the key too.

  It doesn't check dates, since a device's clock may be wrong until it syncs,
  or whether the key matches the certificate, which a key held in hardware can
  only show by signing. A connection that isn't over TLS, is signed with a
  shared secret, or uses `:certs_keys` has nothing to check.

  A config whose configurator failed when `build/0` ran is refused with
  `{:error, :configurator_failed}`, even when the credentials in it look
  usable, since the configurator may set more than them.
  """
  @spec check_credentials(Config.t()) :: :ok | {:error, term()}
  def check_credentials(%Config{build: %{failed: true}}), do: {:error, :configurator_failed}

  def check_credentials(%Config{socket: socket, ssl: ssl}) do
    cond do
      not tls?(socket[:url]) -> :ok
      List.keymember?(socket[:headers] || [], "x-nh-signature", 0) -> :ok
      ssl[:certs_keys] not in [nil, []] -> :ok
      true -> with :ok <- check_cert(ssl), do: check_key(ssl)
    end
  end

  defp tls?(%URI{scheme: scheme}), do: scheme == "wss"
  defp tls?(url) when is_binary(url), do: tls?(URI.parse(url))
  defp tls?(_url), do: false

  defp check_cert(ssl) do
    cond do
      Keyword.has_key?(ssl, :cert) -> check_cert_der(ssl[:cert])
      Keyword.has_key?(ssl, :certfile) -> check_file(:certfile, ssl[:certfile])
      true -> {:error, :no_cert}
    end
  end

  defp check_cert_der(nil), do: {:error, :no_cert}
  defp check_cert_der(empty) when empty in ["", []], do: {:error, {:cert, :empty}}

  defp check_cert_der(certs) when is_list(certs) do
    Enum.find_value(certs, :ok, fn der ->
      with :ok <- check_cert_der(der), do: nil
    end)
  end

  defp check_cert_der(der) when is_binary(der) do
    _ = :public_key.pkix_decode_cert(der, :plain)
    :ok
  rescue
    _error -> {:error, {:cert, :undecodable}}
  end

  defp check_cert_der(_other), do: {:error, {:cert, :undecodable}}

  defp check_key(ssl) do
    cond do
      Keyword.has_key?(ssl, :key) -> check_key_value(ssl[:key])
      Keyword.has_key?(ssl, :keyfile) -> check_file(:keyfile, ssl[:keyfile])
      # Given neither, :ssl reads the key from the certificate's file, which
      # check_cert/1 has already checked.
      Keyword.has_key?(ssl, :certfile) -> :ok
      true -> {:error, :no_key}
    end
  end

  defp check_key_value(nil), do: {:error, :no_key}
  defp check_key_value({_type, ""}), do: {:error, {:key, :empty}}
  # A key held in an engine, or behind a sign_fun, can only be checked by
  # using it, so anything else is left to :ssl.
  defp check_key_value(_key), do: :ok

  defp check_file(option, path) when is_binary(path) or is_list(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > 0 -> :ok
      {:ok, %File.Stat{type: :regular}} -> {:error, {option, :empty}}
      {:ok, %File.Stat{type: type}} -> {:error, {option, type}}
      {:error, reason} -> {:error, {option, reason}}
    end
  end

  defp check_file(option, _path), do: {:error, {option, :invalid}}

  @spec fetch_configurator :: atom()
  def fetch_configurator() do
    cond do
      configurator = Application.get_env(:nerves_hub_link, :configurator) ->
        configurator

      Code.ensure_loaded?(NervesKey) ->
        NervesHubLink.Configurator.NervesKey

      Code.ensure_loaded?(TPM) ->
        NervesHubLink.Configurator.TPM

      true ->
        NervesHubLink.Configurator.SharedSecret
    end
  end

  defp add_socket_opts(config) do
    # PhoenixClient requires these SSL options be passed as
    # [transport_opts: [socket_opts: ssl]]. So for convenience,
    # we'll bundle it all here as expected without overriding
    # any other items that may have been provided in :socket or
    # :transport_opts keys previously.
    transport_opts = config.socket[:transport_opts] || []
    transport_opts = Keyword.put(transport_opts, :socket_opts, config.ssl)

    socket =
      config.socket
      |> Keyword.put(:transport_opts, transport_opts)
      |> Keyword.update(:headers, [{"user-agent", user_agent()}], &put_user_agent/1)
      |> Keyword.put_new_lazy(:reconnect_after_msec, fn ->
        # Default retry interval
        # 1 second minimum delay that doubles up to 60 seconds. Up to 50% of
        # the delay is added to introduce jitter into the retry attempts.
        Backoff.delay_list(1000, 60000, 0.50)
      end)

    %{config | socket: socket}
  end

  @doc """
  The product token this library names itself with: `NHL/<version>`.

  It's sent as the `User-Agent` of the socket's websocket upgrade and of
  firmware downloads. NervesHub records it for each connection, which is how
  it knows which version of NervesHubLink a device runs.
  """
  @spec user_agent() :: String.t()
  def user_agent(), do: "NHL/#{Application.spec(:nerves_hub_link, :vsn)}"

  # Without a User-Agent, Mint sends its own (`mint/<version>`), which tells
  # NervesHub nothing about the device. This runs after the configurator's
  # `build/1` because `SharedSecret` replaces the headers, and it leaves alone a
  # User-Agent that's already been set.
  defp put_user_agent(headers) do
    if Enum.any?(headers, &user_agent_header?/1) do
      headers
    else
      [{"user-agent", user_agent()} | headers]
    end
  end

  defp user_agent_header?({name, _value}), do: String.downcase(to_string(name)) == "user-agent"

  defp base_config() do
    base = struct(Config, Application.get_all_env(:nerves_hub_link))

    connection_config_warnings(base)

    host =
      if base.device_api_host do
        "wss://#{base.device_api_host}:#{base.device_api_port || 443}"
      else
        if String.contains?(base.host, "://"), do: base.host, else: "wss://#{base.host}"
      end

    url = URI.parse(host) |> URI.merge("/socket/websocket")

    socket = Keyword.put_new(base.socket, :url, url)

    ssl =
      base.ssl
      |> Keyword.put_new(:verify, :verify_peer)
      |> Keyword.put_new(:versions, [:"tlsv1.2"])
      |> update_server_name_indication(base)

    fwup_devpath = KV.get(@fwup_devpath)

    params =
      KV.get_all_active()
      |> Map.put("fwup_version", fwup_version())
      |> Map.put("device_api_version", @device_api_version)
      |> Map.put("console_version", @console_version)

    %{base | params: params, socket: socket, ssl: ssl, fwup_devpath: fwup_devpath}
  end

  defp update_server_name_indication(ssl, base) do
    if base.sni || base.device_api_sni do
      Keyword.put_new(ssl, :server_name_indication, to_charlist(base.sni || base.device_api_sni))
    else
      ssl
    end
  end

  defp fwup_version() do
    {version_string, 0} = System.cmd("fwup", ["--version"])
    String.trim(version_string)
  end

  defp add_fwup_public_keys(config) do
    fwup_public_keys = for key <- config.fwup_public_keys, is_binary(key), do: key

    if Enum.empty?(fwup_public_keys) || config.request_fwup_public_keys do
      Logger.debug(
        "[NervesHubLink] Requesting public keys for firmware verification during socket connection"
      )

      params = Map.put(config.params, "fwup_public_keys", "on_connect")

      %{config | params: params}
    else
      Logger.debug(
        "[NervesHubLink] #{Enum.count(fwup_public_keys)} public key(s) for firmware verification configured"
      )

      %{config | fwup_public_keys: fwup_public_keys}
    end
  end

  defp add_archive_public_keys(config) do
    archive_public_keys = for key <- config.archive_public_keys, is_binary(key), do: key

    cond do
      config.request_archive_public_keys ->
        Logger.debug(
          "[NervesHubLink] Requesting public keys for archive verification during socket connection"
        )

        archive_public_keys_on_connect_config(config)

      Enum.any?(archive_public_keys) ->
        Logger.debug(
          "[NervesHubLink] #{Enum.count(archive_public_keys)} public key(s) for archive verification configured"
        )

        %{config | archive_public_keys: archive_public_keys}

      Enum.any?(config.fwup_public_keys) ->
        Logger.debug(
          "[NervesHubLink] Using public keys configured in `fwup_public_keys` for archive verification"
        )

        %{config | archive_public_keys: config.fwup_public_keys}

      true ->
        Logger.debug(
          "[NervesHubLink] Requesting public keys for archive verification during socket connection (no public keys configured)"
        )

        archive_public_keys_on_connect_config(config)
    end
  end

  defp archive_public_keys_on_connect_config(config) do
    params = Map.put(config.params, "archive_public_keys", "on_connect")

    %{config | params: params}
  end

  defp connection_config_warnings(base) do
    if base.device_api_host || base.device_api_port || base.device_api_sni do
      Logger.warning("[NervesHubLink] CONFIG DEPRECATION WARNINGS")

      if base.device_api_host do
        Logger.warning(
          "[NervesHubLink] `device_api_host` has been deprecated, please update your config to use `host`."
        )
      end

      if base.device_api_port do
        Logger.warning(
          "[NervesHubLink] `device_api_port` has been deprecated, please update your config to use `host` and include the port number."
        )
      end

      if base.device_api_sni do
        Logger.warning(
          "[NervesHubLink] `device_api_sni` has been deprecated, please update your config to use `sni`."
        )
      end
    end
  end
end
