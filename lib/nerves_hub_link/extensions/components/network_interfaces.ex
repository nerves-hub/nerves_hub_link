# SPDX-FileCopyrightText: 2026 Lars Wikman
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.NetworkInterfaces do
  @moduledoc """
  The device's network interfaces, as components, with how much each has sent
  and received.

  The default `NervesHubLink.Extensions.Components.Source`. Each interface in
  `/sys/class/net`, other than `lo`, is a component in the `net` namespace:

  | Field | What it holds | For example |
  | --- | --- | --- |
  | `serial`, `name` | The interface's name | `wlan0` |
  | `vendor` | The kernel driver behind it, or `virtual` for an interface with no device, such as WireGuard | `brcmfmac` |
  | `model` | The kind of link | `ethernet`, `wifi`, `wwan`, `ppp`, `raw_ip`, `bridge` |

  Its state, which NervesHub shows with the component and keeps the history of:

    * `operstate` - what the kernel says of the link: `up`, `down`,
      `dormant`, or `unknown` for links like PPP and WireGuard that don't say.
    * `mac_address` - left out for an interface without one.
    * `ipv4_address`, `ipv6_address` - the first address of each, and for IPv6
      the first that isn't link-local. Left out while there is none.

  And its readings, taken every `sources_interval_seconds`:

    * `bytes_received_total`, `bytes_sent_total` - what the interface has
      received and sent since the device booted. They are totals rather than
      amounts per interval, so a reading NervesHub never got loses nothing:
      the next one includes it.

  The interface's name is its `serial` rather than its MAC address because
  names are what stay the same on a Nerves device. Wi-Fi and USB gadget
  interfaces can be given a new MAC address at every boot, and each would show
  up as a new component.

  The name `net` isn't one of the namespaces NervesHub has a convention for
  yet.

  ## Options

    * `:ignore` - interface names to leave out. Defaults to `["lo"]`, and
      replacing it means listing `lo` too if you don't want it.

  ## Changing what is reported

  See `NervesHubLink.Extensions.Components.Source` for leaving this source
  out, giving it options, and describing an interface yourself while keeping
  its readings. To report a different selection, write a source that calls
  `components/1` and `readings/1` and filters what they return.
  """

  @behaviour NervesHubLink.Extensions.Components.Source

  import Bitwise, only: [band: 2]

  @namespace "net"

  # ARPHRD_* from include/uapi/linux/if_arp.h. Raw IP is ARPHRD_NONE, which is
  # what WireGuard, tun and QMI modems in raw IP mode use.
  @link_types %{
    1 => "ethernet",
    512 => "ppp",
    768 => "ipip",
    772 => "loopback",
    776 => "sit",
    65534 => "raw_ip"
  }

  @impl NervesHubLink.Extensions.Components.Source
  def components(opts) do
    dir = sys_class_net(opts)
    addresses = ip_addresses(opts)

    for name <- interfaces(dir, opts) do
      path = Path.join(dir, name)

      %{
        namespace: @namespace,
        vendor: vendor(path),
        model: model(path),
        serial: name,
        name: name,
        state: state(path, Map.get(addresses, name, []))
      }
    end
  end

  @impl NervesHubLink.Extensions.Components.Source
  def readings(opts) do
    dir = sys_class_net(opts)

    for name <- interfaces(dir, opts),
        readings = counters(Path.join(dir, name)),
        map_size(readings) > 0 do
      {@namespace, name, readings}
    end
  end

  # Where to read interfaces from. Only tests point it anywhere else.
  defp sys_class_net(opts), do: Keyword.get(opts, :sys_class_net, "/sys/class/net")

  defp interfaces(dir, opts) do
    ignore = Keyword.get(opts, :ignore, ["lo"])

    case File.ls(dir) do
      {:ok, names} -> names |> Enum.reject(&(&1 in ignore)) |> Enum.sort()
      # Not Linux, or no sysfs: a host build, or a container without it.
      {:error, _reason} -> []
    end
  end

  defp vendor(path) do
    cond do
      not File.exists?(Path.join(path, "device")) -> "virtual"
      driver = link_name(Path.join(path, "device/driver")) -> driver
      true -> "unknown"
    end
  end

  defp model(path) do
    devtype = uevent(path)["DEVTYPE"]

    cond do
      File.dir?(Path.join(path, "wireless")) or devtype == "wlan" -> "wifi"
      devtype -> devtype
      type = read_integer(Path.join(path, "type")) -> Map.get(@link_types, type, "type_#{type}")
      true -> "unknown"
    end
  end

  defp state(path, addresses) do
    %{
      "operstate" => read(Path.join(path, "operstate")),
      "mac_address" => mac_address(path),
      "ipv4_address" => Enum.find_value(addresses, &ipv4/1),
      "ipv6_address" => Enum.find_value(addresses, &ipv6/1)
    }
    |> Map.reject(fn {_name, value} -> value in [nil, ""] end)
  end

  defp mac_address(path) do
    case read(Path.join(path, "address")) do
      "00:00:00:00:00:00" -> nil
      address -> address
    end
  end

  defp counters(path) do
    %{
      "bytes_received_total" => read_integer(Path.join(path, "statistics/rx_bytes")),
      "bytes_sent_total" => read_integer(Path.join(path, "statistics/tx_bytes"))
    }
    |> Map.reject(fn {_name, value} -> is_nil(value) end)
  end

  defp uevent(path) do
    case read(Path.join(path, "uevent")) do
      nil ->
        %{}

      contents ->
        for line <- String.split(contents, "\n"),
            [key, value] <- [String.split(line, "=", parts: 2)],
            into: %{},
            do: {key, value}
    end
  end

  defp link_name(path) do
    case File.read_link(path) do
      {:ok, target} -> Path.basename(target)
      {:error, _reason} -> nil
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, contents} -> String.trim(contents)
      {:error, _reason} -> nil
    end
  end

  defp read_integer(path) do
    with contents when is_binary(contents) <- read(path),
         {integer, ""} <- Integer.parse(contents) do
      integer
    else
      _ -> nil
    end
  end

  defp ip_addresses(opts) do
    getifaddrs = Keyword.get(opts, :getifaddrs, &:inet.getifaddrs/0)

    case getifaddrs.() do
      {:ok, interfaces} ->
        Map.new(interfaces, fn {name, info} ->
          {to_string(name), for({:addr, address} <- info, do: address)}
        end)

      {:error, _reason} ->
        %{}
    end
  end

  defp ipv4({_, _, _, _} = address), do: address |> :inet.ntoa() |> to_string()
  defp ipv4(_address), do: nil

  # fe80::/10 is link-local: every IPv6 interface has one, and it says nothing
  # about how the device is reached.
  defp ipv6({first, _, _, _, _, _, _, _}) when band(first, 0xFFC0) == 0xFE80, do: nil
  defp ipv6({_, _, _, _, _, _, _, _} = address), do: address |> :inet.ntoa() |> to_string()
  defp ipv6(_address), do: nil
end
