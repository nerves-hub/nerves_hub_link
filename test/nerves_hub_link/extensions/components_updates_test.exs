# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.ComponentsUpdatesTest.Installer do
  @moduledoc false
  @behaviour NervesHubLink.Extensions.Components.Installer

  # Tells the test what it was given, then answers whatever the test set in
  # `:test_installer_result`, `:ok` unless told otherwise. A function is
  # called, from the installer's process, for its answer.
  @impl NervesHubLink.Extensions.Components.Installer
  def updates_available(updates), do: answer({:installer, updates})

  # For an installer configured as an MFA, called with the updates appended.
  @spec run(atom(), list()) :: term()
  def run(tag, updates), do: answer({:mfa, tag, updates})

  @spec answer(term()) :: term()
  def answer(call) do
    send(
      Application.fetch_env!(:nerves_hub_link, :test_components_pid),
      {:installer_called, call}
    )

    case Application.get_env(:nerves_hub_link, :test_installer_result, :ok) do
      fun when is_function(fun, 0) -> fun.()
      result -> result
    end
  end
end

defmodule NervesHubLink.Extensions.ComponentsUpdatesTest.Client do
  @moduledoc false
  use NervesHubLink.Client

  alias NervesHubLink.Extensions.ComponentsUpdatesTest.Installer

  @impl NervesHubLink.Client
  def components_updates_available(updates), do: Installer.answer({:client, updates})
end

defmodule NervesHubLink.Extensions.ComponentsUpdatesTest.DefaultClient do
  @moduledoc false
  use NervesHubLink.Client
end

