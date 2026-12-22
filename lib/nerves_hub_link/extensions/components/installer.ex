# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.Installer do
  @moduledoc """
  Behaviour for installing what a release wants on the device's components.

  A deployment release can carry an artifact for a component model alongside
  the device's firmware: a microcontroller's firmware, a Zigbee node's OTA
  image, a container's image. NervesHub sends the device the list its release
  carries, and NervesHubLink hands the installer what is left to do on this
  device's components. The installer decides the order, does the work, and
  reports how each component went.

  ## Choosing the installer

  By default the installer is your `NervesHubLink.Client`, and
  `c:NervesHubLink.Client.components_updates_available/1` is called:

      defmodule MyApp.NervesHubLinkClient do
        use NervesHubLink.Client

        @impl NervesHubLink.Client
        def components_updates_available(updates) do
          MyApp.ComponentUpdater.run(updates)
        end
      end

  To install from somewhere else, set `installer` to a module implementing
  this behaviour:

      config :nerves_hub_link,
        components: [installer: MyApp.ComponentUpdater]

  or to an MFA, which is called with the updates appended to its arguments:

      config :nerves_hub_link,
        components: [installer: {MyApp.ComponentUpdater, :run, [:fast]}]

  ## When it is called

  Every time NervesHub sends the list (when the device joins, when its group
  gets a release that keeps the firmware, and when a person retries a
  component from the web UI). Again when the device's components change which
  of them need an update: a list that came before your refresher had set the
  components, a component added or taken away, or one now reporting the
  version. And when the device starts updating its own firmware, with `[]`.

  Each call is everything left to do, never a change: one
  `NervesHubLink.Extensions.Components.Update` per artifact, each naming the
  components that need it in `serials`. Compare it with what the installer is
  already doing:

    * An `update_id` it is already working on is the same update, sent again.
      Carry on, and use the new `url` if the old one has expired.
    * An `update_id` that is no longer in the list has nothing left to start.
      Stop any component that hasn't started installing. If the artifact left
      the release, or the device is updating its firmware, NervesHubLink has
      already reported it `failed` with `cancelled`. If its components have
      only left the device, nothing is reported, and the update is in the list
      again when one comes back.
    * A component that has started installing finishes and reports as usual,
      whatever the list says, and so do its retries if the install fails:
      leaving one half flashed is worse than finishing it.
    * A serial no longer in its update's `serials` has left the device, or
      already reports the version. Leave it be while it's gone. Nothing is
      reported for it, and if it comes back it is in `serials` again: carry
      on where it was, as a Zigbee node that rejoins or a USB device that
      re-enumerates should.

  Calls come one at a time, so start the work and return: a slow installer
  only holds up the next list. A list that arrives while it is still running
  replaces any that were waiting. Each call is made from a new
  process that ends when it returns, so hand the work to a process your
  application supervises, rather than have it answer the caller.

  ## Reporting

  Report each component with
  `NervesHubLink.Extensions.Components.report_update_status/4` as it moves
  on: `:queued`, `:waiting`, `:downloading`, `:installing`, then `:installed`,
  or `:retrying` and finally `:failed`. Report `:installing` before writing
  anything to a component, and don't install if it returns
  `{:error, :cancelled}`: the artifact left the list, or the device started a
  firmware update, after the work was planned.

  After `:installed`, report the component's new version in its `versions`
  with `NervesHubLink.Extensions.Components.put_component/1` or
  `NervesHubLink.Extensions.Components.set_components/1`. The next snapshot is
  how NervesHub confirms the update took.

  Check each component can take the artifact first: that it really is that
  model, and that the device can install the format (a Zigbee node's OTA image
  type, a container's platform). Report one that can't as `:failed` with
  `reason: :not_applicable`, and don't retry it.

  ## Retrying

  The device retries, not NervesHub. Report each failure it will try again
  as `:retrying`, with `reason:` and `attempt:`, and wait longer between each
  try, so a fleet doesn't hammer a download that is failing for all of it.
  Once it gives up, report `:failed` and never try that `update_id` on that
  component again. A person can retry it from the web UI, which sends the
  artifact again under a new `update_id`.

  ## After a restart

  NervesHubLink forgets its updates when the device restarts, and NervesHub
  sends the list again when the device joins. Report where each update the
  device hadn't finished stands, and retry one that can't carry on, or report
  it `:failed` with `reason: :interrupted`.
  """

  alias NervesHubLink.Extensions.Components.Update

  @doc """
  Take the updates still to do on this device's components.

  Return `:ok`, or `:unsupported` for a device that can't install anything,
  and every component named is reported `failed` with `not_applicable`.
  """
  @callback updates_available(updates :: [Update.t()]) :: :ok | :unsupported
end
