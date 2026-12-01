# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.SocketMessagesTest do
  @moduledoc """
  Drives `NervesHubLink.Socket` as if this test were the NervesHub server.

  The socket connects over a real websocket to a server in this test, so what
  is covered here is the device's half of the protocol as it goes over the
  wire, and the routing of each message to its collaborator.

  Payloads are therefore what JSON carries: a map the device builds with atom
  keys is asserted on here with string keys and string values.
  """

  use ExUnit.Case, async: false
  use NervesHubLink.Support.SocketHarness

  import Mox

  alias NervesHubLink.ClientMock
  alias NervesHubLink.ClientStub
  alias NervesHubLink.Configurator.Config
  alias NervesHubLink.FwupConfig
  alias NervesHubLink.Message.UpdateInfo
  alias NervesHubLink.Socket
  alias NervesHubLink.UpdateManager
  alias NervesHubLink.UpdateManager.UpdaterMock

  @device_topic "device"
  @console_topic "console"
  @extensions_topic "extensions"

  @firmware_url "http://localhost:4000/firmware.fw"
  @uuid "8a8b902c-d1a9-58aa-6111-04ab57c2f2a8"
  @update_id "0b6a3c4e-6f4f-4a8e-9f3c-6d2b1a7e5c90"

  setup :set_mox_global
  setup :verify_on_exit!

  setup context do
    test_pid = self()

    stub_with(ClientMock, ClientStub)

    # Optional callbacks aren't covered by ClientStub
    stub(ClientMock, :connected, fn -> :ok end)
    stub(ClientMock, :reconnect_backoff, fn -> [1_000] end)
    stub(ClientMock, :firmware_validated?, fn -> true end)
    stub(ClientMock, :firmware_auto_revert_detected?, fn -> false end)

    stub(ClientMock, :identify, fn ->
      send(test_pid, :identified)
      :ok
    end)

    stub(ClientMock, :handle_error, fn reason ->
      send(test_pid, {:handle_error, reason})
      :ok
    end)

    stub(ClientMock, :archive_available, fn info ->
      send(test_pid, {:archive_available, info})
      :ignore
    end)

    data_path = Path.join(System.tmp_dir!(), "socket_test_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(data_path) end)

    start_collaborators(data_path)

    socket = start_socket(data_path, Map.get(context, :socket_config, []))

    await_connected(socket)

    {:ok, socket: socket, data_path: data_path}
  end

  describe "update mode" do
    setup :join_device_topic

    test "the mode NervesHub reports is what update_mode/1 answers", %{socket: socket} do
      assert Socket.update_mode(socket) == nil
      refute Socket.managed_updates_allowed?(socket)

      server_push(@device_topic, "update_mode", %{
        "mode" => "device_managed",
        "managed_updates_allowed" => true
      })

      assert_eventually(Socket.update_mode(socket) == :device_managed)
      assert Socket.managed_updates_allowed?(socket)
    end

    test "a mode this version does not know is ignored rather than stored", %{socket: socket} do
      server_push(@device_topic, "update_mode", %{
        "mode" => "whenever",
        "managed_updates_allowed" => false
      })

      # A future NervesHub adding a mode must not leave an old device holding a
      # value it cannot reason about.
      assert Socket.update_mode(socket) == nil
    end

    test "setting the mode is answered by NervesHub's report of it", %{socket: socket} do
      task = Task.async(fn -> Socket.set_update_mode(socket, :device_managed) end)

      assert_push(@device_topic, "set_update_mode", %{"mode" => "device_managed"})

      server_push(@device_topic, "update_mode", %{
        "mode" => "device_managed",
        "managed_updates_allowed" => true
      })

      assert Task.await(task) == :ok
      assert Socket.update_mode(socket) == :device_managed
    end

    test "a refused change reports why, and the mode NervesHub still has", %{socket: socket} do
      task = Task.async(fn -> Socket.set_update_mode(socket, :device_managed) end)

      assert_push(@device_topic, "set_update_mode", %{"mode" => "device_managed"})

      server_push(@device_topic, "update_mode", %{
        "mode" => "automatic",
        "managed_updates_allowed" => false,
        "error" => "not_permitted"
      })

      assert Task.await(task) == {:error, :not_permitted}
      assert Socket.update_mode(socket) == :automatic
    end
  end

  describe "device initiated updates" do
    setup :join_device_topic

    test "check_for_update reports what NervesHub has waiting", %{socket: socket} do
      task = Task.async(fn -> Socket.check_for_update(socket) end)

      assert_push(@device_topic, "check_update", %{})

      server_push(@device_topic, "update_available", %{
        "available" => true,
        "firmware_meta" => %{"version" => "1.2.0"}
      })

      assert {:ok, %{available?: true, firmware_meta: %{"version" => "1.2.0"}}} = Task.await(task)
    end

    test "check_for_update reports nothing waiting", %{socket: socket} do
      task = Task.async(fn -> Socket.check_for_update(socket) end)

      assert_push(@device_topic, "check_update", %{})

      server_push(@device_topic, "update_available", %{
        "available" => false,
        "firmware_meta" => nil
      })

      assert {:ok, %{available?: false, firmware_meta: nil}} = Task.await(task)
    end

    test "start_update is answered by the update message itself", %{socket: socket} do
      test_pid = self()

      expect(UpdaterMock, :start_update, fn update_info, _fwup_config, _keys ->
        send(test_pid, {:start_update, update_info})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      task = Task.async(fn -> Socket.start_update(socket) end)

      assert_push(@device_topic, "request_update", %{})

      # NervesHub answers a request with the same "update" message a deployment
      # group sends, so nothing new applies the firmware.
      server_push(@device_topic, "update", update_payload())

      assert Task.await(task) == :ok
      assert_receive {:start_update, %UpdateInfo{}}

      assert_push(@device_topic, "status_update", %{"status" => "received"})
    end

    test "a refused request reports how long to wait", %{socket: socket} do
      task = Task.async(fn -> Socket.start_update(socket) end)

      assert_push(@device_topic, "request_update", %{})

      server_push(@device_topic, "update_rejected", %{"reason" => "busy", "delay_for" => 5})

      assert Task.await(task) == {:error, {:busy, 5}}
    end

    test "a request refused for a reason this version does not know still resolves", %{
      socket: socket
    } do
      task = Task.async(fn -> Socket.start_update(socket) end)

      assert_push(@device_topic, "request_update", %{})

      server_push(@device_topic, "update_rejected", %{"reason" => "some_future_reason"})

      # The caller must never be left parked on a reason we cannot name.
      assert Task.await(task) == {:error, :error}
    end

    test "start_update is refused locally while an update is already running", %{socket: socket} do
      expect(UpdaterMock, :start_update, fn _update_info, _fwup_config, _keys ->
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      server_push(@device_topic, "update", update_payload())

      # The update is applied before this is pushed, so asserting it is also how
      # the test knows UpdateManager has been told.
      assert_push(@device_topic, "status_update", %{"status" => "received"})
      assert UpdateManager.status() == :updating

      # Asking for another firmware URL would only waste a deployment slot.
      assert Socket.start_update(socket) == {:error, :updating}
    end
  end

  describe "device messages" do
    test "an update message starts an update with the configured firmware keys" do
      test_pid = self()

      expect(UpdaterMock, :start_update, fn update_info, _fwup_config, fwup_public_keys ->
        send(test_pid, {:start_update, update_info, fwup_public_keys})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      server_push(@device_topic, "update", update_payload())

      assert_receive {:start_update, %UpdateInfo{} = update_info, ["configured fwup key"]}
      assert URI.to_string(update_info.firmware_url) == @firmware_url
      assert update_info.firmware_meta.uuid == @uuid

      # a server too old to describe the firmware file itself
      assert update_info.size == nil
      assert update_info.checksum == nil
      assert update_info.partials_checksums == []
      assert update_info.update_id == nil
    end

    test "an update message carries the update's ID", _context do
      test_pid = self()

      expect(UpdaterMock, :start_update, fn update_info, _fwup_config, _fwup_public_keys ->
        send(test_pid, {:start_update, update_info})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      server_push(@device_topic, "update", Map.put(update_payload(), "update_id", @update_id))

      assert_receive {:start_update, %UpdateInfo{update_id: @update_id}}
    end

    test "an update message carries the size and checksums of the firmware file",
         _context do
      test_pid = self()

      expect(UpdaterMock, :start_update, fn update_info, _fwup_config, _fwup_public_keys ->
        send(test_pid, {:start_update, update_info})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      payload =
        update_payload()
        |> Map.put("size", 2_097_152)
        |> Map.put("checksum", String.duplicate("A", 64))
        |> Map.put("partials_checksums", [String.duplicate("B", 64), String.duplicate("C", 64)])

      server_push(@device_topic, "update", payload)

      assert_receive {:start_update, %UpdateInfo{} = update_info}
      assert update_info.size == 2_097_152
      assert update_info.checksum == String.duplicate("A", 64)

      assert update_info.partials_checksums == [
               String.duplicate("B", 64),
               String.duplicate("C", 64)
             ]
    end

    test "an update message that can not be parsed is ignored", %{socket: socket} do
      # UpdaterMock has no expectation, so starting an update would fail the test
      server_push(@device_topic, "update", %{"firmware_url" => @firmware_url})

      assert Process.alive?(socket)
      refute_receive {:start_update, _, _}, 100
    end

    test "an archive message hands the parsed archive to the client" do
      server_push(@device_topic, "archive", %{
        "url" => "http://localhost:4000/archive.fw",
        "uuid" => @uuid,
        "version" => "1.0.0"
      })

      assert_receive {:archive_available, archive_info}
      assert archive_info.uuid == @uuid
      assert archive_info.url == "http://localhost:4000/archive.fw"
    end

    test "an identify message calls the client" do
      server_push(@device_topic, "identify", %{})

      assert_receive :identified
    end

    @tag socket_config: [params: %{"fwup_public_keys" => "on_connect"}]
    test "firmware public keys sent by the server are used for the next update" do
      test_pid = self()

      expect(UpdaterMock, :start_update, fn _update_info, _fwup_config, fwup_public_keys ->
        send(test_pid, {:start_update, fwup_public_keys})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      server_push(@device_topic, "fwup_public_keys", %{"keys" => ["key from the server"]})
      server_push(@device_topic, "update", update_payload())

      assert_receive {:start_update, ["key from the server"]}
    end

    @tag socket_config: [params: %{"archive_public_keys" => "on_connect"}]
    test "archive public keys sent by the server replace the configured ones", %{socket: socket} do
      server_push(@device_topic, "archive_public_keys", %{"keys" => ["archive key from server"]})

      assert_eventually(
        :sys.get_state(socket).config.archive_public_keys == [
          "archive key from server"
        ]
      )
    end

    @tag socket_config: [params: %{"fwup_public_keys" => "on_connect"}]
    test "an empty key list from the server does not clear the configured firmware keys", %{
      socket: socket
    } do
      # NervesHub supplies the firmware as well as the keys that verify it, so a
      # server that sends no keys must not be able to disable signature checking.
      server_push(@device_topic, "fwup_public_keys", %{"keys" => []})
      assert_handled_in_order()

      assert :sys.get_state(socket).config.fwup_public_keys == ["configured fwup key"]
    end

    @tag socket_config: [params: %{"archive_public_keys" => "on_connect"}]
    test "an empty key list from the server does not clear the configured archive keys", %{
      socket: socket
    } do
      server_push(@device_topic, "archive_public_keys", %{"keys" => []})
      assert_handled_in_order()

      assert :sys.get_state(socket).config.archive_public_keys == [
               "configured archive key"
             ]
    end

    @tag socket_config: [params: %{"fwup_public_keys" => "on_connect"}]
    test "keys from the server that are not binaries are discarded", %{socket: socket} do
      server_push(@device_topic, "fwup_public_keys", %{"keys" => [nil, 42]})

      assert NervesHubLink.socket_connected?(socket)

      assert :sys.get_state(socket).config.fwup_public_keys == ["configured fwup key"]
    end

    # NervesHub only sends keys a device asks for on join. Keys it didn't ask
    # for didn't come from NervesHub, so they must not replace configured ones.
    test "firmware public keys the device did not request are ignored" do
      test_pid = self()

      expect(UpdaterMock, :start_update, fn _update_info, _fwup_config, fwup_public_keys ->
        send(test_pid, {:start_update, fwup_public_keys})
        {:ok, spawn(fn -> Process.sleep(:infinity) end)}
      end)

      server_push(@device_topic, "fwup_public_keys", %{"keys" => ["unrequested key"]})
      server_push(@device_topic, "update", update_payload())

      assert_receive {:start_update, ["configured fwup key"]}
    end

    test "archive public keys the device did not request are ignored", %{socket: socket} do
      server_push(@device_topic, "archive_public_keys", %{"keys" => ["unrequested key"]})

      assert_handled_in_order()

      assert :sys.get_state(socket).config.archive_public_keys == ["configured archive key"]
    end

    test "an extensions:get message asks to join the extensions topic" do
      server_push(@device_topic, "extensions:get", %{})

      assert_join("extensions", available_extensions, :error)

      assert is_map(available_extensions)
      assert Map.has_key?(available_extensions, "health")
    end

    test "only the extensions the platform advertised are offered" do
      # The platform names what it has and at which versions, so this device
      # never declares a version nothing can serve, and never declares an
      # extension an operator switched off.
      server_push(@device_topic, "extensions:get", %{
        "extensions" => %{"health" => ["0.0.1"]}
      })

      assert_join("extensions", offered, :error)

      assert offered == %{"health" => "0.0.1"}
    end

    test "an extension the platform has at another version is not offered" do
      server_push(@device_topic, "extensions:get", %{
        "extensions" => %{"health" => ["9.0.0"], "geo" => ["0.0.1"]}
      })

      assert_join("extensions", offered, :error)

      assert offered == %{"geo" => "0.0.1"}
    end

    test "a join reply that doesn't name extensions doesn't take the socket down", %{
      socket: socket
    } do
      server_push(@device_topic, "extensions:get", %{})

      # An `:ok` reply carries `%{}`, which is not the list of extension names
      # the attach path is expecting
      assert_join("extensions", _available_extensions, :ok)

      assert NervesHubLink.socket_connected?(socket)
      assert Process.alive?(socket)
    end

    test "an unknown message is ignored", %{socket: socket} do
      server_push(@device_topic, "who_knows", %{})
      assert_handled_in_order()

      assert NervesHubLink.socket_connected?(socket)
      assert Process.alive?(socket)
    end
  end

  describe "reporting update status" do
    setup :join_device_topic

    test "download progress is pushed as fwup_progress", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:downloading, 42})

      assert_push(@device_topic, "fwup_progress", %{"stage" => "downloading", "value" => 42})
    end

    test "update progress is pushed as fwup_progress", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:updating, 99})

      assert_push(@device_topic, "fwup_progress", %{"stage" => "updating", "value" => 99})
    end

    test "a received update is pushed as a status update", %{socket: socket} do
      NervesHubLink.send_update_status(socket, :received)

      assert_push(@device_topic, "status_update", %{"status" => "received"})
    end

    test "a started download reports the network interface", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:started, "eth0"})

      assert_push(@device_topic, "status_update", %{
        "status" => "started",
        "downloader_network_interface" => "eth0"
      })
    end

    test "a completed update also sends a final 100% progress message", %{socket: socket} do
      NervesHubLink.send_update_status(socket, :completed)

      # Older versions of NervesHub rely on this final progress message
      assert_push(@device_topic, "fwup_progress", %{"stage" => "updating", "value" => 100})
      assert_push(@device_topic, "status_update", %{"status" => "completed"})
    end

    # Every push advances the connection's ref counter, which is part of the
    # socket's state, so a report that sends two messages has to carry the
    # socket from the first push into the second. Sent from the same state
    # both would go out under one ref, and a ref is how NervesHub tells which
    # message a reply answers. The same state carries the disconnect handling
    # for a push whose write closed the connection.
    test "the two messages a completed update sends carry their own refs", %{socket: socket} do
      NervesHubLink.send_update_status(socket, :completed)

      progress = assert_push(@device_topic, "fwup_progress", %{"value" => 100})
      status = assert_push(@device_topic, "status_update", %{"status" => "completed"})

      assert progress.ref != status.ref
    end

    test "an ignored update reports the reason", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:ignored, "on battery"})

      assert_push(@device_topic, "status_update", %{
        "status" => "ignored",
        "reason" => "on battery"
      })
    end

    test "a rescheduled update reports the delay", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:reschedule, 15})

      assert_push(@device_topic, "status_update", %{"status" => "rescheduled", "delay_for" => 15})
    end

    test "a rescheduled update reports the delay and reason", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:reschedule, 15, "busy"})

      assert_push(@device_topic, "status_update", %{
        "status" => "rescheduled",
        "delay_for" => 15,
        "reason" => "busy"
      })
    end

    test "a failed update reports the reason", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:failed, "FWUP error : bad signature"})

      assert_push(@device_topic, "status_update", %{
        "status" => "failed",
        "reason" => "FWUP error : bad signature"
      })
    end

    test "with no update in progress, a report names none", %{socket: socket} do
      NervesHubLink.send_update_status(socket, {:downloading, 42})
      NervesHubLink.send_update_status(socket, {:failed, "Unexpected error"})

      assert_push(@device_topic, "fwup_progress", progress)
      assert_push(@device_topic, "status_update", status)

      refute Map.has_key?(progress, "update_id")
      refute Map.has_key?(status, "update_id")
    end

    for {status, event, expected} <- [
          {{:downloading, 42}, "fwup_progress", %{"stage" => "downloading", "value" => 42}},
          {{:updating, 99}, "fwup_progress", %{"stage" => "updating", "value" => 99}},
          {:received, "status_update", %{"status" => "received"}},
          {{:started, "eth0"}, "status_update",
           %{"status" => "started", "downloader_network_interface" => "eth0"}},
          {{:ignored, "on battery"}, "status_update",
           %{"status" => "ignored", "reason" => "on battery"}},
          {{:reschedule, 15}, "status_update", %{"status" => "rescheduled", "delay_for" => 15}},
          {{:reschedule, 15, "busy"}, "status_update",
           %{"status" => "rescheduled", "delay_for" => 15, "reason" => "busy"}},
          {{:failed, "FWUP error : bad signature"}, "status_update",
           %{"status" => "failed", "reason" => "FWUP error : bad signature"}}
        ] do
      test "#{inspect(status)} names the update it's about", %{socket: socket} do
        Socket.send_update_status(socket, unquote(Macro.escape(status)), @update_id)

        assert_push(@device_topic, unquote(event), payload)
        assert payload == Map.put(unquote(Macro.escape(expected)), "update_id", @update_id)
      end
    end

    test "a completed update names it in both of its messages", %{socket: socket} do
      Socket.send_update_status(socket, :completed, @update_id)

      assert_push(@device_topic, "fwup_progress", %{
        "stage" => "updating",
        "value" => 100,
        "update_id" => @update_id
      })

      assert_push(@device_topic, "status_update", %{
        "status" => "completed",
        "update_id" => @update_id
      })
    end

    test "a report about an update NervesHub sent no ID with names none", %{socket: socket} do
      Socket.send_update_status(socket, {:ignored, ""}, nil)

      assert_push(@device_topic, "status_update", payload)
      assert payload == %{"status" => "ignored", "reason" => ""}
    end
  end

  describe "reporting on an update NervesHub named" do
    setup :join_device_topic

    test "reports name the update from the moment it arrives" do
      expect_update_started()

      server_push(@device_topic, "update", Map.put(update_payload(), "update_id", @update_id))

      assert_push(@device_topic, "status_update", %{
        "status" => "received",
        "update_id" => @update_id
      })
    end

    test "reports that don't name an update are about the one in progress", %{socket: socket} do
      take_named_update()

      # The downloader and the updater report without saying which update.
      NervesHubLink.send_update_status(socket, {:started, "eth0"})
      NervesHubLink.send_update_status(socket, {:downloading, 10})

      assert_push(@device_topic, "status_update", %{
        "status" => "started",
        "update_id" => @update_id
      })

      assert_push(@device_topic, "fwup_progress", %{
        "stage" => "downloading",
        "value" => 10,
        "update_id" => @update_id
      })
    end

    test "an update NervesHub sent no ID with is reported without one", %{socket: socket} do
      expect_update_started()

      server_push(@device_topic, "update", update_payload())
      assert_push(@device_topic, "status_update", received)

      NervesHubLink.send_update_status(socket, {:downloading, 10})
      assert_push(@device_topic, "fwup_progress", progress)

      refute Map.has_key?(received, "update_id")
      refute Map.has_key?(progress, "update_id")
    end
  end

  describe "joining while working on an update" do
    setup :join_device_topic

    test "a join during a download names the update", %{socket: socket} do
      take_named_update()

      params = reconnect_and_assert_join(socket)

      assert params["current_update_id"] == @update_id
      assert params["currently_downloading_uuid"] == @uuid
    end

    test "a join after the install, while the reboot waits, still names the update",
         %{socket: socket} do
      test_pid = self()

      # A client that puts the reboot off, as one showing a prompt would.
      stub(ClientMock, :reboot, fn ->
        send(test_pid, :reboot_requested)
        :ok
      end)

      updater_pid = take_named_update()
      send(Process.whereis(UpdateManager), {:EXIT, updater_pid, {:shutdown, :update_complete}})

      assert_push(@device_topic, "fwup_progress", %{"value" => 100, "update_id" => @update_id})

      assert_push(@device_topic, "status_update", %{
        "status" => "completed",
        "update_id" => @update_id
      })

      assert_receive :reboot_requested

      params = reconnect_and_assert_join(socket)

      # NervesHub keeps the update going until the device joins on the new
      # firmware, and would otherwise abandon it here.
      assert params["current_update_id"] == @update_id
      assert params["currently_downloading_uuid"] == nil
    end

    test "a join after the update fails names none", %{socket: socket} do
      updater_pid = take_named_update()
      assert reconnect_and_assert_join(socket)["current_update_id"] == @update_id

      send(
        Process.whereis(UpdateManager),
        {:EXIT, updater_pid, {:shutdown, {:download_error, :max_disconnects_reached}}}
      )

      assert_push(@device_topic, "status_update", %{
        "status" => "failed",
        "update_id" => @update_id
      })

      params = reconnect_and_assert_join(socket)

      refute Map.has_key?(params, "current_update_id")
      assert params["currently_downloading_uuid"] == nil
    end

    # The rejoin goes out after a backoff, so what it has to name is what is
    # true then, not what was true when the channel closed.
    test "a rejoin after the channel closes names the update taken since the last join",
         %{socket: socket} do
      join_ref = :sys.get_state(socket).connection.joins[@device_topic].ref

      take_named_update()

      # The setup's join named no update. Rejoining with its params would have
      # NervesHub abandon this one.
      server_push(@device_topic, "phx_error", %{}, ref: join_ref, join_ref: join_ref)

      assert_receive {:handle_error, {:error, %{}}}

      assert_join(@device_topic, params, :ok)
      await_joined(socket, :device)

      assert params["current_update_id"] == @update_id
      assert params["currently_downloading_uuid"] == @uuid
    end
  end

  describe "running support scripts" do
    setup :join_device_topic

    test "the script output and return value are sent back" do
      server_push(@device_topic, "scripts/run", %{
        "ref" => "script-1",
        "text" => ~s|IO.puts("working"); 6 * 7|,
        "timeout" => 5_000
      })

      assert_push(@device_topic, "scripts/run", %{
        "ref" => "script-1",
        "result" => "completed",
        "output" => output,
        "return" => "42"
      })

      assert output =~ "working"
    end

    test "a script that runs too long is killed and reported" do
      server_push(@device_topic, "scripts/run", %{
        "ref" => "script-2",
        "text" => "Process.sleep(:infinity)",
        "timeout" => 50
      })

      assert_push(@device_topic, "scripts/run", %{
        "ref" => "script-2",
        "result" => "error",
        "reason" => "timeout"
      })
    end

    test "a script that raises reports the error in its output" do
      server_push(@device_topic, "scripts/run", %{
        "ref" => "script-3",
        "text" => ~s|raise "boom"|,
        "timeout" => 5_000
      })

      assert_push(@device_topic, "scripts/run", %{"ref" => "script-3", "output" => output})

      assert output =~ "boom"
    end
  end

  describe "the console when remote IEx is off" do
    setup :join_device_topic

    # `remote_iex: false` keeps the device from joining the console topic, but
    # that only stops a NervesHub that waits to be joined. Whatever answers the
    # socket can send console messages regardless, and acting on them starts a
    # shell and writes files under the data path.
    test "a console message does not start a shell", %{socket: socket} do
      server_push(@console_topic, "dn", %{"data" => "ls\r"})

      assert_handled_in_order()

      assert :sys.get_state(socket).iex_pid == nil
      assert NervesHubLink.socket_connected?(socket)
    end
  end

  describe "the console when remote IEx is unset" do
    @describetag socket_config: [remote_iex: nil]

    setup :join_device_topic

    # The config is built straight from application environment with no type
    # check, so an unset value arrives here as `nil` rather than `false`. It
    # has to count as off, the way the check that decides whether to join the
    # console topic counts it, or the opt-out holds against a well-behaved
    # NervesHub only.
    test "a console message does not start a shell", %{socket: socket} do
      server_push(@console_topic, "dn", %{"data" => "ls\r"})

      assert_handled_in_order()

      assert :sys.get_state(socket).iex_pid == nil
      assert NervesHubLink.socket_connected?(socket)
    end
  end

  describe "receiving a file over the console" do
    @describetag socket_config: [remote_iex: true]

    test "the file is written to the data path", %{data_path: data_path} do
      filename = "notes.txt"

      server_push(@console_topic, "file-data/start", %{"filename" => filename})
      server_push(@console_topic, "file-data", file_chunk(filename, "hello "))
      server_push(@console_topic, "file-data", file_chunk(filename, "world"))
      server_push(@console_topic, "file-data/stop", %{"filename" => filename})

      assert_eventually(File.read(Path.join(data_path, filename)) == {:ok, "hello world"})
    end

    # `Path.join/2` drops a leading separator, so an absolute name lands under
    # the data path harmlessly. A `..` segment walks out of it, and the handler
    # deletes the path before writing it.
    test "a filename that is not a plain name is refused", %{data_path: data_path} do
      File.mkdir_p!(data_path)

      outside = Path.join(Path.dirname(data_path), "outside.txt")
      File.write!(outside, "keep me")
      on_exit(fn -> File.rm_rf!(outside) end)

      for filename <- ["../outside.txt", "nested/notes.txt", "..", ".", ""] do
        server_push(@console_topic, "file-data/start", %{"filename" => filename})
        server_push(@console_topic, "file-data", file_chunk(filename, "clobbered"))
      end

      server_push(@console_topic, "file-data/start", %{})

      assert_handled_in_order()

      assert File.read!(outside) == "keep me"
      assert File.dir?(data_path)
      refute File.exists?(Path.join(data_path, "nested"))
    end

    test "a console message starts a console session", %{socket: socket} do
      refute NervesHubLink.console_active?(socket)

      server_push(@console_topic, "file-data/start", %{"filename" => "notes.txt"})

      assert_eventually(NervesHubLink.console_active?(socket))
    end
  end

  describe "saying how a file from the console is going" do
    @describetag socket_config: [remote_iex: true]

    setup :join_console_topic

    test "says how saving it goes when NervesHub asks", %{data_path: data_path} do
      filename = "notes.txt"

      server_push(@console_topic, "file-data/start", %{"filename" => filename, "ack" => true})
      server_push(@console_topic, "file-data", file_chunk(filename, "hello ", 0))

      assert_push(@console_topic, "file-data/ack", %{
        "filename" => ^filename,
        "chunk" => 0,
        "bytes" => 6
      })

      server_push(@console_topic, "file-data", file_chunk(filename, "world", 1))

      assert_push(@console_topic, "file-data/ack", %{
        "filename" => ^filename,
        "chunk" => 1,
        "bytes" => 11
      })

      server_push(@console_topic, "file-data/stop", %{"filename" => filename})
      assert_push(@console_topic, "file-data/saved", %{"filename" => ^filename, "bytes" => 11})

      assert File.read!(Path.join(data_path, filename)) == "hello world"
    end

    test "says nothing when NervesHub doesn't ask", %{socket: socket} do
      filename = "notes.txt"

      server_push(@console_topic, "file-data/start", %{"filename" => filename})
      server_push(@console_topic, "file-data", file_chunk(filename, "hello"))
      server_push(@console_topic, "file-data/stop", %{"filename" => filename})

      assert NervesHubLink.socket_connected?(socket)

      refute_push(@console_topic, "file-data/ack")
      refute_push(@console_topic, "file-data/saved")
    end

    test "reports a chunk that isn't Base64, and saves nothing after it", %{
      socket: socket,
      data_path: data_path
    } do
      filename = "notes.txt"

      server_push(@console_topic, "file-data/start", %{"filename" => filename, "ack" => true})

      server_push(@console_topic, "file-data", %{
        "filename" => filename,
        "chunk" => 0,
        "data" => "not base64!"
      })

      assert_push(@console_topic, "file-data/error", %{
        "filename" => ^filename,
        "reason" => "a chunk wasn't valid Base64"
      })

      server_push(@console_topic, "file-data", file_chunk(filename, "hello", 1))
      server_push(@console_topic, "file-data/stop", %{"filename" => filename})

      assert NervesHubLink.socket_connected?(socket)

      refute_push(@console_topic, "file-data/ack")
      refute_push(@console_topic, "file-data/saved")
      assert File.read!(Path.join(data_path, filename)) == ""
    end

    test "keeps reporting on its file when a chunk for another arrives", %{data_path: data_path} do
      server_push(@console_topic, "file-data/start", %{"filename" => "a.txt", "ack" => true})
      server_push(@console_topic, "file-data", file_chunk("b.txt", "stray", 0))
      server_push(@console_topic, "file-data", file_chunk("a.txt", "hello", 0))

      assert_push(@console_topic, "file-data/ack", %{
        "filename" => "a.txt",
        "chunk" => 0,
        "bytes" => 5
      })

      server_push(@console_topic, "file-data/stop", %{"filename" => "b.txt"})
      server_push(@console_topic, "file-data/stop", %{"filename" => "a.txt"})
      assert_push(@console_topic, "file-data/saved", %{"filename" => "a.txt", "bytes" => 5})

      assert File.read!(Path.join(data_path, "a.txt")) == "hello"
      assert File.read!(Path.join(data_path, "b.txt")) == "stray"
    end

    # A name that is not a plain one is refused before anything is written, and
    # that is a failure to save like any other - NervesHub is told, rather than
    # left waiting for an acknowledgement that never comes.
    test "reports a filename it refuses", %{socket: socket, data_path: data_path} do
      filename = "../escape.txt"

      server_push(@console_topic, "file-data/start", %{"filename" => filename, "ack" => true})

      assert_push(@console_topic, "file-data/error", %{
        "filename" => ^filename,
        "reason" => reason
      })

      assert reason =~ "plain name"

      server_push(@console_topic, "file-data", file_chunk(filename, "hello", 0))

      assert NervesHubLink.socket_connected?(socket)

      refute_push(@console_topic, "file-data/ack")
      refute File.exists?(Path.join(Path.dirname(data_path), "escape.txt"))
    end

    # The data path is read-only here, so the file cannot be created in it. A
    # plain filename is used, since a name with a path in it is refused before
    # the filesystem is touched at all. Taking the write permission away gives
    # the same `:eacces` on every OS and OTP version, where making the data
    # path a file gives `:eexist` on one and `:enotdir` on another.
    test "reports a file it can't write, once, and keeps the console", %{
      socket: socket,
      data_path: data_path
    } do
      File.mkdir_p!(data_path)
      File.chmod!(data_path, 0o500)
      on_exit(fn -> File.chmod(data_path, 0o700) end)

      filename = "notes.txt"

      server_push(@console_topic, "file-data/start", %{"filename" => filename, "ack" => true})

      assert_push(@console_topic, "file-data/error", %{
        "filename" => ^filename,
        "reason" => reason
      })

      assert reason == "permission denied"

      server_push(@console_topic, "file-data", file_chunk(filename, "hello", 0))
      server_push(@console_topic, "file-data/stop", %{"filename" => filename})

      assert NervesHubLink.socket_connected?(socket)

      refute_push(@console_topic, "file-data/ack")
      refute_push(@console_topic, "file-data/saved")
      refute_push(@console_topic, "file-data/error")
    end
  end

  describe "sending a file to the console" do
    @describetag socket_config: [remote_iex: true]

    setup :join_console_topic

    test "the file is uploaded in chunks", %{socket: socket} do
      path = Path.join(System.tmp_dir!(), "upload_#{System.unique_integer([:positive])}.txt")
      File.write!(path, "hello from the device")
      on_exit(fn -> File.rm(path) end)

      filename = Path.basename(path)

      assert NervesHubLink.send_file(socket, path) == :ok

      assert_push(@console_topic, "file-data/start", %{"filename" => ^filename})

      assert_push(@console_topic, "file-data", %{
        "filename" => ^filename,
        "chunk" => 0,
        "data" => data
      })

      assert_push(@console_topic, "file-data/stop", %{"filename" => ^filename})

      assert Base.decode64!(data) == "hello from the device"
    end

    # The upload is the whole of that process's work, so one left idle once it
    # is done would leak a process per file an operator sent, for the life of
    # the firmware.
    test "the uploader stops once it has finished", %{socket: socket} do
      path = Path.join(System.tmp_dir!(), "upload_#{System.unique_integer([:positive])}.txt")
      File.write!(path, "hello from the device")
      on_exit(fn -> File.rm(path) end)

      filename = Path.basename(path)

      assert NervesHubLink.send_file(socket, path) == :ok

      uploader = :sys.get_state(socket).uploader_pid
      assert is_pid(uploader)

      assert_push(@console_topic, "file-data/start", %{"filename" => ^filename})
      assert_push(@console_topic, "file-data", %{"filename" => ^filename})
      assert_push(@console_topic, "file-data/stop", %{"filename" => ^filename})

      assert_eventually(not Process.alive?(uploader))
      assert_eventually(:sys.get_state(socket).uploader_pid == nil)
      assert Process.alive?(socket)
    end

    # A crashed uploader has to be noticed as one, or `uploader_pid` is left
    # pointing at a dead process.
    test "an uploader that crashes is noticed and forgotten", %{socket: socket} do
      path = Path.join(System.tmp_dir!(), "upload_#{System.unique_integer([:positive])}.txt")
      File.write!(path, "hello from the device")
      on_exit(fn -> File.rm(path) end)

      assert NervesHubLink.send_file(socket, path) == :ok

      uploader = :sys.get_state(socket).uploader_pid
      assert is_pid(uploader)

      Process.exit(uploader, :boom)

      assert_eventually(:sys.get_state(socket).uploader_pid == nil)
      assert Process.alive?(socket)
      assert NervesHubLink.socket_connected?(socket)
    end

    test "a file that is too large is rejected", %{socket: socket} do
      path = Path.join(System.tmp_dir!(), "too_big_#{System.unique_integer([:positive])}")
      # Sparse file, so this doesn't actually write 10MB
      {:ok, fd} = :file.open(path, [:write, :raw])
      :ok = :file.pwrite(fd, 10_485_760, <<0>>)
      :ok = :file.close(fd)
      on_exit(fn -> File.rm(path) end)

      assert NervesHubLink.send_file(socket, path) == {:error, :too_large}
    end

    test "a missing file is reported", %{socket: socket} do
      assert NervesHubLink.send_file(socket, "/definitely/not/a/file") == {:error, :enoent}
    end
  end

  describe "connection status" do
    test "the socket reports being connected before any topic is joined", %{socket: socket} do
      assert NervesHubLink.socket_connected?(socket)

      refute NervesHubLink.connected?(socket)
      refute NervesHubLink.console_connected?(socket)
      refute NervesHubLink.extensions_connected?(socket)
    end

    test "the device topic is reported as joined once it joins", %{socket: socket} = context do
      :ok = join_device_topic(context)

      assert NervesHubLink.connected?(socket)
      assert NervesHubLink.socket_connected?(socket)
    end

    test "no console session is active until the console is used", %{socket: socket} do
      refute NervesHubLink.console_active?(socket)
    end
  end

  describe "a reboot request" do
    setup :join_device_topic

    test "tells NervesHub and reboots through the client" do
      test_pid = self()

      stub(ClientMock, :reboot, fn ->
        send(test_pid, :reboot)
        :ok
      end)

      server_push(@device_topic, "reboot", %{})

      assert_push(@device_topic, "rebooting", %{})
      assert_receive :reboot
    end
  end

  describe "joining topics" do
    @describetag socket_config: [
                   remote_iex: true,
                   params: %{
                     "console_version" => "2.0.0",
                     "device_api_version" => "2.4.0",
                     "nerves_fw_uuid" => "8a8b902c-d1a9-58aa-6111-04ab57c2f2a8",
                     "nerves_fw_version" => "1.0.0",
                     "serial_number" => "test-device"
                   }
                 ]

    test "the device join describes the device and its firmware" do
      assert_join(@device_topic, params, :error)

      assert params["device_api_version"] == "2.4.0"
      assert params["nerves_fw_uuid"] == "8a8b902c-d1a9-58aa-6111-04ab57c2f2a8"
      assert params["serial_number"] == "test-device"
      assert params["currently_downloading_uuid"] == nil
      refute Map.has_key?(params, "current_update_id")
      assert %{"firmware_validated" => true} = params["meta"]
    end

    test "the console join carries only the protocol versions" do
      assert_join(@console_topic, params, :error)

      assert params == %{"console_version" => "2.0.0", "device_api_version" => "2.4.0"}
    end
  end

  describe "reporting the network interface" do
    test "the interface the connection is using is reported after joining", %{socket: socket} do
      assert_join(@device_topic, _params, :ok)

      assert_push(@device_topic, "report_network_interface", %{"interface" => interface})

      assert is_binary(interface)
      assert Process.alive?(socket)
    end
  end

  # `UpdateManager` and `ArchiveManager` are siblings of the socket under a
  # `:one_for_one` supervisor, so a restart of either leaves the socket running
  # and briefly unable to reach the name. Stopping them is that state.
  describe "when a collaborator is away" do
    setup :join_device_topic

    test "an update message does not take the socket down", %{socket: socket} do
      stop_supervised!(UpdateManager)
      refute Process.whereis(UpdateManager)

      server_push(@device_topic, "update", update_payload())
      assert_handled_in_order()

      assert Process.alive?(socket)
      assert NervesHubLink.socket_connected?(socket)
    end

    test "an archive message does not take the socket down", %{socket: socket} do
      stop_supervised!(NervesHubLink.ArchiveManager)
      refute Process.whereis(NervesHubLink.ArchiveManager)

      server_push(@device_topic, "archive", %{
        "url" => "http://localhost:4000/archive.fw",
        "uuid" => @uuid,
        "version" => "1.0.0",
        "description" => "",
        "platform" => "host",
        "architecture" => "x86_64",
        "size" => 1,
        "uploaded_at" => "2026-01-01T00:00:00Z"
      })

      assert_handled_in_order()

      assert Process.alive?(socket)
      assert NervesHubLink.socket_connected?(socket)
    end

    test "start_update says so rather than spending a deployment slot", %{socket: socket} do
      stop_supervised!(UpdateManager)

      assert NervesHubLink.start_update(socket) == {:error, :unavailable}
      assert Process.alive?(socket)
    end
  end

  # The serializer is this device's trust boundary with the network, and its
  # answer to a malformed envelope should not be to lose the connection.
  describe "an envelope the server should not have sent" do
    setup :join_device_topic

    test "a topic that is not a string does not take the socket down", %{socket: socket} do
      server_send({:text, Jason.encode!(["1", nil, %{"not" => "a topic"}, "event", %{}])})
      assert_handled_in_order()

      assert Process.alive?(socket)
      assert NervesHubLink.socket_connected?(socket)
    end

    test "an event that is not a string does not take the socket down", %{socket: socket} do
      server_send({:text, Jason.encode!(["1", nil, @device_topic, %{"not" => "an event"}, %{}])})
      assert_handled_in_order()

      assert Process.alive?(socket)
      assert NervesHubLink.socket_connected?(socket)
    end

    # The connection stores refs as strings, so an unconverted numeric ref
    # would match nothing: the acknowledgement would be dropped and the next
    # heartbeat would close a healthy connection, once per interval.
    test "a heartbeat answered with a numeric ref is still acknowledged", %{socket: socket} do
      send(socket, :heartbeat)

      message = assert_push("phoenix", "heartbeat", %{})
      assert is_binary(message.ref)

      server_send(
        {:text,
         Jason.encode!([
           nil,
           String.to_integer(message.ref),
           "phoenix",
           "phx_reply",
           %{"status" => "ok", "response" => %{}}
         ])}
      )

      assert_eventually(:sys.get_state(socket).connection.heartbeat_ref == nil)
      assert NervesHubLink.socket_connected?(socket)
    end
  end

  describe "the extensions handshake" do
    setup :join_device_topic

    # `Extensions` pushes back through this process, so a synchronous call from
    # here closes a cycle: both wait on each other, both give up on a call
    # timeout, and the device loses its connection and its extensions tree.
    test "an extensions:get does not block the socket on Extensions", %{socket: socket} do
      :sys.suspend(NervesHubLink.Extensions)

      # Only a safety net for the assertions below failing; by teardown the
      # process is usually gone already.
      on_exit(fn ->
        try do
          :sys.resume(NervesHubLink.Extensions)
        catch
          :exit, _ -> :ok
        end
      end)

      server_push(@device_topic, "extensions:get", %{})
      Process.sleep(100)

      # A call into the socket: it could not answer this if it were itself
      # waiting on the suspended Extensions.
      assert NervesHubLink.socket_connected?(socket)

      :sys.resume(NervesHubLink.Extensions)

      # And the offer still arrives, by message rather than by reply.
      assert_join(@extensions_topic, _offered, {:ok, []})
      await_joined(socket, :extensions)
    end

    test "a binary payload is pushed as a binary frame", %{socket: socket} do
      server_push(@device_topic, "extensions:get", %{})
      assert_join(@extensions_topic, _offered, {:ok, []})
      await_joined(socket, :extensions)

      assert {:ok, _ref} =
               Socket.push_extensions_message(socket, "thing", {:binary, <<7, 8, 9>>})

      assert_push(@extensions_topic, "thing", {:binary, <<7, 8, 9>>})
    end
  end

  describe "recovering" do
    setup :join_device_topic

    # The whole point of the library: after losing the connection it comes
    # back, and joins again.
    test "the device reconnects and rejoins after the server closes", %{socket: socket} do
      server_close()

      assert_receive {:handle_error, :closed_by_remote}

      assert_join(@device_topic, _params, :ok)
      await_joined(socket, :device)

      assert NervesHubLink.connected?(socket)
    end

    test "a topic closed with an error is joined again, keeping the connection", %{socket: socket} do
      join_ref = :sys.get_state(socket).connection.joins[@device_topic].ref

      server_push(@device_topic, "phx_error", %{}, ref: join_ref, join_ref: join_ref)

      assert_receive {:handle_error, {:error, %{}}}

      assert_join(@device_topic, _params, :ok)
      await_joined(socket, :device)

      assert NervesHubLink.socket_connected?(socket)
    end

    # Phoenix sends `phx_close` whenever a channel terminates normally, so a
    # graceful shutdown on NervesHub's side arrives this way rather than as an
    # error. Left alone, the device sits on a healthy connection with no
    # device channel - taking no updates and reporting no status, while
    # looking connected - and nothing recovers it, because there is no
    # disconnect to trigger a reconnect.
    test "a topic the server closes normally is joined again", %{socket: socket} do
      join_ref = :sys.get_state(socket).connection.joins[@device_topic].ref

      server_push(@device_topic, "phx_close", %{}, ref: join_ref, join_ref: join_ref)

      assert_join(@device_topic, _params, :ok)
      await_joined(socket, :device)

      assert Process.alive?(socket)
      assert NervesHubLink.socket_connected?(socket)
      assert NervesHubLink.connected?(socket)
    end
  end

  describe "replies to the device's own pushes" do
    setup :join_device_topic

    # Phoenix sends a reply whenever a channel returns `{:reply, ...}`, so any
    # of these pushes can be answered. Only the extensions detach means
    # anything here, and the rest must not take the socket down.
    test "an ok reply is ignored rather than fatal", %{socket: socket} do
      NervesHubLink.send_update_status(socket, :received)

      message = assert_push(@device_topic, "status_update", %{"status" => "received"})
      server_reply(message, "ok")
      assert_handled_in_order()

      assert NervesHubLink.socket_connected?(socket)
      assert Process.alive?(socket)
    end

    test "a reply with a status this version does not know is ignored too", %{socket: socket} do
      NervesHubLink.send_update_status(socket, :received)

      message = assert_push(@device_topic, "status_update", %{"status" => "received"})
      server_reply(message, "accepted", %{"queued" => true})
      assert_handled_in_order()

      assert NervesHubLink.socket_connected?(socket)
      assert Process.alive?(socket)
    end
  end

  describe "going to sleep" do
    setup :join_device_topic

    test "a deep sleep tells NervesHub how long, then closes the connection", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, mode: :deep, duration_ms: 300_000) == :ok

      assert_push(@device_topic, "sleeping", %{"mode" => "deep", "duration_ms" => 300_000})
      assert_closed()

      refute NervesHubLink.socket_connected?(socket)
      assert alarm_eventually_set?(NervesHubLink.Disconnected)
    end

    test "a light sleep is sent as light", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, mode: :light) == :ok

      assert_push(@device_topic, "sleeping", %{"mode" => "light", "duration_ms" => nil})
      assert_closed()
    end

    test "with no options it is a deep sleep with no time given", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, []) == :ok

      assert_push(@device_topic, "sleeping", %{"mode" => "deep", "duration_ms" => nil})
      assert_closed()
    end

    test "closing the connection to sleep isn't reported as an error", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, []) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      refute_receive {:handle_error, _reason}
    end

    # The reconnect is not scheduled, so nothing opens a connection until the
    # device says it is awake.
    test "nothing reconnects while it sleeps", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, mode: :deep) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      refute_receive {:connection_test, {:server, _}}, 2_000
      assert asleep?(socket)
    end

    test "reconnecting wakes the device and it joins again", %{socket: socket} = context do
      assert NervesHubLink.going_to_sleep(socket, mode: :light) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      :ok = NervesHubLink.reconnect(socket)

      await_connected(socket)
      :ok = join_device_topic(context)

      refute asleep?(socket)
      assert NervesHubLink.connected?(socket)
    end

    test "a device that said how long it would sleep wakes on its own", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, mode: :light, duration_ms: 20) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      assert_eventually(not asleep?(socket))
      assert_receive {:connection_test, {:server, _}}, 3_000
    end

    # `Process.send_after/3` will not wait this long, so the timer is capped -
    # but what NervesHub is told is what the device said.
    test "a sleep longer than a timer can wait for is still sent whole", %{socket: socket} do
      sixty_days = :timer.hours(24 * 60)

      assert NervesHubLink.going_to_sleep(socket, duration_ms: sixty_days) == :ok

      assert_push(@device_topic, "sleeping", %{"duration_ms" => ^sixty_days})
      assert_closed()

      assert asleep?(socket)
    end

    test "a device that gave no time stays asleep until it reconnects", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, mode: :deep) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      assert asleep?(socket)
      assert :sys.get_state(socket).wake_timer == nil
    end

    # `Process.cancel_timer/1` cannot retract a message already delivered, so a
    # reconnect timer that fired just before the sleep leaves a `:connect`
    # behind. Acting on it would open the connection the device just closed.
    test "a reconnect already in the mailbox does not wake it", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, mode: :deep) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      send(socket, :connect)

      refute_receive {:connection_test, {:server, _}}, 1_500
      assert asleep?(socket)
    end

    # Same again for the firmware validation poll: one still in the mailbox
    # would reschedule itself and go on polling for the whole sleep, calling
    # the client callback and failing a push every time round.
    test "a firmware validation check in the mailbox does not outlive the sleep", %{
      socket: socket
    } do
      # The poll only reschedules for a device whose firmware was not validated
      # when it connected, which is what the join params record.
      stub(ClientMock, :firmware_validated?, fn -> false end)

      :sys.replace_state(socket, fn state ->
        %{state | params: put_in(state.params, ["meta", "firmware_validated"], false)}
      end)

      assert NervesHubLink.going_to_sleep(socket, mode: :deep) == :ok

      assert_push(@device_topic, "sleeping")
      assert_closed()

      send(socket, :firmware_validation_status_check)

      assert :sys.get_state(socket).firmware_validation_timer == nil
      assert asleep?(socket)
    end

    test "options it can't send are refused before anything is sent", %{socket: socket} do
      assert_raise ArgumentError, fn -> NervesHubLink.going_to_sleep(socket, mode: :hibernate) end
      assert_raise ArgumentError, fn -> NervesHubLink.going_to_sleep(socket, duration_ms: 0) end
      assert_raise ArgumentError, fn -> NervesHubLink.going_to_sleep(socket, duration_ms: 1.5) end
      assert_raise ArgumentError, fn -> NervesHubLink.going_to_sleep(socket, wake_at: 1) end

      refute_push(@device_topic, "sleeping")
      assert NervesHubLink.connected?(socket)
    end
  end

  describe "going to sleep before the device channel is joined" do
    test "nothing is sent and the connection is left open", %{socket: socket} do
      assert NervesHubLink.going_to_sleep(socket, duration_ms: 1_000) == {:error, :disconnected}

      refute_closed()
      assert NervesHubLink.socket_connected?(socket)
      refute asleep?(socket)
    end
  end

  describe "disconnecting" do
    setup :join_device_topic

    # More than one path can decide the connection has gone, and if each
    # scheduled its own attempt the device would open a connection and drop it
    # an instant later.
    test "two reconnect requests open one connection, not two", %{socket: socket} do
      NervesHubLink.reconnect(socket)
      NervesHubLink.reconnect(socket)

      assert_receive {:connection_test, {:server, _}}, 3_000
      refute_receive {:connection_test, {:server, _}}, 1_500
    end

    # Nothing can answer a parked request once the connection has gone, and
    # waiting out the 30s timeout would report it as a timeout rather than as
    # the disconnect it was.
    test "a parked update request is answered rather than left to time out" do
      task = Task.async(fn -> NervesHubLink.check_for_update(Socket) end)

      assert_push(@device_topic, "check_update", %{})

      server_close()

      assert Task.await(task, 2_000) == {:error, :disconnected}
    end
  end

  describe "disconnecting from the server" do
    # Every other alarm here goes through `NervesHubLink.Alarms`, which without
    # the optional Alarmist dependency is what stops the default handler
    # collecting a copy per disconnect.
    #
    # This cannot fail while `alarmist` is a dependency of the test build: the
    # adapter delegates straight to `:alarm_handler` on that branch, so calling
    # it and bypassing it are the same call, and Alarmist deduplicates either
    # way. It is here for the invariant and for a build without Alarmist, not
    # as cover for the bypass it was written against.
    test "repeated disconnects do not collect copies of the alarm", %{socket: socket} do
      for _ <- 1..3 do
        NervesHubLink.reconnect(socket)
        assert_receive {:handle_error, _}, 2_000
      end

      copies =
        Enum.count(
          NervesHubLink.Alarms.get_alarms(),
          &(elem(&1, 0) == NervesHubLink.Disconnected)
        )

      assert copies <= 1
    end

    test "a close from NervesHub tells the client and raises the alarm", %{socket: socket} do
      server_close()

      assert_receive {:handle_error, :closed_by_remote}
      assert alarm_eventually_set?(NervesHubLink.Disconnected)
      assert Process.alive?(socket)
    end

    # An idle TCP connection can be dead for a long time without either end
    # noticing, and an unanswered heartbeat is how the device finds out. This
    # server is told to answer nothing, so the second heartbeat finds the first
    # outstanding.
    @tag socket_config: [heartbeat_interval_msec: 50]
    test "an unanswered heartbeat tells the client and raises the alarm", %{socket: socket} do
      assert_push("phoenix", "heartbeat", %{})

      assert_receive {:handle_error, :heartbeat_timeout}, 2_000
      assert alarm_eventually_set?(NervesHubLink.Disconnected)
      assert Process.alive?(socket)
    end
  end

  # Frames are handled in the order they arrive, so a message whose effect can
  # be seen marks everything sent before it as handled. Needed where a test
  # asserts that a message changed nothing, which cannot be waited for.
  defp assert_handled_in_order() do
    server_push(@device_topic, "identify", %{})

    assert_receive :identified, 2_000
  end

  # A topic has to be joined before the client will push to it.
  defp join_device_topic(%{socket: socket}) do
    assert_join(@device_topic, _params, :ok)
    await_joined(socket, :device)
    :ok
  end

  defp join_console_topic(%{socket: socket}) do
    assert_join(@console_topic, _params, :ok)
    await_joined(socket, :console)
    :ok
  end

  # The updater is faked with a process that never reports, so the update stays
  # in progress until the test ends it. The fake updater's pid is sent to the
  # test as `{:updater_pid, pid}`.
  defp expect_update_started() do
    test_pid = self()

    expect(UpdaterMock, :start_update, fn _update_info, _fwup_config, _keys ->
      updater_pid = spawn(fn -> Process.sleep(:infinity) end)
      send(test_pid, {:updater_pid, updater_pid})
      {:ok, updater_pid}
    end)
  end

  # Hands the device an update NervesHub named, and returns the fake updater
  # that is left working on it.
  defp take_named_update() do
    expect_update_started()

    server_push(@device_topic, "update", Map.put(update_payload(), "update_id", @update_id))

    assert_push(@device_topic, "status_update", %{
      "status" => "received",
      "update_id" => @update_id
    })

    assert_receive {:updater_pid, updater_pid}
    updater_pid
  end

  # Drops the connection and lets the device connect again, returning the
  # params it joins the device channel with.
  defp reconnect_and_assert_join(socket) do
    server_close()
    assert_receive {:handle_error, :closed_by_remote}

    assert_join(@device_topic, params, :ok)
    await_joined(socket, :device)

    params
  end

  defp start_collaborators(data_path) do
    _ = start_supervised!({DynamicSupervisor, name: NervesHubLink.ExtensionsSupervisor})
    _ = start_supervised!(NervesHubLink.Extensions)

    _ =
      start_supervised!(%{
        id: UpdateManager,
        start:
          {UpdateManager, :start_link,
           [
             {%FwupConfig{fwup_devpath: "/tmp/fwup_output", fwup_task: "upgrade"}, UpdaterMock},
             [name: UpdateManager]
           ]}
      })

    _ =
      start_supervised!(%{
        id: NervesHubLink.ArchiveManager,
        start:
          {NervesHubLink.ArchiveManager, :start_link,
           [%{data_path: data_path}, [name: NervesHubLink.ArchiveManager]]}
      })

    _ = start_supervised!({Task.Supervisor, name: SupportScriptsTaskSupervisor})
    _ = start_supervised!(NervesHubLink.SupportScriptsManager)

    :ok
  end

  defp start_socket(data_path, overrides) do
    config =
      struct(
        %Config{
          archive_public_keys: ["configured archive key"],
          compress: false,
          connect_wait_for_network: false,
          data_path: data_path,
          fwup_public_keys: ["configured fwup key"],
          heartbeat_interval_msec: 30_000,
          params: %{"device_api_version" => "2.4.0"},
          rejoin_after: [1_000],
          remote_iex: false,
          remote_iex_timeout: 300,
          socket: [
            url: URI.parse("ws://localhost:#{start_server()}/socket/websocket"),
            reconnect_after_msec: [1_000]
          ],
          ssl: []
        },
        overrides
      )

    start_supervised!(%{
      id: Socket,
      start: {Socket, :start_link, [config, [name: Socket]]}
    })
  end

  defp file_chunk(filename, data, chunk \\ 0) do
    %{"filename" => filename, "chunk" => chunk, "data" => Base.encode64(data)}
  end

  defp update_payload() do
    %{
      "firmware_url" => @firmware_url,
      "firmware_meta" => %{
        "uuid" => @uuid,
        "product" => "test",
        "version" => "1.0.0",
        "platform" => "host",
        "architecture" => "x86_64"
      }
    }
  end

  defp alarm_eventually_set?(alarm_id, timeout \\ 500)
  defp alarm_eventually_set?(alarm_id, timeout) when timeout <= 0, do: alarm_set?(alarm_id)

  defp alarm_eventually_set?(alarm_id, timeout) do
    if alarm_set?(alarm_id) do
      true
    else
      Process.sleep(10)
      alarm_eventually_set?(alarm_id, timeout - 10)
    end
  end

  defp asleep?(socket), do: :sys.get_state(socket).asleep

  # The server's end of the connection says when it has gone: the handler for
  # it stops, and the test is told.
  defp assert_closed(timeout \\ 2_000) do
    assert_receive {:connection_test, :terminated}, timeout
  end

  defp refute_closed(timeout \\ 500) do
    refute_receive {:connection_test, :terminated}, timeout
  end

  defp alarm_set?(alarm_id) do
    Enum.any?(NervesHubLink.Alarms.get_alarms(), &(elem(&1, 0) == alarm_id))
  end
end
