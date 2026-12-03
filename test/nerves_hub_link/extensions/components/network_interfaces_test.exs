# SPDX-FileCopyrightText: 2026 Lars Wikman
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.NetworkInterfacesTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog, only: [capture_log: 1]

  alias NervesHubLink.Extensions.Components.Component
  alias NervesHubLink.Extensions.Components.NetworkInterfaces

  # A /sys/class/net of the interfaces a Nerves gateway has: wired, Wi-Fi, a
  # QMI modem in raw IP mode, WireGuard, and loopback.
  setup %{tmp_dir: tmp_dir} do
    dir = Path.join(tmp_dir, "net")

    interface(dir, "eth0",
      type: 1,
      address: "b8:27:eb:12:34:56",
      driver: "bcmgenet",
      rx: 1_000,
      tx: 2_000
    )

    interface(dir, "wlan0",
      type: 1,
      address: "b8:27:eb:65:43:21",
      driver: "brcmfmac",
      wireless: true,
      uevent: "DEVTYPE=wlan\nINTERFACE=wlan0\nIFINDEX=3",
      operstate: "dormant",
      rx: 3_000,
      tx: 4_000
    )

    interface(dir, "wwan0",
      type: 65534,
      address: "",
      driver: "qmi_wwan",
      uevent: "DEVTYPE=wwan\nINTERFACE=wwan0",
      rx: 5_000_000_000,
      tx: 6_000
    )

    interface(dir, "wg0",
      type: 65534,
      address: "",
      uevent: "DEVTYPE=wireguard\nINTERFACE=wg0",
      operstate: "unknown",
      rx: 7,
      tx: 8
    )

    interface(dir, "lo", type: 772, address: "00:00:00:00:00:00", operstate: "unknown")

    opts = [sys_class_net: dir, getifaddrs: fn -> {:ok, ifaddrs()} end]

    {:ok, opts: opts, dir: dir}
  end

  @moduletag :tmp_dir

  describe "components/1" do
    test "describes each interface but lo", %{opts: opts} do
      assert NetworkInterfaces.components(opts) == [
               %{
                 namespace: "net",
                 vendor: "bcmgenet",
                 model: "ethernet",
                 serial: "eth0",
                 name: "eth0",
                 state: %{
                   "operstate" => "up",
                   "mac_address" => "b8:27:eb:12:34:56",
                   "ipv4_address" => "192.168.1.23",
                   "ipv6_address" => "2001:db8::23"
                 }
               },
               %{
                 namespace: "net",
                 vendor: "virtual",
                 model: "wireguard",
                 serial: "wg0",
                 name: "wg0",
                 state: %{"operstate" => "unknown", "ipv4_address" => "10.8.0.2"}
               },
               %{
                 namespace: "net",
                 vendor: "brcmfmac",
                 model: "wifi",
                 serial: "wlan0",
                 name: "wlan0",
                 state: %{"operstate" => "dormant", "mac_address" => "b8:27:eb:65:43:21"}
               },
               %{
                 namespace: "net",
                 vendor: "qmi_wwan",
                 model: "wwan",
                 serial: "wwan0",
                 name: "wwan0",
                 state: %{"operstate" => "up"}
               }
             ]
    end

    test "are all components NervesHub accepts, with nothing dropped", %{opts: opts} do
      log =
        capture_log(fn ->
          for component <- NetworkInterfaces.components(opts) do
            assert {:ok, entry} = Component.new(component)
            assert map_size(entry["state"]) == map_size(component.state)
          end
        end)

      # Only this extension's warnings: the test is async, and the log has
      # every process's lines in it.
      refute log =~ "[NervesHubLink.Extensions.Components]"
    end

    test "names the link type from the ARP hardware type without a DEVTYPE", %{
      opts: opts,
      dir: dir
    } do
      interface(dir, "ppp0", type: 512, address: "")
      interface(dir, "tun0", type: 65534, address: "")
      interface(dir, "can0", type: 280, address: "")

      models = Map.new(NetworkInterfaces.components(opts), &{&1.serial, &1.model})

      assert models["ppp0"] == "ppp"
      assert models["tun0"] == "raw_ip"
      assert models["can0"] == "type_280"
    end

    test "says unknown for a device without a driver", %{opts: opts, dir: dir} do
      interface(dir, "usb0", type: 1, address: "02:00:00:00:00:01")
      File.mkdir_p!(Path.join(dir, "usb0/device"))

      assert %{vendor: "unknown"} =
               Enum.find(NetworkInterfaces.components(opts), &(&1.serial == "usb0"))
    end

    test "leaves out the interfaces it is told to ignore, and lo only by default", %{opts: opts} do
      serials = &Enum.map(NetworkInterfaces.components(&1), fn c -> c.serial end)

      assert serials.(opts ++ [ignore: ["lo", "wg0"]]) == ["eth0", "wlan0", "wwan0"]
      assert serials.(opts ++ [ignore: []]) == ["eth0", "lo", "wg0", "wlan0", "wwan0"]
    end

    test "leaves addresses out when the interface list can't be had", %{opts: opts} do
      opts = Keyword.put(opts, :getifaddrs, fn -> {:error, :enotsup} end)

      [eth0 | _] = NetworkInterfaces.components(opts)

      assert eth0.state == %{"operstate" => "up", "mac_address" => "b8:27:eb:12:34:56"}
    end

    test "is empty without a /sys/class/net", %{opts: opts, tmp_dir: dir} do
      opts = Keyword.put(opts, :sys_class_net, Path.join(dir, "missing"))

      assert NetworkInterfaces.components(opts) == []
      assert NetworkInterfaces.readings(opts) == []
    end
  end

  describe "readings/1" do
    test "are each interface's totals since boot", %{opts: opts} do
      assert NetworkInterfaces.readings(opts) == [
               {"net", "eth0", %{"bytes_received_total" => 1_000, "bytes_sent_total" => 2_000}},
               {"net", "wg0", %{"bytes_received_total" => 7, "bytes_sent_total" => 8}},
               {"net", "wlan0", %{"bytes_received_total" => 3_000, "bytes_sent_total" => 4_000}},
               {"net", "wwan0",
                %{"bytes_received_total" => 5_000_000_000, "bytes_sent_total" => 6_000}}
             ]
    end

    test "leave out an interface without counters", %{opts: opts, dir: dir} do
      File.rm_rf!(Path.join(dir, "wg0/statistics"))

      refute Enum.any?(NetworkInterfaces.readings(opts), &match?({_, "wg0", _}, &1))
    end
  end

  defp interface(dir, name, attrs) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.join(path, "statistics"))

    File.write!(Path.join(path, "type"), "#{attrs[:type]}\n")
    File.write!(Path.join(path, "address"), "#{attrs[:address]}\n")
    File.write!(Path.join(path, "operstate"), "#{attrs[:operstate] || "up"}\n")
    File.write!(Path.join(path, "uevent"), "#{attrs[:uevent] || "INTERFACE=#{name}"}\n")

    if attrs[:rx], do: File.write!(Path.join(path, "statistics/rx_bytes"), "#{attrs[:rx]}\n")
    if attrs[:tx], do: File.write!(Path.join(path, "statistics/tx_bytes"), "#{attrs[:tx]}\n")
    if attrs[:wireless], do: File.mkdir_p!(Path.join(path, "wireless"))

    if driver = attrs[:driver] do
      drivers = Path.join([Path.dirname(dir), "drivers", driver])
      File.mkdir_p!(drivers)
      File.mkdir_p!(Path.join(path, "device"))
      File.ln_s!(drivers, Path.join(path, "device/driver"))
    end
  end

  defp ifaddrs() do
    [
      {~c"lo", [flags: [:up, :loopback], addr: {127, 0, 0, 1}]},
      {~c"eth0",
       [
         flags: [:up, :broadcast, :running, :multicast],
         addr: {0xFE80, 0, 0, 0, 0xBA27, 0xEBFF, 0xFE12, 0x3456},
         addr: {192, 168, 1, 23},
         netmask: {255, 255, 255, 0},
         addr: {0x2001, 0xDB8, 0, 0, 0, 0, 0, 0x23},
         hwaddr: [0xB8, 0x27, 0xEB, 0x12, 0x34, 0x56]
       ]},
      {~c"wg0", [flags: [:up, :pointtopoint, :running], addr: {10, 8, 0, 2}]}
    ]
  end
end
