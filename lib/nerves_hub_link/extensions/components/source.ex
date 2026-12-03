# SPDX-FileCopyrightText: 2026 Lars Wikman
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.Source do
  @moduledoc """
  Behaviour for a part of the component set that NervesHubLink keeps up to
  date by asking, rather than being told.

  Your application tells the extension about its own components with
  `NervesHubLink.Extensions.Components.set_components/1`, or answers from its
  client. A source is for components the device can look up for itself, such
  as its network interfaces. NervesHubLink asks each source for its components
  and readings every `sources_interval_seconds` (60 by default), and again
  whenever NervesHub asks for the set.

  A source's components are kept apart from the application's set:
  `set_components/1` and the client's answer replace the application's set and
  leave the sources' alone. They are sent together, in one snapshot.

  ## Choosing the sources

  The default is `[NervesHubLink.Extensions.Components.NetworkInterfaces]`.
  Each entry is a module, or `{module, opts}`, and `opts` is passed to its
  callbacks:

      config :nerves_hub_link,
        components: [
          sources: [
            {NervesHubLink.Extensions.Components.NetworkInterfaces, ignore: ["lo", "usb0"]},
            MyApp.BatterySource
          ]
        ]

  The list replaces the default, so `sources: []` reports no network
  interfaces.

  ## Overriding how a source describes a component

  When the application's set has a component with the same `namespace` and
  `serial` as a source's, the application's is sent in its place. Readings
  and state the source reports for that component still go with it, merged
  with any state the application reports for it. So an application that
  knows its modem can give its make, model and name, and keep the traffic
  readings `NervesHubLink.Extensions.Components.NetworkInterfaces` takes for
  `wwan0`:

      NervesHubLink.Extensions.Components.put_component(%{
        namespace: "net",
        serial: "wwan0",
        vendor: "quectel",
        model: "EC25",
        name: "Cellular modem"
      })

  ## Writing one

      defmodule MyApp.BatterySource do
        @behaviour NervesHubLink.Extensions.Components.Source

        @impl NervesHubLink.Extensions.Components.Source
        def components(_opts) do
          [%{namespace: "custom", vendor: "myapp", model: "battery", serial: "main"}]
        end

        @impl NervesHubLink.Extensions.Components.Source
        def readings(_opts) do
          [{"custom", "main", %{battery: MyApp.Battery.percent()}}]
        end
      end

  Both callbacks run in NervesHubLink's process for sources, one source after
  another, so they should be quick. One that raises is logged, and costs that
  source's answer for that round and no other source's.
  """

  alias NervesHubLink.Extensions.Components.Component

  @doc """
  The components this source has now, as
  `NervesHubLink.Extensions.Components.set_components/1` takes them.

  The answer replaces what the source said last time, so a component the
  source no longer lists leaves the set. A `state` given here is merged into
  the component's state, and a state name the source gave last time and
  doesn't now is taken out of it.
  """
  @callback components(opts :: keyword()) :: [Component.input()]

  @doc """
  What the source's components measure now, as `{namespace, serial, readings}`.

  Readings are only taken while they can be sent, with the device connected
  and the extension attached. A component's are only sent when they differ
  from the last ones sent for it, so a counter that hasn't moved costs
  nothing. Optional.
  """
  @callback readings(opts :: keyword()) :: [
              {namespace :: String.t(), serial :: String.t(), readings :: map()}
            ]

  @optional_callbacks readings: 1
end