defmodule NervesHubLink.Extensions.ComponentsUpdatesTest do
  # Not async: the extension, its store, its updates and the socket stub are
  # all named.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  alias NervesHubLink.Extensions
  alias NervesHubLink.Extensions.Components
  alias NervesHubLink.Extensions.Components.Store
  alias NervesHubLink.Extensions.Components.Update
  alias NervesHubLink.Extensions.Components.Updates
  alias NervesHubLink.Extensions.ComponentsUpdatesTest.Client
  alias NervesHubLink.Extensions.ComponentsUpdatesTest.DefaultClient
  alias NervesHubLink.Extensions.ComponentsUpdatesTest.Installer
  alias NervesHubLink.Support.SocketStub

  @probe_a %{
    namespace: "zigbee",
    vendor: "1286",
    model: "SNZB-02D",
    serial: "00:12:4b:00:2a:3f:91:c7",
    versions: %{firmware: "2.1.0"}
  }

  @probe_b %{@probe_a | serial: "00:12:4b:00:2a:3f:91:c8"}

  @web %{
    namespace: "container",
    vendor: "ghcr.io",
    model: "nerves-hub/nerves-hub",
    serial: "demo/web",
    versions: %{image: "2.6.0", image_digest: "sha256:old"}
  }

  @probe_firmware %{
    "update_id" => "6f1c2a9e-3d4b-4f0a-9b1e-7c2d5e8f0a13",
    "namespace" => "zigbee",
    "vendor" => "1286",
    "model" => "SNZB-02D",
    "key" => "firmware",
    "version" => "2.2.0",
    "label" => "2.2.0",
    "format" => "zigbee_ota",
    "url" => "https://example.com/probe.ota",
    "size" => 233_472,
    "sha256" => "e20b7c44a9d07f61c3e8b52d4f9a6c1e0b7d3f8a2c5e9b4d6f1a8c3e7b2d91af",
    "expires_at" => "2026-12-03T10:42:00Z"
  }

  @web_image %{
    "update_id" => "0b5e8a31-7c4d-4e1f-a2b3-c4d5e6f70812",
    "namespace" => "container",
    "vendor" => "ghcr.io",
    "model" => "nerves-hub/nerves-hub",
    "key" => "image_digest",
    "version" => "sha256:7d41c0e2b9f84a63c15e0d7f2a9b8c4e6f1d3a5b7c9e2f4a6b8d0c1e3f5a7b9d",
    "label" => "2.6.1",
    "format" => "image_reference",
    "reference" =>
      "ghcr.io/nerves-hub/nerves-hub@sha256:7d41c0e2b9f84a63c15e0d7f2a9b8c4e6f1d3a5b7c9e2f4a6b8d0c1e3f5a7b9d",
    "tag" => "2.6.1",
    "manifest_digests" => ["sha256:amd64", "sha256:arm64"]
  }

  @probe_id @probe_firmware["update_id"]
  @web_id @web_image["update_id"]

  setup context do
    previous_modules = Application.get_env(:nerves_hub_link, :extension_modules)
    previous_config = Application.get_env(:nerves_hub_link, :components)
    previous_client = Application.get_env(:nerves_hub_link, :client)

    Application.put_env(:nerves_hub_link, :extension_modules, [Components])

    Application.put_env(
      :nerves_hub_link,
      :components,
      context[:components] || [installer: Installer]
    )

    # The suite's client is a Mox mock, which only answers the process that
    # set an expectation, and the installer is called from a process of its
    # own.
    Application.put_env(:nerves_hub_link, :client, context[:client] || Client)
    Application.put_env(:nerves_hub_link, :test_components_pid, self())

    on_exit(fn ->
      Application.delete_env(:nerves_hub_link, :test_components_pid)
      Application.delete_env(:nerves_hub_link, :test_installer_result)
      Application.delete_env(:nerves_hub_link, :test_firmware_updating)
      restore(:extension_modules, previous_modules)
      restore(:components, previous_config)
      restore(:client, previous_client)
    end)

    _ = start_supervised!({SocketStub, self()})
    _ = start_supervised!({DynamicSupervisor, name: NervesHubLink.ExtensionsSupervisor})
    _ = start_supervised!(Extensions)
    _ = start_supervised!({Store, snapshot_delay_ms: 50, snapshot_max_delay_ms: 300})

    _ =
      start_supervised!(
        {Updates,
         firmware_updating?: fn ->
           Application.get_env(:nerves_hub_link, :test_firmware_updating, false)
         end}
      )

    :ok
  end

  test "its updates are started with the connection when the extension is configured" do
    {:ok, {_flags, specs}} =
      NervesHubLink.Supervisor.init(config: %NervesHubLink.Configurator.Config{})

    assert Enum.any?(specs, &match?(%{start: {Updates, _fun, _args}}, &1))
  end

  describe "Update.parse/1" do
    test "reads a file artifact, with the format as an atom" do
      assert {:ok, update} = Update.parse(@probe_firmware)
      assert update.format == :zigbee_ota
      assert update.size == 233_472
      assert update.expires_at == ~U[2026-12-03 10:42:00Z]
      assert update.manifest_digests == []
    end

    test "keeps its url out of what it prints" do
      assert {:ok, update} = Update.parse(@probe_firmware)
      assert update.url == @probe_firmware["url"]
      refute inspect(update) =~ "example.com"
    end

    test "keeps a format it doesn't know as NervesHub wrote it" do
      assert {:ok, %Update{format: "esp_ota"}} =
               Update.parse(%{@probe_firmware | "format" => "esp_ota"})
    end

    test "refuses an artifact missing what identifies it" do
      assert {:error, message} = Update.parse(Map.delete(@probe_firmware, "key"))
      assert message =~ "has no key"
    end

    test "refuses a file without a url, or without a sha256 to check it against" do
      assert {:error, message} = Update.parse(Map.delete(@probe_firmware, "url"))
      assert message =~ "has no url"

      for sha256 <- [nil, "e20b7c44", String.upcase(@probe_firmware["sha256"])] do
        assert {:error, message} = Update.parse(%{@probe_firmware | "sha256" => sha256})
        assert message =~ "has no sha256"
      end

      assert {:error, _message} =
               Update.parse(%{@probe_firmware | "format" => "esp_ota", "sha256" => nil})
    end

    test "refuses an image without a reference to pull" do
      assert {:error, message} = Update.parse(Map.delete(@web_image, "reference"))
      assert message =~ "has no reference"
    end

    test "refuses an image whose reference isn't pinned to its version" do
      tagged = %{@web_image | "reference" => "ghcr.io/nerves-hub/nerves-hub:latest"}
      assert {:error, message} = Update.parse(tagged)
      assert message =~ "not pinned"

      assert {:error, message} = Update.parse(%{@web_image | "version" => "sha256:index"})
      assert message =~ "has no version"
    end
  end

  describe "keeping download urls out of the log" do
    # A crash report prints the last message the process got, so the list
    # is parsed before it is sent on, into structs that hide `url`.
    test "the list reaches its process already parsed" do
      pid = Process.whereis(Updates)
      :ok = :sys.suspend(pid)

      try do
        Updates.target_versions([@probe_firmware])

        {:messages, messages} = Process.info(pid, :messages)
        assert [{:"$gen_cast", {:target_versions, [%Update{}]}}] = messages
        refute inspect(messages) =~ "example.com"
      after
        :sys.resume(pid)
      end
    end

    test "an event that can't be delivered is logged without its payload" do
      {_result, log} =
        with_log(fn ->
          :ok =
            Extensions.handle_event("nothing:target_versions", %{"artifacts" => [@probe_firmware]})

          _ = :sys.get_state(Extensions)
        end)

      assert log =~ "Unhandled event"
      refute log =~ "example.com"
    end
  end

  describe "the list NervesHub sends" do
    test "is handed to the installer, with the components that need each artifact" do
      at_version = put_in(@probe_b, [:versions, :firmware], "2.2.0")
      connected([@probe_a, at_version, @web])

      target_versions([@probe_firmware, @web_image])

      assert_receive {:installer_called, {:installer, [probe, web]}}
      assert probe.update_id == @probe_id
      assert probe.serials == [@probe_a.serial]
      assert web.serials == ["demo/web"]
      assert web.reference == @web_image["reference"]
    end

    test "leaves out a container already running one of the image's manifests" do
      on_arm = put_in(@web, [:versions, :image_digest], "sha256:arm64")
      connected([@probe_a, on_arm])

      target_versions([@probe_firmware, @web_image])

      assert_receive {:installer_called, {:installer, [probe]}}
      assert probe.update_id == @probe_id
    end

    test "leaves out a loaded image reporting the archive's index digest as its ID" do
      archive = %{
        @web_image
        | "key" => "image_id",
          "version" => "sha256:config",
          "format" => "docker_archive"
      }

      archive =
        Map.merge(archive, %{
          "index_digest" => "sha256:index-json",
          "url" => "https://x",
          "sha256" => @probe_firmware["sha256"]
        })

      loaded = put_in(@web, [:versions, :image_id], "sha256:index-json")
      connected([loaded])

      target_versions([archive])

      assert_receive {:installer_called, {:installer, []}}
    end

    test "is worked out again when the device's components change" do
      connected([@web])

      target_versions([@probe_firmware])
      assert_receive {:installer_called, {:installer, []}}

      :ok = Components.set_components([@web, @probe_a])

      assert_receive {:installer_called,
                      {:installer, [%Update{update_id: @probe_id, serials: serials}]}}

      assert serials == [@probe_a.serial]

      assert report(@probe_a, :queued) == :ok
      assert_status(@probe_a, %{"status" => "queued"})

      # A change that doesn't touch what needs the update doesn't call the
      # installer again.
      :ok = Components.set_components([@web, Map.put(@probe_a, :name, "Hall probe")])
      refute_receive {:installer_called, _call}, 100

      :ok = Components.set_components([@web])
      assert_receive {:installer_called, {:installer, []}}
    end

    test "leaves out an artifact for a model the device doesn't have" do
      connected([@web])

      target_versions([@probe_firmware])

      assert_receive {:installer_called, {:installer, []}}
    end

    test "ignores an artifact it can't read, and takes the rest" do
      connected([@probe_a])

      {_, log} =
        with_log(fn ->
          target_versions([Map.delete(@web_image, "update_id"), @probe_firmware])
          assert_receive {:installer_called, {:installer, [%Update{update_id: @probe_id}]}}
        end)

      assert log =~ "ignoring an update"
    end

    test "logs an installer that answers anything but :ok or :unsupported" do
      Application.put_env(:nerves_hub_link, :test_installer_result, {:ok, self()})
      connected([@probe_a])

      {_, log} =
        with_log(fn ->
          target_versions([@probe_firmware])
          assert_receive {:installer_called, {:installer, [_probe]}}
          # The installer is called with one list at a time, so the first
          # warning is logged before it is called again.
          target_versions([@probe_firmware])
          assert_receive {:installer_called, {:installer, [_probe]}}
        end)

      assert log =~ "returned {:ok, #PID<"
    end

    test "survives a crash in work the installer linked to its process" do
      connected([@probe_a])
      updates = Process.whereis(Updates)

      Application.put_env(:nerves_hub_link, :test_installer_result, fn ->
        _ = spawn_link(fn -> exit(:flashing_failed) end)
        Process.sleep(:infinity)
      end)

      {_, log} =
        with_log(fn ->
          target_versions([@probe_firmware])
          assert_receive {:installer_called, {:installer, [_probe]}}

          # Called again once the first call is over.
          target_versions([@probe_firmware])
          assert_receive {:installer_called, {:installer, [_probe]}}
        end)

      assert log =~ "failed: :flashing_failed"
      assert Process.whereis(Updates) == updates
      assert report(@probe_a, :queued) == :ok
    end

    test "waits for the installer to return, then hands it only the newest list" do
      connected([@probe_a, @web])
      test_pid = self()

      Application.put_env(:nerves_hub_link, :test_installer_result, fn ->
        send(test_pid, {:installing, self()})
        receive do: (:return -> :ok)
      end)

      target_versions([@probe_firmware])
      assert_receive {:installer_called, {:installer, [%Update{update_id: @probe_id}]}}
      assert_receive {:installing, first}

      target_versions([@probe_firmware, @web_image])
      target_versions([@web_image])
      refute_receive {:installer_called, _call}

      send(first, :return)
      assert_receive {:installer_called, {:installer, [%Update{update_id: @web_id}]}}
      assert_receive {:installing, second}
      send(second, :return)
      refute_receive {:installer_called, _call}
    end

    test "stops a call to the installer when its updates are stopped" do
      connected([@probe_a])
      test_pid = self()

      Application.put_env(:nerves_hub_link, :test_installer_result, fn ->
        send(test_pid, {:installing, self()})
        Process.sleep(:infinity)
      end)

      target_versions([@probe_firmware])
      assert_receive {:installing, pid}
      monitor = Process.monitor(pid)

      :ok = stop_supervised(Updates)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
    end

    for {name, components} <- [{"an installer", [installer: Installer]}, {"the client", []}] do
      @tag components: components
      test "logs where #{name} raised" do
        Application.put_env(:nerves_hub_link, :test_installer_result, fn ->
          raise "no bootloader"
        end)

        connected([@probe_a])

        {_, log} =
          with_log(fn ->
            target_versions([@probe_firmware])
            assert_receive {:installer_called, _call}
            target_versions([@probe_firmware])
            assert_receive {:installer_called, _call}
          end)

        assert log =~ "failed: ** (RuntimeError) no bootloader"
        assert log =~ "components_updates_test.exs:"
      end
    end

    test "goes to an installer configured as an MFA, with the updates appended" do
      Application.put_env(:nerves_hub_link, :components, installer: {Installer, :run, [:fast]})
      connected([@probe_a])

      target_versions([@probe_firmware])

      assert_receive {:installer_called, {:mfa, :fast, [%Update{update_id: @probe_id}]}}
    end

    @tag components: []
    test "goes to the client by default" do
      connected([@probe_a])

      target_versions([@probe_firmware])

      assert_receive {:installer_called, {:client, [%Update{update_id: @probe_id}]}}
    end

    @tag components: [], client: DefaultClient
    test "reports every component not_applicable for a client without an installer" do
      connected([@probe_a, @probe_b])

      target_versions([@probe_firmware])

      for serial <- [@probe_a.serial, @probe_b.serial] do
        assert_receive {:pushed, "extensions", "components:update_status",
                        %{
                          "update_id" => @probe_id,
                          "serial" => ^serial,
                          "status" => "failed",
                          "reason" => "not_applicable"
                        }}
      end
    end

    test "can be asked for again" do
      attach()

      assert Components.request_target_versions() == :ok
      assert_receive {:pushed, "extensions", "components:request_target_versions", %{}}
    end

    test "can't be asked for while detached" do
      assert Components.request_target_versions() == {:error, :detached}
    end
  end

  describe "reporting status" do
    setup do
      connected([@probe_a, @probe_b])
      target_versions([@probe_firmware])
      assert_receive {:installer_called, {:installer, [_probe]}}
      :ok
    end

    test "sends each status for a component the list named" do
      assert report(@probe_a, :queued) == :ok
      assert_status(@probe_a, %{"status" => "queued"})

      assert report(@probe_a, :retrying, reason: :download_failed, attempt: 2, detail: "timeout") ==
               :ok

      assert_status(@probe_a, %{
        "status" => "retrying",
        "reason" => "download_failed",
        "attempt" => 2,
        "detail" => "timeout"
      })
    end

    test "refuses a report NervesHub wouldn't accept" do
      assert {:error, message} = report(@probe_a, :failed)
      assert message =~ "needs a reason"

      assert {:error, message} = report(@probe_a, :downloading, progress: 120)
      assert message =~ "progress"

      assert {:error, message} = report(@probe_a, :done)
      assert message =~ "status must be one of"
    end

    test "refuses an update or component the list didn't name" do
      assert Components.report_update_status(@web_id, "demo/web", :queued) ==
               {:error, :unknown_update}

      assert Components.report_update_status(@probe_id, "elsewhere", :queued) ==
               {:error, :unknown_update}
    end

    test "sends progress at most once a second per component, the latest winning" do
      assert report(@probe_a, :downloading, progress: 10) == :ok
      assert_status(@probe_a, %{"progress" => 10})

      assert report(@probe_a, :downloading, progress: 20) == :ok
      assert report(@probe_a, :downloading, progress: 30) == :ok
      assert report(@probe_b, :downloading, progress: 5) == :ok
      assert_status(@probe_b, %{"progress" => 5})

      refute_receive {:pushed, _, "components:update_status", _}, 600
      assert_status(@probe_a, %{"progress" => 30}, 1_000)
      refute_receive {:pushed, _, "components:update_status", %{"progress" => 20}}
    end

    test "never holds back the status a component ends on" do
      assert report(@probe_a, :installing, progress: 50) == :ok
      assert_status(@probe_a, %{"status" => "installing"})

      assert report(@probe_a, :installed) == :ok
      assert_status(@probe_a, %{"status" => "installed"})
    end

    test "is finished once a component has said how it ended" do
      assert report(@probe_a, :failed, reason: :rejected) == :ok
      assert_status(@probe_a, %{"status" => "failed"})

      # Said again, as a device does after a restart.
      assert report(@probe_a, :failed, reason: :rejected) == :ok
      assert report(@probe_a, :downloading) == {:error, :finished}
    end

    test "is resent, latest per component, when the same list comes again" do
      assert report(@probe_a, :installing, progress: 40) == :ok
      assert_status(@probe_a, %{"status" => "installing"})
      assert report(@probe_b, :installed) == :ok
      assert_status(@probe_b, %{"status" => "installed"})

      renewed = %{@probe_firmware | "url" => "https://example.com/renewed.ota"}
      target_versions([renewed])

      assert_status(@probe_b, %{"status" => "installed"})
      # Progress, so it waits out the second since it was last sent.
      assert_status(@probe_a, %{"status" => "installing", "progress" => 40}, 1_500)

      # The installer is given what is left, and the new address.
      assert_receive {:installer_called, {:installer, [update]}}
      assert update.serials == [@probe_a.serial]
      assert update.url == "https://example.com/renewed.ota"
      assert {:ok, %Update{url: "https://example.com/renewed.ota"}} = Components.update(@probe_id)
    end

    test "is kept while detached, and sent when the list comes again" do
      :ok = Extensions.detach("components")
      assert_receive {:pushed, "extensions", "components:detached", _payload}

      assert report(@probe_a, :installed) == :ok
      refute_receive {:pushed, _, "components:update_status", _}, 100

      attach()
      target_versions([@probe_firmware])

      assert_status(@probe_a, %{"status" => "installed"})
    end
  end

  describe "progress from many components" do
    test "sends progress for the component that has waited longest first" do
      # Twenty components use the burst at once; from then on five a second
      # go out, while every one of them keeps reporting. In key order, the
      # first five would win every second and the rest would wait for good.
      probes =
        for n <- 1..20 do
          %{@probe_a | serial: "00:12:4b:00:2a:3f:92:#{String.pad_leading("#{n}", 2, "0")}"}
        end

      connected(probes)
      target_versions([@probe_firmware])
      assert_receive {:installer_called, {:installer, [%Update{serials: serials}]}}
      assert length(serials) == 20

      reporter =
        spawn_link(fn ->
          for step <- 1..70 do
            for probe <- probes, do: report(probe, :downloading, progress: step)
            Process.sleep(50)
          end
        end)

      sent = collect_progress(System.monotonic_time(:millisecond) + 3_200, %{})

      for probe <- Enum.slice(probes, 9, 2) do
        assert Map.get(sent, probe.serial, 0) >= 2,
               "#{probe.serial} got #{Map.get(sent, probe.serial, 0)} progress through"
      end

      Process.unlink(reporter)
      Process.exit(reporter, :kill)
    end
  end

  describe "cancelling" do
    setup do
      connected([@probe_a, @probe_b, @web])
      target_versions([@probe_firmware, @web_image])
      assert_receive {:installer_called, {:installer, [_probe, _web]}}
      :ok
    end

    test "stops what hasn't started installing when its artifact leaves the list" do
      assert report(@probe_a, :downloading, progress: 10) == :ok
      assert_status(@probe_a, %{"status" => "downloading"})
      assert report(@probe_b, :installing) == :ok
      assert_status(@probe_b, %{"status" => "installing"})

      target_versions([@web_image])

      assert_status(@probe_a, %{
        "status" => "failed",
        "reason" => "cancelled",
        "detail" => "it is no longer in the release"
      })

      assert_receive {:installer_called, {:installer, [%Update{update_id: @web_id}]}}

      refute_receive {:pushed, _, "components:update_status",
                      %{"serial" => "00:12:4b:00:2a:3f:91:c8", "status" => "failed"}}

      # The cancelled one can't start; the one installing finishes.
      assert report(@probe_a, :installing) == {:error, :cancelled}
      assert report(@probe_b, :installed) == :ok
      assert_status(@probe_b, %{"status" => "installed"})
    end

    test "doesn't cancel a component that leaves the device, and carries on when it is back" do
      assert report(@probe_b, :queued) == :ok
      assert_status(@probe_b, %{"status" => "queued"})

      # A Zigbee node that leaves and rejoins, or a USB device that
      # re-enumerates.
      :ok = Components.set_components([@probe_a, @web])
      assert_receive {:installer_called, {:installer, [probe, _web]}}
      assert probe.serials == [@probe_a.serial]
      refute_receive {:pushed, _, "components:update_status", %{"status" => "failed"}}, 100

      :ok = Components.set_components([@probe_a, @probe_b, @web])
      assert_receive {:installer_called, {:installer, [probe, _web]}}
      assert probe.serials == [@probe_a.serial, @probe_b.serial]

      # Progress, so at most once a second after its `queued`.
      assert report(@probe_b, :installing) == :ok
      assert_status(@probe_b, %{"status" => "installing"}, 1_500)
    end

    test "stops what hasn't started installing when a firmware update starts" do
      assert report(@probe_b, :installing) == :ok
      assert_status(@probe_b, %{"status" => "installing"})

      Application.put_env(:nerves_hub_link, :test_firmware_updating, true)
      Updates.firmware_update_started()

      cancelled =
        for _ <- 1..2 do
          assert_receive {:pushed, _, "components:update_status",
                          %{"status" => "failed", "reason" => "cancelled", "serial" => serial}}

          serial
        end

      assert Enum.sort(cancelled) == Enum.sort([@probe_a.serial, "demo/web"])
      assert_receive {:installer_called, {:installer, []}}

      assert report(@web, :installing) == {:error, :cancelled}
      assert report(@probe_b, :installing, progress: 80) == :ok
    end

    test "doesn't cancel a retry of an install that failed half way" do
      assert report(@probe_a, :installing) == :ok
      assert report(@probe_a, :retrying, reason: :install_failed, attempt: 1) == :ok
      assert report(@probe_b, :retrying, reason: :download_failed, attempt: 1) == :ok

      target_versions([@web_image])
      assert_receive {:installer_called, {:installer, [%Update{update_id: @web_id}]}}
      Application.put_env(:nerves_hub_link, :test_firmware_updating, true)
      Updates.firmware_update_started()
      assert_receive {:installer_called, {:installer, []}}

      # The one that only failed to download has nothing half written.
      assert report(@probe_b, :installing) == {:error, :cancelled}

      assert report(@probe_a, :downloading) == :ok
      assert report(@probe_a, :installing) == :ok
      assert report(@probe_a, :installed) == :ok
      serial = @probe_a.serial

      assert_receive {:pushed, _, "components:update_status",
                      %{"serial" => ^serial, "status" => "installed"}}
    end

    test "cancels a list that arrives while the firmware is updating" do
      Application.put_env(:nerves_hub_link, :test_firmware_updating, true)

      target_versions([@probe_firmware, @web_image])

      for _ <- 1..3 do
        assert_receive {:pushed, _, "components:update_status",
                        %{"status" => "failed", "reason" => "cancelled"}}
      end

      assert_receive {:installer_called, {:installer, []}}
    end

    test "refuses to start installing once the firmware is updating" do
      Application.put_env(:nerves_hub_link, :test_firmware_updating, true)

      assert report(@probe_a, :installing) == {:error, :cancelled}
      assert_status(@probe_a, %{"status" => "failed", "reason" => "cancelled"})
    end
  end

  test "without the updates running, reports are refused" do
    :ok = stop_supervised(Updates)

    assert Components.report_update_status(@probe_id, @probe_a.serial, :queued) ==
             {:error, :not_running}

    assert Components.update(@probe_id) == {:error, :not_running}
    assert Updates.firmware_update_started() == :ok
  end

  defp attach() do
    _ = Extensions.offer(%{"components" => ["0.1.0"]})
    :ok = Extensions.attach("components")

    assert_receive {:pushed, "extensions", "components:attached", _payload}

    :ok
  end

  # Attached, with NervesHub holding `components`.
  defp connected(components) do
    attach()
    send(Components, {:__extension_event__, "sync", %{}})
    assert_receive {:pushed, "extensions", "components:snapshot", %{"components" => []}}

    :ok = Components.set_components(components)
    assert_receive {:pushed, "extensions", "components:snapshot", %{"components" => sent}}
    assert length(sent) == length(components)

    :ok
  end

  defp target_versions(artifacts) do
    send(Components, {:__extension_event__, "target_versions", %{"artifacts" => artifacts}})
  end

  defp report(component, status, opts \\ []) do
    update_id =
      case component.namespace do
        "zigbee" -> @probe_id
        "container" -> @web_id
      end

    Components.report_update_status(update_id, component.serial, status, opts)
  end

  defp assert_status(component, expected, timeout \\ 100) do
    serial = component.serial

    assert_receive {:pushed, "extensions", "components:update_status",
                    %{"serial" => ^serial} = payload},
                   timeout

    assert Map.take(payload, Map.keys(expected)) == expected
  end

  defp collect_progress(deadline, sent) do
    case deadline - System.monotonic_time(:millisecond) do
      left when left > 0 ->
        receive do
          {:pushed, "extensions", "components:update_status", %{"serial" => serial}} ->
            collect_progress(deadline, Map.update(sent, serial, 1, &(&1 + 1)))
        after
          left -> sent
        end

      _past ->
        sent
    end
  end

  defp restore(key, nil), do: Application.delete_env(:nerves_hub_link, key)
  defp restore(key, value), do: Application.put_env(:nerves_hub_link, key, value)
end
