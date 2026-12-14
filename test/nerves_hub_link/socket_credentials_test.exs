# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.SocketCredentialsTest do
  @moduledoc """
  Checks that the socket won't dial with credentials it can see are unusable,
  and builds them again when they are, or when they fail in the handshake.
  """

  # async: false because the ScriptedConfigurator is registered by name, Mox is
  # global for the socket process, and the alarms are the node's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [capture_log: 1]
  import Mox

  alias NervesHubLink.Alarms
  alias NervesHubLink.ClientMock
  alias NervesHubLink.ClientStub
  alias NervesHubLink.Configurator.Config
  alias NervesHubLink.FwupConfig
  alias NervesHubLink.Socket
  alias NervesHubLink.Support.ScriptedConfigurator
  alias NervesHubLink.Support.TLSCredentials
  alias NervesHubLink.UpdateManager
  alias NervesHubLink.UpdateManager.UpdaterMock
  alias Slipstream.Commands.OpenConnection

  @wss URI.parse("wss://nh.test/socket/websocket")
  # How Mint reports a server that refused the device's certificate.
  @unknown_ca {:error,
               %Mint.TransportError{
                 reason:
                   {:tls_alert,
                    {:unknown_ca,
                     ~c"TLS client: In state cipher received SERVER ALERT: Fatal - Unknown CA\n"}}
               }}
  # The test server's certificate names no host, so the device doesn't check
  # it. Only the device's own certificate is under test.
  @base_ssl [verify: :verify_none, versions: [:"tlsv1.2"]]

  setup :set_mox_global

  setup do
    stub_with(ClientMock, ClientStub)
    stub(ClientMock, :connected, fn -> :ok end)
    stub(ClientMock, :reconnect_backoff, fn -> [10] end)
    stub(ClientMock, :firmware_validated?, fn -> true end)
    stub(ClientMock, :firmware_auto_revert_detected?, fn -> false end)

    start_supervised!({Task.Supervisor, name: NervesHubLink.CredentialsTaskSupervisor})

    on_exit(fn -> Alarms.clear_alarm(NervesHubLink.Disconnected) end)

    %{credentials: TLSCredentials.generate()}
  end

  describe "after a disconnect" do
    test "builds the credentials again when the handshake failed, and reconnects with them",
         %{credentials: credentials} do
      rejected = TLSCredentials.generate()

      start_supervised!(
        {ScriptedConfigurator, [{:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      {:ok, socket} =
        Socket.handle_disconnect(
          @unknown_ca,
          disconnected_socket(cert: rejected.cert, key: rejected.key)
        )

      socket = finish_build(socket)
      assert_received {:configurator_build, @base_ssl}
      assert socket.assigns.config.ssl[:cert] == credentials.cert

      assert_receive {:__slipstream_command__, %OpenConnection{config: config}}
      assert config.mint_opts[:transport_opts][:cert] == credentials.cert
    end

    test "leaves the credentials alone when the connection closed for another reason",
         %{credentials: credentials} do
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: "never used"}]})

      {:ok, socket} =
        Socket.handle_disconnect(
          {:error, :closed},
          disconnected_socket(cert: credentials.cert, key: credentials.key)
        )

      refute_received {:configurator_build, _ssl}
      assert socket.assigns.config.ssl[:cert] == credentials.cert
      assert_receive {:__slipstream_command__, %OpenConnection{}}
    end

    test "waits instead of dialing while the credentials are unusable", %{
      credentials: credentials
    } do
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: ""}]})

      {:ok, socket} =
        Socket.handle_disconnect(
          {:error, :closed},
          disconnected_socket(cert: "", key: credentials.key)
        )

      socket = finish_build(socket)
      assert_received {:configurator_build, _ssl}
      assert socket.assigns.credentials_timer
      assert socket.assigns.credential_failures == 1

      alarm = {NervesHubLink.Disconnected, [reason: {:unusable_credentials, {:cert, :empty}}]}
      assert wait_until(fn -> alarm in Alarms.get_alarms() end)

      assert_receive :retry_credentials
      refute_receive {:__slipstream_command__, _command}, 100
    end

    test "reconnects once the credentials can be built", %{credentials: credentials} do
      start_supervised!(
        {ScriptedConfigurator,
         [{:ssl, cert: ""}, {:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      {:ok, socket} =
        Socket.handle_disconnect(
          {:error, :closed},
          disconnected_socket(cert: "", key: credentials.key)
        )

      socket = finish_build(socket)
      assert_receive :retry_credentials
      {:noreply, socket} = Socket.handle_info(:retry_credentials, socket)
      socket = finish_build(socket)

      # Kept until the device connects, so a handshake that fails next counts
      # on from here.
      assert socket.assigns.credential_failures == 1
      assert_receive {:__slipstream_command__, %OpenConnection{config: config}}
      assert config.mint_opts[:transport_opts][:cert] == credentials.cert
    end

    test "tells the client each time building them again hasn't helped", %{
      credentials: credentials
    } do
      report_unusable_credentials()

      start_supervised!(
        {ScriptedConfigurator,
         [
           {:ssl, cert: ""},
           {:ssl, cert: "ima cert!"},
           {:ssl, cert: credentials.cert, key: credentials.key}
         ]}
      )

      {:ok, socket} =
        Socket.handle_disconnect(
          {:error, :closed},
          disconnected_socket(cert: "", key: credentials.key)
        )

      socket = finish_build(socket)
      assert_received {:unusable_credentials, {:cert, :empty}, 1}

      {:noreply, socket} = Socket.handle_info(:retry_credentials, socket)
      socket = finish_build(socket)
      assert_received {:unusable_credentials, {:cert, :undecodable}, 2}

      {:noreply, socket} = Socket.handle_info(:retry_credentials, socket)
      socket = finish_build(socket)
      refute_received {:unusable_credentials, _reason, _attempts}
      assert socket.assigns.credential_failures == 2
    end

    test "after a failed handshake, builds the credentials from what the client recovered", %{
      credentials: credentials
    } do
      rejected = TLSCredentials.generate()
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: rejected.cert, key: rejected.key}]})

      # The client resets the chip, after which it holds a certificate the
      # server takes.
      stub(ClientMock, :handle_unusable_credentials, fn _reason, _attempts ->
        ScriptedConfigurator.script([{:ssl, cert: credentials.cert, key: credentials.key}])
      end)

      {:ok, socket} =
        Socket.handle_disconnect(
          @unknown_ca,
          disconnected_socket(cert: rejected.cert, key: rejected.key)
        )

      socket = finish_build(socket)
      assert socket.assigns.config.ssl[:cert] == credentials.cert
      assert socket.channel_config.mint_opts[:transport_opts][:cert] == credentials.cert
    end

    test "counts a failed handshake once when what's built after it is refused", %{
      credentials: credentials
    } do
      report_unusable_credentials()
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: ""}]})

      {:ok, socket} =
        Socket.handle_disconnect(
          @unknown_ca,
          disconnected_socket(cert: credentials.cert, key: credentials.key)
        )

      socket = finish_build(socket)
      assert_received {:unusable_credentials, {:handshake_failed, {:tls_alert, _alert}}, 1}
      refute_received {:unusable_credentials, _reason, _attempts}
      assert socket.assigns.credential_failures == 1
      assert socket.assigns.credentials_timer

      {:noreply, socket} = Socket.handle_info(:retry_credentials, socket)
      _socket = finish_build(socket)
      assert_received {:unusable_credentials, {:cert, :empty}, 2}
    end

    test "leaves a build that's running to say when to dial", %{credentials: credentials} do
      test_pid = self()

      slow = fn config ->
        send(test_pid, {:building, self()})

        receive do
          :answer -> config
        end
      end

      start_supervised!({ScriptedConfigurator, [{:config, slow}]})

      {:ok, socket} =
        Socket.handle_disconnect(
          {:error, :closed},
          disconnected_socket(cert: "", key: credentials.key)
        )

      assert_receive {:building, _build}
      %{task: task} = socket.assigns.credentials_build

      # The close a device asked for before it slept, ending as it wakes.
      {:ok, socket} = Socket.handle_disconnect(@unknown_ca, socket)

      assert socket.assigns.credentials_build.task == task
      assert socket.assigns.credential_failures == 0
      refute_receive {:building, _build}, 100
    end

    test "drops the reply of a build that isn't running without logging it", %{
      credentials: credentials
    } do
      socket = disconnected_socket(cert: credentials.cert, key: credentials.key)
      stale = {make_ref(), %{config: socket.assigns.config, check: :ok, counted?: false}}

      log =
        capture_log(fn ->
          assert {:noreply, ^socket} = Socket.handle_info(stale, socket)
        end)

      refute log =~ "Unhandled"
    end

    test "reconnects with its own credentials for a config build/0 didn't build", %{
      credentials: credentials
    } do
      socket = disconnected_socket(cert: credentials.cert, key: credentials.key)
      socket = put_in(socket.assigns.config.build, nil)

      {:ok, socket} = Socket.handle_disconnect(@unknown_ca, socket)
      _socket = finish_build(socket)

      assert_receive {:__slipstream_command__, %OpenConnection{config: config}}
      assert config.mint_opts[:transport_opts][:cert] == credentials.cert
    end
  end

  describe "with a server that asks for the device's certificate" do
    test "never dials with an empty certificate, and connects once it's built", %{
      credentials: credentials
    } do
      port = tls_listener(credentials.server)

      # The chip doesn't answer at boot, nor the first time it's asked again.
      start_supervised!(
        {ScriptedConfigurator,
         [{:ssl, cert: ""}, {:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      report_unusable_credentials()

      start_socket(port, cert: "", key: credentials.key)

      assert_receive {:unusable_credentials, {:cert, :empty}, 1}
      assert_receive {:tls_handshake, result}, 5_000
      assert result == {:ok, credentials.cert}
      refute_received {:unusable_credentials, _reason, 2}
    end

    test "builds the credentials again after the server refuses them", %{credentials: credentials} do
      rejected = TLSCredentials.generate()
      port = tls_listener(credentials.server)

      start_supervised!(
        {ScriptedConfigurator, [{:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      start_socket(port, cert: rejected.cert, key: rejected.key)

      assert_receive {:tls_handshake, {:error, _reason}}, 5_000
      assert_receive {:tls_handshake, {:ok, peer_cert}}, 5_000
      assert peer_cert == credentials.cert
    end

    test "tells the client each time a handshake fails with credentials that pass the check", %{
      credentials: credentials
    } do
      port = tls_listener(credentials.server)
      report_unusable_credentials()

      # A certificate and key that look usable, from a CA the server doesn't
      # trust, as a chip that can no longer sign would look.
      rejected = TLSCredentials.generate()
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: rejected.cert, key: rejected.key}]})
      start_socket(port, cert: rejected.cert, key: rejected.key)

      assert_receive {:unusable_credentials, {:handshake_failed, alert}, 1}, 5_000
      # The server refused it, and the alert says so.
      assert {:tls_alert, {:unknown_ca, description}} = alert
      assert to_string(description) =~ "received SERVER ALERT"
      assert_receive {:unusable_credentials, {:handshake_failed, _alert}, 2}, 5_000
    end

    # :ssl takes a key given as a sign_fun from OTP 27. OTP 26 refuses it as an
    # option, which is counted too, but isn't what this test is for.
    @tag :sign_fun
    test "tells the client each time the key can't sign", %{credentials: credentials} do
      port = tls_listener(credentials.server)
      report_unusable_credentials()

      # A key held in a chip that has stopped answering.
      unanswered = %{
        algorithm: :ecdsa,
        sign_fun: fn _message, _digest, _opts -> raise "the chip didn't answer" end
      }

      start_supervised!({ScriptedConfigurator, [{:ssl, cert: credentials.cert, key: unanswered}]})
      start_socket(port, cert: credentials.cert, key: unanswered)

      assert_receive {:unusable_credentials, {:handshake_failed, alert}, 1}, 5_000
      assert {:tls_alert, {:handshake_failure, description}} = alert
      assert to_string(description) =~ "generated CLIENT ALERT"
      assert_receive {:unusable_credentials, {:handshake_failed, _alert}, 2}, 5_000
    end

    test "doesn't count the device refusing the server's certificate", %{
      credentials: credentials
    } do
      port = tls_listener(credentials.server)
      report_unusable_credentials()

      start_supervised!(
        {ScriptedConfigurator, [{:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      # It trusts another CA, as a device whose clock is behind refuses a
      # certificate that isn't valid yet. Its own credentials are fine.
      other = TLSCredentials.generate()

      start_socket(port,
        cert: credentials.cert,
        key: credentials.key,
        verify: :verify_peer,
        cacerts: other.server[:cacerts]
      )

      assert_receive {:tls_handshake, {:error, _reason}}, 5_000
      assert_receive {:tls_handshake, {:error, _reason}}, 5_000
      refute_received {:unusable_credentials, _reason, _attempts}
      refute_received {:configurator_build, _ssl}
    end

    test "starts counting again once the device connects", %{credentials: credentials} do
      # Joining the device channel asks the update manager what's downloading.
      start_supervised!(%{
        id: UpdateManager,
        start:
          {UpdateManager, :start_link,
           [
             {%FwupConfig{fwup_devpath: "/tmp/fwup_output", fwup_task: "upgrade"}, UpdaterMock},
             [name: UpdateManager]
           ]}
      })

      port = tls_listener(credentials.server, upgrade: true)
      report_unusable_credentials()
      test_pid = self()
      stub(ClientMock, :connected, fn -> send(test_pid, :connected) end)

      rejected = TLSCredentials.generate()

      start_supervised!(
        {ScriptedConfigurator, [{:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      start_socket(port, cert: rejected.cert, key: rejected.key)

      assert_receive {:unusable_credentials, {:handshake_failed, _alert}, 1}, 5_000
      assert_receive :connected, 5_000
      assert :sys.get_state(Socket).assigns.credential_failures == 0
    end

    test "won't dial with a config the configurator couldn't build, then uses all of the new one",
         %{credentials: credentials} do
      port = tls_listener(credentials.server)
      report_unusable_credentials()

      # Built as build/0 builds it, then pointed at this server with a header
      # of its own, which only a socket using the whole config would send.
      rebuilt = fn config ->
        %{
          config
          | socket:
              Keyword.merge(config.socket,
                url: URI.parse("wss://localhost:#{port}/socket/websocket"),
                headers: [{"x-rebuilt", "whole"}]
              ),
            ssl: @base_ssl ++ [cert: credentials.cert, key: credentials.key]
        }
      end

      start_supervised!({ScriptedConfigurator, [{:raise, "not yet"}, {:config, rebuilt}]})

      # The certificate it starts with looks usable, but the server won't take it.
      rejected = TLSCredentials.generate()

      start_socket(port, [cert: rejected.cert, key: rejected.key],
        build: %{configurator: ScriptedConfigurator, base_ssl: @base_ssl, failed: true}
      )

      assert_receive {:unusable_credentials, :configurator_failed, 1}
      assert_receive {:tls_handshake, result}, 5_000
      assert result == {:ok, credentials.cert}
      assert_receive {:upgrade_request, request}, 5_000
      assert request =~ "x-rebuilt: whole"
    end

    @tag :tmp_dir
    test "connects with the certificate and key in one file", %{
      credentials: credentials,
      tmp_dir: dir
    } do
      port = tls_listener(credentials.server)
      path = Path.join(dir, "device.pem")
      File.write!(path, TLSCredentials.pem(credentials))
      start_supervised!({ScriptedConfigurator, [{:error, :not_needed}]})

      start_socket(port, certfile: path)

      assert_receive {:tls_handshake, result}, 5_000
      assert result == {:ok, credentials.cert}
      refute_received {:configurator_build, _ssl}
    end
  end

  describe "while the credentials are built" do
    test "answers calls", %{credentials: credentials} do
      port = tls_listener(credentials.server)
      test_pid = self()

      # A chip that takes its time to answer.
      slow = fn config ->
        send(test_pid, {:building, self()})

        receive do
          :answer -> %{config | ssl: config.ssl ++ [cert: credentials.cert, key: credentials.key]}
        end
      end

      start_supervised!({ScriptedConfigurator, [{:config, slow}]})
      start_socket(port, cert: "", key: credentials.key)

      assert_receive {:building, build}
      assert GenServer.call(Socket, {:check_connection, :socket}, 500) == false
      refute NervesHubLink.connected?()

      send(build, :answer)
      assert_receive {:tls_handshake, result}, 5_000
      assert result == {:ok, credentials.cert}
    end

    test "lets the client's callback call NervesHubLink", %{credentials: credentials} do
      port = tls_listener(credentials.server)
      test_pid = self()

      stub(ClientMock, :handle_unusable_credentials, fn reason, attempts ->
        send(test_pid, {:unusable_credentials, reason, attempts, NervesHubLink.connected?()})
      end)

      start_supervised!(
        {ScriptedConfigurator,
         [{:ssl, cert: ""}, {:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      start_socket(port, cert: "", key: credentials.key)

      assert_receive {:unusable_credentials, {:cert, :empty}, 1, false}, 1_000
      assert_receive {:tls_handshake, {:ok, _cert}}, 5_000
    end

    test "stops one that takes too long, and tells the client", %{credentials: credentials} do
      port = tls_listener(credentials.server)
      report_unusable_credentials()
      test_pid = self()

      # A chip that never answers.
      hung = fn _config ->
        send(test_pid, {:building, self()})
        Process.sleep(:infinity)
      end

      start_supervised!(
        {ScriptedConfigurator,
         [{:config, hung}, {:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      start_socket(port, [cert: "", key: credentials.key],
        socket: [credentials_build_timeout: 100]
      )

      assert_receive {:building, build}
      assert_receive {:unusable_credentials, :build_timeout, 1}, 1_000
      refute Process.alive?(build)

      assert_receive {:tls_handshake, result}, 5_000
      assert result == {:ok, credentials.cert}
    end

    test "counts one that exits as an attempt that failed", %{credentials: credentials} do
      port = tls_listener(credentials.server)
      report_unusable_credentials()
      test_pid = self()

      hung = fn _config ->
        send(test_pid, {:building, self()})
        Process.sleep(:infinity)
      end

      start_supervised!(
        {ScriptedConfigurator,
         [{:config, hung}, {:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      start_socket(port, cert: "", key: credentials.key)

      assert_receive {:building, build}
      Process.exit(build, :kill)

      assert_receive {:unusable_credentials, :build_crashed, 1}, 1_000
      assert_receive {:tls_handshake, result}, 5_000
      assert result == {:ok, credentials.cert}
    end
  end

  defp config(ssl, url, overrides \\ []) do
    {socket_opts, overrides} = Keyword.pop(overrides, :socket, [])

    %Config{
      build: %{configurator: ScriptedConfigurator, base_ssl: @base_ssl, failed: false},
      connect_wait_for_network: false,
      data_path: System.tmp_dir!(),
      params: %{},
      rejoin_after: [1_000],
      remote_iex: false,
      socket: [url: url, reconnect_after_msec: [10]] ++ socket_opts,
      ssl: Keyword.merge(@base_ssl, ssl)
    }
    |> struct!(overrides)
  end

  # Forwards the client's handle_unusable_credentials/2 calls to the test, from
  # whichever process makes them.
  defp report_unusable_credentials() do
    test_pid = self()

    stub(ClientMock, :handle_unusable_credentials, fn reason, attempts ->
      send(test_pid, {:unusable_credentials, reason, attempts})
    end)
  end

  defp disconnected_socket(ssl) do
    config = config(ssl, @wss)

    %Slipstream.Socket{
      socket_pid: self(),
      channel_config: %Slipstream.Configuration{
        uri: @wss,
        headers: [],
        mint_opts: Socket.mint_opts(config)
      },
      assigns: %{
        config: config,
        asleep: false,
        credential_failures: 0,
        credentials_timer: nil,
        credentials_build: nil,
        credentials_report: nil
      }
    }
  end

  # Hands the socket what the task building its credentials sent back. The test
  # process stands in for the socket, so the reply comes here.
  defp finish_build(socket) do
    %{task: %Task{ref: ref}} = socket.assigns.credentials_build
    assert_receive {^ref, _built} = message, 1_000
    {:noreply, socket} = Socket.handle_info(message, socket)
    socket
  end

  defp start_socket(port, ssl, overrides \\ []) do
    config = config(ssl, URI.parse("wss://localhost:#{port}/socket/websocket"), overrides)

    start_supervised!(%{
      id: Socket,
      start: {Socket, :start_link, [config, [name: Socket]]}
    })
  end

  # Reports every handshake to the test: the certificate the device sent, or
  # why it failed. After one that succeeds, it reports the upgrade request too,
  # and with `upgrade: true` accepts it, so the socket connects.
  defp tls_listener(server_opts, listener_opts \\ []) do
    opts =
      server_opts ++
        [
          verify: :verify_peer,
          fail_if_no_peer_cert: true,
          versions: [:"tlsv1.2"],
          reuseaddr: true,
          active: false,
          mode: :binary
        ]

    {:ok, listener} = :ssl.listen(0, opts)
    {:ok, {_address, port}} = :ssl.sockname(listener)

    test_pid = self()
    upgrade? = Keyword.get(listener_opts, :upgrade, false)
    spawn_link(fn -> accept_loop(listener, {test_pid, upgrade?}, []) end)
    on_exit(fn -> :ssl.close(listener) end)

    port
  end

  defp accept_loop(listener, {test_pid, upgrade?} = report, open) do
    with {:ok, transport} <- :ssl.transport_accept(listener) do
      case :ssl.handshake(transport, 5_000) do
        {:ok, socket} ->
          send(test_pid, {:tls_handshake, :ssl.peercert(socket)})
          report_upgrade_request(socket, test_pid, upgrade?)
          accept_loop(listener, report, [socket | open])

        {:error, reason} ->
          send(test_pid, {:tls_handshake, {:error, reason}})
          accept_loop(listener, report, open)
      end
    end
  end

  defp report_upgrade_request(socket, test_pid, upgrade?) do
    with {:ok, request} <- :ssl.recv(socket, 0, 2_000) do
      send(test_pid, {:upgrade_request, request})
      if upgrade?, do: accept_upgrade(socket, request)
    end
  end

  defp accept_upgrade(socket, request) do
    [_, key] = Regex.run(~r/sec-websocket-key:\s*(\S+)/i, request)
    accept = Base.encode64(:crypto.hash(:sha, key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

    :ssl.send(socket, [
      "HTTP/1.1 101 Switching Protocols\r\n",
      "upgrade: websocket\r\nconnection: Upgrade\r\n",
      "sec-websocket-accept: #{accept}\r\n\r\n"
    ])
  end

  # Alarms are handled asynchronously, so a single read races with the socket.
  defp wait_until(fun, timeout \\ 500)
  defp wait_until(fun, timeout) when timeout <= 0, do: fun.()

  defp wait_until(fun, timeout) do
    if fun.() do
      true
    else
      Process.sleep(10)
      wait_until(fun, timeout - 10)
    end
  end
end
