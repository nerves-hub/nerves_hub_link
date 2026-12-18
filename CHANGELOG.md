# Changelog

## [Unreleased]

* Added
  * Reports now name the update they are about. NervesHub sends an `update_id` with each update, which `NervesHubLink.Message.UpdateInfo` now carries, and the device sends it back with every progress and status report about that update, so NervesHub never applies a report about one update to another. While the device is working on an update, from taking it until it reboots, it also joins the device channel with `current_update_id`, alongside `currently_downloading_uuid`. `NervesHubLink.UpdateManager.current_update_id/1` returns it. Against a NervesHub that doesn't send an `update_id`, the device leaves it out and nothing changes. (#532)

* Changed
  * The websocket connection to NervesHub is now this library's own rather than [Slipstream](https://hex.pm/packages/slipstream)'s. `NervesHubLink.Connection` speaks the Phoenix channel protocol over `Mint.WebSocket` as a data structure the socket process drives, so there is one process holding the connection instead of two passing messages between them. A device build drops two applications, `slipstream` and `telemetry`, and the fixes we had been waiting on upstream - an upgrade response split across TCP segments, a frame that cannot be decoded taking the connection with it, no timeout on the upgrade response, a push that exits its caller - are handled here instead. The wire protocol is unchanged, so this is a client-side change only and a device talks to the same NervesHub as before. Two things are visible from outside: `c:NervesHubLink.Client.handle_error/1` now receives `{:upgrade_failure, %Mint.WebSocket.UpgradeFailureError{}}` where it previously received Slipstream's nested `{:error, {:upgrade_failure, %{reason: ...}}}`, and the undocumented `test_mode?` socket option is gone, since nothing in the library has a test mode any more.
  * `NervesHubLink.MsgPackSerializer` is now `NervesHubLink.Connection.Serializer.MsgPack`, alongside the JSON serializer it sits next to. Selecting it is unchanged - `config :nerves_hub_link, serializer: :msgpack` - so this only matters if you named the module directly.

* Fixed
  * A device that reconnected after installing an update, but before its reboot, had NervesHub abandon the update and count it as a failure. With a NervesHub that sends update IDs, the update is now kept until the device joins on the new firmware. (#532)
  * Rejoining the device channel after NervesHub closed it reused the join params from when the socket connected, so the rejoin could name an update that had since ended, or miss one that had started. It now says what is true at the rejoin. (#532)
  * A message whose topic or event is not a string is refused by the serializer rather than carried. It used to travel as far as being logged, and the log says it with string interpolation, which some of the types JSON allows do not survive - so a single malformed message cost the device its connection. Found by fuzzing the envelope: nothing was refused in any of the five positions.
  * A `ref` that arrives as a number is normalised to the string the connection stores, which the Msgpack serializer already did and the JSON one did not. Unnormalised, it matched nothing, so the reply it belonged to was dropped silently: a heartbeat answered with a numeric ref left the heartbeat outstanding, and the next one closed a perfectly good connection - once per interval, indefinitely. A ref that is neither a string nor a number is refused.
  * A restart of `NervesHubLink.UpdateManager` or `NervesHubLink.ArchiveManager` no longer takes the socket with it. They are siblings of the socket under a `:one_for_one` supervisor, so a restart of either leaves the socket running and briefly unable to reach the name, and the calls on the update and archive paths exited rather than reporting it - losing the connection over something local, which is then how the device found out. `NervesHubLink.start_update/1` answers `{:error, :unavailable}` when the manager cannot be asked, rather than spending a deployment slot on firmware nothing is in a position to apply.
  * `NervesHubLink.UploadFile` stops once its upload is done, instead of sitting idle for the life of the firmware - one leaked process per file an operator sent. An uploader that crashes is now reported as a failed upload rather than logged as an unknown message, and the socket stops holding a reference to it.
  * The disconnect alarm is raised through `NervesHubLink.Alarms` like every other alarm. Raising it directly meant that on a device built without the optional Alarmist dependency, every failed connection appended another copy to the default handler's list - growing without bound while the device was unreachable, and sent to NervesHub in every health report.
  * The socket and `NervesHubLink.Extensions` could deadlock, and both would then be restarted - the device losing its connection and its whole extensions tree at once. Extensions pushes messages back through the socket, and the socket asked Extensions what to offer with a synchronous call, so each could end up waiting on the other until both gave up on a call timeout. The window opened on every connection, because the socket joins the extensions topic and Extensions pushes `"<name>:attached"` straight back while NervesHub is sending its advertisement. The socket now asks for the offer and takes the answer as a message, so it never waits on Extensions.
  * Two paths deciding at once that the connection had gone - a failed write, and the heartbeat that noticed after it - each scheduled their own reconnect, so the device opened a connection and dropped it an instant later. Only one is scheduled now.
  * The firmware validation poll no longer outlives the connection it reports over. It used to fire while disconnected, fail to send, and clear itself, so NervesHub learnt about validated firmware only on the next reconnect and the log carried a warning that looked like a protocol fault.
  * A topic NervesHub closes normally is now joined again. Phoenix sends `phx_close` whenever a channel terminates normally, which a graceful shutdown or a rolling deploy does while the connection is still up, and the device was left sitting on a healthy socket with no device channel - taking no updates, reporting no status and accepting no commands, while `NervesHubLink.socket_connected?/1` still said it was connected. Nothing recovered it, because there was no disconnect to reconnect from. An error close was already rejoined; this is the same situation arrived at politely.
  * A device that hit the redirect limit while connecting now keeps trying rather than going quiet. Following a third redirect is still refused, but the device goes on retrying the URL it has at its usual backoff - previously it stopped connecting altogether, with no timer of any kind left running, and only a reboot brought it back.
  * A reply from NervesHub to one of the device's own pushes no longer takes the socket down. Phoenix sends a reply whenever a channel handler returns one, so any push the device makes can be answered, and only one answer - the extensions detach - means anything here. The rest raised a `FunctionClauseError` and the socket was restarted. A reply with a status other than `ok` or `error` is also kept as it arrived rather than reported as an error, since Phoenix lets a channel reply with any status it likes.
  * The websocket upgrade is now bounded by a timeout, 10 seconds by default. A server that accepted the TCP connection and then never answered the upgrade left the device waiting indefinitely, with the heartbeat that would otherwise have noticed not yet running. Configure it with `config :nerves_hub_link, upgrade_timeout_msec: 30_000`, or set it to `0` to wait forever as before.
  * A websocket frame the device cannot read - a reserved opcode, a text frame that is not valid UTF-8 - is now logged and dropped rather than being left unhandled.
  * Writes to the NervesHub socket are now bounded by a timeout, 30 seconds by default. A write that stalls - the server stops reading, so the send buffer never drains - used to block the connection indefinitely, and blocked the heartbeat that would otherwise have noticed the connection was dead, leaving the device believing it was connected until something rebooted it. The socket is now closed when the timeout trips and the ordinary reconnect takes over. Configure it with `config :nerves_hub_link, send_timeout_msec: 60_000`, or set it to `0` for the previous unbounded behaviour. See the [configuration guide](guides/configuration.md#bounding-socket-writes).
  * A push that fails because the connection is already down, or not up yet, is no longer taken for the cause of a disconnect. Running the disconnect handling for it rescheduled the reconnect, so anything pushing faster than the backoff - an update reporting its progress, a console, a script result - postponed the reconnect for as long as it kept going, and with the per-line logging extension attached the warning each failed push logged became the next push, holding the device offline at full CPU. A push made while the first connection was still upgrading scheduled a reconnect that outlived it, which then closed a healthy connection a backoff later. A reconnect that is already due now stands rather than being rescheduled one step further along the backoff, and a connection that succeeds drops any reconnect left over from establishing it.
  * Shared-secret headers are signed as the upgrade request is built, rather than at the moment the connection dropped, so what a device presents is signed for the attempt it is making. A device that lost its connection and then backed off for a minute used to send a signature a minute old and could be refused for it - the TODO that 2.13.1's fix carried.
  * A join whose write fails now schedules a reconnect. The join is the first thing written after an upgrade, so it is the write that finds a connection the server dropped in between - and nothing else reported it: no event arrives for a write that failed, and the heartbeat that would otherwise notice stops with the connection. The device stayed off the air until something rebooted it. `NervesHubLink.Connection` now answers a send that closed the connection with `{:disconnected, reason, connection}`, distinct from the `{:error, reason, connection}` of a send refused before anything was written, so a caller cannot mistake one for the other. Such a connection is no longer reported as up either: the alarm the failed write raised was cleared again a moment later, `c:NervesHubLink.Client.connected/0` was told the device was online, and the heartbeat and firmware validation timers were restarted over a connection that had gone - so the device claimed to be connected for the whole backoff.
  * Console messages are ignored unless `remote_iex` is on, an unset value counting as off the same way the check that decides whether to join the topic counts it. The setting stopped the device joining the console topic, which stops a NervesHub that waits to be joined but not whatever else may answer the socket: console messages sent regardless were acted on, starting an IEx shell and writing and deleting files under `data_path`.
  * A socket URL whose scheme is not `ws` or `wss` is refused rather than connected to without TLS. A host configured as `https://...` is now read as `wss://...`; anything else fails the connection instead of putting the shared-secret `x-nh-key` and `x-nh-signature` headers on the wire in clear.
  * A push from an extension no longer takes `NervesHubLink.Extensions` down when the socket is busy. Opening a connection happens inside the socket process, so a call into it during a reconnect can time out, and only `:noproc` was being caught.
  * Opening the connection is now bounded by a timeout, 10 seconds by default - the same budget the upgrade that follows it gets. `Mint` allows 30 seconds, and DNS, TCP and the TLS handshake all happen inside the socket process, so a host that accepts packets and then says nothing held every call into the socket for half a minute while callers waiting the default 5 seconds exited instead. Configure it with `config :nerves_hub_link, connect_timeout_msec: 30_000`, or set it to `0` to leave the timeout to `Mint`. See the [configuration guide](guides/configuration.md#bounding-the-connection).
  * A filename from NervesHub is refused unless it is a plain name. The console's file transfer joined it onto `data_path` and then deleted and wrote that path, so on a device with `remote_iex` enabled a `..` segment reached files outside the data directory: a `file-data/start` naming `../../etc/hosts` deleted that file. When NervesHub asked to be told how saving went, the refusal is reported as `file-data/error` rather than passed over in silence.
  * A timeout configured as something other than a non-negative integer is refused with a warning, and the library's default used instead. Slipstream's configuration schema refused one; nothing validated these without it, and `connect_timeout_msec`, `heartbeat_interval_msec`, `send_timeout_msec` and `upgrade_timeout_msec` are each read at their point of use as no bound at all when the value cannot be used - so a typo quietly turned off a keepalive, or a timeout that is there to stop a device sitting on a dead connection.
  * A redirect that carries no query of its own no longer drops the `vsn` parameter. `URI.merge/2` takes the query from the `Location` whenever it has a path, so a redirect to `/socket/websocket` left the next upgrade asking for no protocol version at all, and Phoenix read the device's V2 or Msgpack frames with its default V1 JSON serializer.

## [2.14.0] - 2026-11-18

* Added
  * The socket's websocket upgrade now sends `NHL/<version>` as its `User-Agent`, as firmware downloads already did, so a NervesHub that reads it can record which version of NervesHubLink each device runs. A `User-Agent` already set in the socket headers is left alone, and `NervesHubLink.Configurator.user_agent/0` returns the token for a custom configurator to send alongside its own headers. See [Identifying the library to NervesHub](guides/configuration.md#identifying-the-library-to-nerveshub). (#512)

* Changed
  * Bumped `slipstream` to 1.3.0, `nimble_options` to 1.2.0, and `mint_web_socket` to 1.0.6.

* Fixed
  * Public keys NervesHub sends for firmware or archive verification are now ignored unless the device asked for them when it connected, rather than replacing the keys configured on the device. A device that doesn't ask for keys keeps its own and logs a warning when it is sent some. (#510)

## [2.13.1] - 2026-11-05

* Fixed
  * Reconnects now refresh the shared-secret signature for any configurator, not just `NervesHubLink.Configurator.SharedSecret`. Custom configurators reused their first signature and were refused once it expired. (#505)

## [2.13.0] - 2026-10-29

* Potentially breaking
  * Firmware and archives that cannot be signature verified are now refused. `fwup` only checks a signature when it is given a public key, and a device with no `fwup_public_keys` configured that received none from NervesHub was applying firmware unverified, while logging that it could not be verified. It now refuses the update and reports `{:failed, ...}` to NervesHub so the refusal shows in the UI, and does so before `NervesHubLink.Client.update_available/1` is called, so your client is never asked to approve firmware that could not be checked. `NervesHubLink.ArchiveManager` refuses unsigned archives the same way. An empty key list from NervesHub no longer clears keys configured on the device. **If any of your devices have no keys configured and get none from NervesHub, they will stop taking updates until you configure some.** (#464)
  * The minimum supported Elixir version is now 1.15, following `vintage_net`. CI now covers up to Elixir 1.20.3 on OTP 29. (#432, #456)

* Added
  * Device-managed updates: a device can now ask NervesHub whether firmware is waiting for it and request it when the moment suits, rather than taking whatever its deployment group sends whenever it sends it. `NervesHubLink.check_for_update/1` reports what is waiting without fetching a firmware URL, because those are signed and time limited; `NervesHubLink.start_update/1` fetches one and applies it, reporting through your `NervesHubLink.Client` exactly as a deployment-driven update does. A device asking for firmware takes a slot in its deployment group's rollout pacing like any other update, and is answered with `{:error, {:busy, minutes}}` when there is no room. `NervesHubLink.update_mode/1` reports whether NervesHub is sending this device firmware automatically (`:automatic`), leaving it to ask (`:device_managed`), or sending none at all (`:off`), and `NervesHubLink.set_update_mode/2` moves between the first two once an operator has allowed it - see `NervesHubLink.managed_updates_allowed?/1`. The mode is held by NervesHub rather than on the device, so it survives a reboot without this library persisting anything. A device can never set `:off`, which would let it stop its own updates and leave nobody able to fix it remotely. See the [device-managed updates guide](guides/device_managed_updates.md). Requires a NervesHub that supports them; against an older server nothing changes and the device keeps taking updates as before. (#473)
  * `NervesHubLink.UpdateManager.PartsUpdater`, a new update strategy that downloads firmware to disk one part at a time and checks each part against the `partials_checksums` NervesHub sends in the update payload. A part that fails is downloaded again without discarding the parts before it, and a device that restarts mid-update resumes from the last part it verified rather than trusting the size of a partial file. The verified parts are streamed into `fwup` in order, so the firmware never needs to be on disk twice. It can also fetch several parts at once - set `max_concurrent_parts` above `1` to divide the parts still needed into that many contiguous ranges, each downloaded over its own connection. See the [configuration guide](guides/configuration.md#choosing-how-firmware-is-downloaded-and-applied) for how the update strategies compare. (#462)
  * `NervesHubLink.Message.UpdateInfo` now carries the `size`, `checksum` and `partials_checksums` that NervesHub sends alongside the firmware URL. They were previously dropped while parsing the update payload. (#462)
  * `NervesHubLink.Downloader` accepts a `:range_end` option, which pairs with `:resume_from_bytes` to download one slice of a file rather than everything from an offset onwards. (#462)
  * `NervesHubLink.Downloader` accepts a `:label` option, which is added to every line it logs. `NervesHubLink.UpdateManager.PartsUpdater` labels each of its downloads with the parts it is fetching, so the log can be followed when more than one is running. (#462)
  * `NervesHubLink.Extensions.ErrorReports`, a new extension that sends the device's exceptions, exits and explicit error reports to NervesHub, where they are grouped into issues you can resolve or mute. It picks up anything the runtime attaches a `crash_reason` to, so process crashes, GenServer terminations and failed tasks are reported without changing any application code, and `NervesHubLink.report_error/3` reports an error your code caught and handled. Reports collect from application start, so a crash during boot or while offline is still there to send, and go out in batches for the same reason log lines do. Off by default: name it in `extension_modules` to turn it on. See the [extensions guide](guides/extensions.md#error-reports). (#474)
  * `NervesHubLink.Extensions.Logging.Batched`, version 0.1.0 of the logging extension. It collects log lines from application start and sends a minute of them per message rather than a message per line, which is what stops a device losing most of what it writes to NervesHub's rate limit. It lives alongside the 0.0.1 extension, and naming `NervesHubLink.Extensions.Logging` registers both, so the device offers whichever version your NervesHub has. It also sends OTP reports, which 0.0.1 skips. See the [extensions guide](guides/extensions.md#sending-a-minute-at-a-time). (#470)
  * `NervesHubLink.Extensions.Logging`, a new extension that sends the device's log lines to NervesHub, where they are stored against the device and searchable. In early release and off by default: name it in `extension_modules` to turn it on. See the [extensions guide](guides/extensions.md#logging). (#303)
  * `NervesHubLink.Extensions.NetworkIdentity`, a new extension that reports the identities a device holds on networks other than NervesHub, such as an iroh endpoint id or a NetBird, Tailscale or WireGuard public key, so an operator can reach the device by another route. Point it at one or more modules implementing `NervesHubLink.Extensions.NetworkIdentity.Provider`; nothing is reported until you do. Identities are sent in full when the extension attaches, then the device checks its providers every `interval_minutes` and sends only what changed. See the [extensions guide](guides/extensions.md#network-identity). (#460)
  * `NervesHubLink.MsgPackSerializer`, an optional Msgpack serializer for the socket, which makes messages about 20% smaller than JSON, a saving that matters on metered connections. Add `{:msgpax, "~> 2.0"}` to your dependencies and set `config :nerves_hub_link, serializer: :msgpack`. JSON remains the default, and the device falls back to it with a warning if `msgpax` is missing. Requires a NervesHub that supports Msgpack: against one that doesn't, the device will fail to connect. See [Message serialization](guides/configuration.md#message-serialization). (#443)
  * SharedSecret authentication now recovers when the device clock is wrong. Signatures are only accepted within about 90 seconds of the server's time, and a new device often boots with its clock far off, which blocked its first connection until the clock caught up. When a connection fails, the `Date` header from the response is used as the signing time for the next attempt, unless the device clock has since moved past it.
  * `NervesHubLink.UpdateManager.Updater` has a new optional `c:NervesHubLink.UpdateManager.Updater.handle_progress/3` callback, through which every updater built on the base module reports progress. It is called on the module that started the update, so an updater that hands its work to `NervesHubLink.UpdateManager.PartsUpdater` or `NervesHubLink.UpdateManager.CachingUpdater` can change what they report, for example to show work of its own in the same progress bar. The default reports progress as before. (#500)
  * The default `c:NervesHubLink.Client.firmware_auto_revert_detected?/0` reads the active slot with `Nerves.Runtime.firmware_slots/0` when the installed `nerves_runtime` has it, as newer Nerves systems expect, falling back to the `nerves_fw_active` KV entry on older versions. (#442)
  * `NervesHubLink.UpdateManager.Updater` has a new optional `c:NervesHubLink.UpdateManager.Updater.handle_message/2` callback for messages an updater sends itself, and for exits that aren't from the download in `state.download`. Updaters built on the base module get an implementation that logs and carries on. (#462)
  * The connection processes are now supervised by a dedicated, reusable `NervesHubLink.Supervisor`. You can opt out of the automatic application start with `config :nerves_hub_link, start: :manual` and add `NervesHubLink.Supervisor` to your own supervision tree, optionally passing a pre-built config with `{NervesHubLink.Supervisor, config: my_config}`. The default (`start: :auto`) is unchanged and keeps building configuration from the application environment. See [Supervision](guides/configuration.md#supervision). (#467)

* Changed
  * An extension can now have more than one version implemented at once. Extensions are registered by name and version rather than by name alone, and the version offered on the join is the one that gets attached. (#468)
  * Extensions are now negotiated with the server rather than offered blind. NervesHub names the extensions it has and the versions of each in its `extensions:get` message, and the device offers back only what it also implements. An extension the server does not name, or names at a version this library does not have, is no longer offered. A server that does not send an advertisement is offered every extension, as before, so nothing changes against an older NervesHub. (#468)
  * The console channel join now carries only `console_version` and `device_api_version`. The firmware and device details it used to repeat are already sent on the device channel over the same socket, so NervesHub now receives them once per connect instead of twice. (#454)
  * A reboot requested from NervesHub now goes through `NervesHubLink.Client.reboot/0`, as the reboot after an update already did, rather than calling `Nerves.Runtime.reboot/0` directly. The default client behaves as before. (#453)
  * The configuration guide now explains how to enable TLS 1.3 and session tickets for the socket and the firmware downloader. No defaults changed. (#491)
  * Builds are now reproducible. The default `timestamp` in the `NervesHubLink.Extensions.Health.DeviceStatus` struct was evaluated at compile time, which baked the build time into the module. (#451)
  * The update path, socket and extensions are now covered by tests, taking coverage from 28.5% to 64.1%. (#453)
  * The minimum `mint` version is now 1.9.0, which fixes four advisories in earlier versions: GHSA-g586-ccqf-7x4r, GHSA-2p26-p43x-fhp8, GHSA-mjqx-c6f6-7rc2 and GHSA-2pg6-44cx-c49v. The previous `~> 1.2` requirement let a project resolve a vulnerable version.
  * Bumped `castore` to 1.0.22, `nerves_time` to 0.4.14, `mint` to 1.11.0, `plug_crypto` to 2.2.1, `alarmist` to 0.4.2, `nerves_runtime` to 0.13.13, `vintage_net` to 0.13.14, `extty` to 0.4.3, and the optional `expty` to 0.3.0.

* Fixed
  * `NervesHubLink.Downloader` no longer writes credentials to the log. Firmware URLs are signed, so the query string is one, and it was written out when resuming a download or following a redirect. It was also reported, along with anything configured as SSL options or proxy headers, in the crash report OTP writes when a download stops abnormally. The rest of the state is still reported, since that is what makes the report worth reading. (#462)
  * A download resumed from a partial file (`resume_from_bytes`) asked for the wrong byte range after a disconnect, because the retry offset was calculated relative to the interrupted request instead of the file. The bytes that came back were then appended in the wrong place, silently corrupting the firmware. This affected `NervesHubLink.UpdateManager.CachingUpdater` whenever a resumed download was interrupted a second time. (#462)
  * `NervesHubLink.UpdateManager.Updater` ignored the `{:stop, reason, state}` return that `c:NervesHubLink.UpdateManager.Updater.handle_downloader_message/2` documents, crashing the updater with a `CaseClauseError` instead of stopping it. (#462)
  * `NervesHubLink.UpdateManager.CachingUpdater` never cleared its cache when a resumed download was rejected, so a stale partial file could leave a device unable to update at all. The fix announced in 2.12.0 (#411) matched an error shape the downloader never sends. It now clears the cache on a 404 or a 416 (Range Not Satisfiable). (#461)
  * `NervesHubLink.UpdateManager.CachingUpdater` ignored the `cache_dir` set under the config key its documentation gives (`config :nerves_hub_link, NervesHubLink.UpdateManager.CachingUpdater, cache_dir: ...`) and always used `/data/nerves_hub_link/firmware`. (#452)
  * Looking up the socket's network interface could take the connection down when the connection process was busy or in an unexpected state. It now gives up after 500 ms and is treated as an unknown interface. (#453)
  * An unexpected reply when joining the extensions channel crashed the socket. It is now logged and dropped. (#453)
  * `NervesHubLink.Extensions.attach(:all)` raised, although it is documented to accept `:all`. (#453)

## [2.12.0] - 2026-05-11

* Added
  * HTTP options (including HTTP proxy) can now be passed through to `Mint.HTTP.connect/4` for both the WebSocket connection (`config :nerves_hub_link, socket: [http_opts: [...]]`) and the firmware downloader (`config :nerves_hub_link, downloader_http_opts: [...]`). The options are merged on top of the existing SSL config rather than replacing it. See the configuration guide for a proxy example.
  * Support resolving the network interface from Erlang's new `:socket` based sockets (#418)
  * `NervesHubLink.UpdateManager.CachingUpdater` now clears the cache directory when it sees a 404 during a partial-range download, allowing recovery from stale/invalid partial files (#411)
  * The `NervesHubLink.Downloader` now detects when an HTTP request finishes with fewer bytes than the advertised `content-length` and surfaces `:downloaded_content_length_mismatch` so the updater can retry instead of treating the download as complete. A warning is also logged if the downloaded length exceeds the content length (#411)

* Updated
  * `NervesHubLink.status/0,1` now defaults to dispatching to `NervesHubLink.UpdateManager` (it previously defaulted to `Socket`, which doesn't implement the call) (#412)
  * The minimum value for the downloader's worst-case timeout has been raised from 1 minute to 5 minutes so that small firmware/archive files aren't aborted prematurely on slower networks (#421)
  * `NervesHubLink.NetworkInterface.from_socket/1` now matches sockets by shape instead of relying on exact tuple structure, and falls back gracefully (with a warning) for unknown socket types instead of raising (#410)
  * When the connecting socket's network interface can't be determined yet, the retry now waits 60 seconds instead of 10 to avoid noisy polling (#410)
  * Bumped `castore` to 1.0.18, `jason` to 1.4.5, `nerves_time` to 0.4.10, and dev/test deps `bandit` (1.11.0) and `credo` (1.7.18)

## [2.11.1] - 2026-03-23

* Fixed
  * Archives can now be downloaded successfully again.

## [2.11.0] - 2026-03-17

* Added
  * The network interface used by `NervesHubLink.Socket` is now reported to NervesHub on connect. The `NervesHubLink.Downloader` interface is also reported during downloads to identify whether the two components use different interfaces.

## [2.10.2] - 2026-02-14

* Changed
  * Reverted change which changed the `:remote_iex_timeout` unit value in config to be specified in seconds again to retain backwards compatibility. If you didn't specify this config, the change had no effect.

## [2.10.1] - 2026-02-09

* Added
  * Support restoring the private key when using TPM for authentication.
  * Support separate SSL config for downloader.
  * Allow additional fwup arguments to be passed from configuration. Allows using `--unsafe` for example.

## [2.10.0] - 2026-01-08

This release shouldn't affect your setup unless you are doing fairly unusual connection config. A bunch of dependencies were also updated of course.

* Added
  * Add a local shell extension for establishing an interactive shell separate from the iex console.
  * Add logging that can help indicate clock issues for shared secret connections.
  * Execute support scripts under a Task.Supervisor.
  * Foundational support for multiple Sockets.

* Updated
  * Only set `:server_name_indication` if set in the config.
  * Follow redirects returned during connection. This allows setting up custom domains to be able to switch NervesHub providers.

## [2.9.0] - 2025-10-04

* Added
  * The way firmware updates are downloaded and installed has been improved to support recovery of downloads in the event of application crashes and device reboots. The default update strategy has been encapsulated in a new module called `NervesHubLink.UpdateManager.StreamingUpdater`, while the new optional caching updater strategy is implemented in `NervesHubLink.UpdateManager.CachingUpdater`. New update strategies can be added by implementing the `NervesHubLink.UpdateManager.Updater` behaviour. Please read the module documentation for more information.
  * The firmware update progress messages sent from Link to Hub have been improved to include more detailed information about the update process, including if the update was ignored, requesting it be rescheduled, or if an error occurred. These messages are backwards compatible with older versions of NervesHub.
  * You can now connect to NervesHub using your TPM module for key and cert storage. If your project uses the TPM Hex library we will automatically configure the websocket to use the TPM module for reading the key and cert. Please refer to the readme for more information on how to configure this feature.

* Updated
  * Alarms relating to disk mounts being almost (or completely) full can be ignored. Previously only `/` `:disk_almost_full` Alarms were ingored, but this can now be configured to include other mounts. Please refer to the Extensions guide for more information.
  * How NervesHubLinks checks for network availability has been improved to reduce blocking of GenServer messages. Previously `:inet.gethostbyname/1` was used, but under certain circumstances calls would take over 5 seconds, which would block calls to check on the status of the connection. Using `:gen_tcp.connect/4` allows for specifying a timeout, reducing the potential for the blocking of message processing.

## [2.8.1] - 2025-09-11

* Added
  * Send the firmwares validation status to NervesHub when the connection is established via an optional `Client.firmware_validated?/0` callback. A default implementation is provided, while supporting overriding with custom logic.
  * Poll for firmware validation changes and send an update to NervesHub when the firmware is validated.
  * Detect if a firmware revert has occurred and send this information to NervesHub when the connection is established. This is supported via an optional `Client.firmware_auto_revert_detected?/0` callback. A default implementation is provided, while supporting overriding with custom logic.
  * Custom `Client`s can now be implemented using `use NervesHubLink.Client`, eliminating the need to implement all `Client` behavior callbacks.

* Updated
  * Support for Elixir 1.13.x has been removed

## [2.8.0] - 2025-08-22

* Added
  * Add a client callback for when the device is connected (#312) (Thanks @amclain)
  * Enable per-message WebSocket compression via Mint extensions (#318)

* Updated
  * Don't create duplicate Disconnected alarms (#317)
  * Clear previous `CheckFailed` alarms before setting a new one (#317)
  * Support the use of `:alarm_handler` for health reports, removing the `Alarmist` requirement (#317)

* Fixed
  * SSL: `cacerts` no longer override `cacertfile` (#321) (Thanks @D4no0)

## [2.7.3] - 2025-04-15

* Fixed
  * Fix pattern match for :disksup.get_disk_data()

## [2.7.2] - 2025-03-28

* Fixed
  * Retrieve disk info differently based on OTP version
  * Emit a warning when trying to retrieve public certs through Erlang on < OTP 25

* Updated
  * Force whenwhere 0.1.2 to fix compatibility with OTP 24 and earlier

## [2.7.1] - 2025-03-26

* Fixed
  * Revert Backoff/Certificate move to fix breaking change

## [2.7.0] - 2025-03-19
**Invalid Release**

This release is now invalid, it contains unintended breaking changes to
`NervesHubLink.Certificate` and `NervesHubLink.Backoff`. Please use 2.7.1.

* Added
  * Improve how custom sets of metrics are defined (#279)
  * Optional network traffic metrics (#267)
  * [REUSE compliance](https://reuse.software/)

* Updated
  * Use Credo within the CI build to ensure code quality (#257)
  * Fix how download retry config is fetched (#280)
  * Update documentation structure (#281)
  * Require Alarmist when using alarms in the default health report (#263)

## [2.6.0] - 2024-12-03

This update includes Extensions, a mechanism to handle extensions on a device
for custom data and/or reporting outside the firmware update mechanism. These
are isolated from the socket as to not get in the way of potential firmware
updates and can be defined in external libs as well as this one by implementing
the `NervesHubLink.Extensions` behavior. Extensions are controlled by NervesHub
and can be adjusted at the product or device level for granular control.

* Added
  * Add support for Extensions using the Socket (#228)
    * Initial extensions supported are `NervesHubLink.Extensions.Health` and
      `NervesHubLink.Extensions.Geo`

* Updated
  * Bump device_api_version to 2.2.0; check README for details (#255)

## [2.5.2] - 2024-10-09

* Updated
  * Change to only configure if connecting (#229)

## [2.5.1] - 2024-08-09

* Updated
  * Fix issue causing shared secret authentications to fail until Erlang is able
    to catch the system time up. (#225)

## [2.5.0] - 2024-07-14

This latest release requires Elixir 1.13 or later.

* Added
  * Run a NervesHub script on device (#207)
* Updated
  * Simplify connection settings (#214)

## [2.4.0] - 2024-06-24

* Added
  * Configure heartbeat msec (#197)
  * Apply back pressure to downloader on slow updates (#202)
* Updated
  * Fix no match error when uploading files (#190)
  * Make shared secret auth the default (#176)
  * Archive public keys can default to fwup public keys if not configured (#187)

## [2.3.0] - 2024-05-11

* Added
  * check for network connectivity before connecting (#181)
* Updated
  * Log unknown messages from NervesHub
  * Clearer and more consistent logging

## [2.2.1] - 2024-04-19

* Added
  * New alarms via Erlang [`alarm_handler`](https://www.erlang.org/doc/man/alarm_handler)
  that can be monitored directly or via libraries such as [`:alarmist`](https://hex.pm/packages/alarmist)
    * `NervesHubLink.Disconnected`
    * `NervesHubLink.UpdateInProgress`
  * [NervesTime](https://hex.pm/packages/nerves_time) has been added as a dependency.
  * Download current firmware public keys on device connection. If no public firmware signing keys are defined in your config, NervesHubLink will request them from NervesHub when establishing a connection.

* Updated
  * `:public_key` CA certificates are used by default. If [CAStore](https://hex.pm/packages/castore) is included in your project it will be preferred.

## [2.2.0] - 2024-03-18

This update includes Archives, which is an extra fwup file that is downloaded as part
of a deployment. This allows you to send an update for something smaller than the whole
firmware. Archives are validated with separate public keys for safety.

* Added
  * Archive downloading and processing for extra packages

## [2.1.1] - 2024-02-05

* Fixed
  * `UploadFile` stream changed to be backwards compatible with Elixir 1.16 and older

## [2.1.0] - 2024-02-05

This update should be relatively safe and backwards compatible. It introduces some
new features with NervesHub including Pre-shared key authentication and file
upload/download ability through the console change. If you were previously
relying on `NervesHubLink.Connection` functions then you will need to review
and update your code to use `NervesHubLink` connection functions instead.

* Removed
  * `NervesHubLink.Connection` was removed in favor is using the connection
    state of the socket instead.

* Added
  * Use the console channel to save files to the device (#131)
  * Send a file to an attached NervesHub web console (#130)
  * Pre-shared key authentication as an alternative to certificate authentication

* Updated
  * Default SNI from host if none specified
  * Default to CAStore when no `:ca_certs` are provided

## [2.0.0] - 2023-08-22

The new release of NervesHubLink starts adding new features from NervesHub 2.0, such as identifying the device you have open in NervesHub and hooks to help prevent a thundering herd of device reconnects. It also cleans up the code base a bit by removing unused packages. Make sure to run mix deps.unlock --unused after updating to keep your lock file up to date.

* Removed
  * NervesHubCLI and NervesHubCAStore as dependencies
  * NervesHubLinkCommon as dependencies, it was merged into this repo

* Added
  * Identify callback from NervesHub, a new message from the server that
    will let you blink an LED or anything else that will help you identify
    the device you're looking at is the one you have open in NervesHub.
  * Add a client callback for changing the backoff timeouts on reconnects
    (#128)

## [1.4.1] - 2023-05-26

* Added
  * Expose `NervesHubLink.console_active?` for checking active IEx sessions (#123)
  * Improvements for Elixir 1.15 and OTP 26

* Fixed
  * Stops IEx process with `:normal` instead of causing a crash (#121)

## [1.4.0] - 2022-10-07

* Fixed
  * Default to TLS 1.2 for all connections. This fixes issues if TLS 1.3 is
    used or attempted. See [NervesHubWeb: Potential SSL Issues](https://github.com/nerves-hub/nerves_hub_web#potential-ssl-issues)
    for more information.

## [1.3.0] - 2022-09-06

* Fixed
  * Use `Slipstream.push/5` for safe publishing
  * Don't apply update by default if the UUID is the same

## [1.2.0] - 2022-05-13

* `:nerves_hub_link_common 0.4.0`

* Removed
  * Elixir 1.10 is no longer supported. This matches the minimum version of
    `nerves_hub_link_common` which is Elixir 1.11

* Fixed
  * Allow for `:slipstream ~> 1.0`

## [1.1.0] - 2021-12-09

* Removed
  * Elixir 1.8 and 1.9 are no longer supported. These hadn't been tested on CI
    and were removed when we started testing Elixir 1.13.

* Added
  * Retry timeouts are now being set on Slipstream via the
    `:reconnect_after_msec` parameter.  The timeouts start at 1 second and
    double up to 60 seconds plus a random amount of jitter. Previously the
    timeouts started under a second and maxed out at 5 seconds without jitter.
    These timeouts were chosen to reduce the load on NervesHub servers when
    large numbers of devices disconnect. They can be overridden.

## [1.0.1] - 2021-11-16

* Fixed
  * A crash in the remote console would occur if a window resize message was received
    before the IEx process was started

## [1.0.0] - 2021-10-25

This release only bumps the version number. It doesn't have any code changes.

## [0.13.1] - 2021-10-19

* Fixed
  * `NervesHubLink.reconnect/0` no longer times out and instead disconnects
    the socket forcing the reconnection logic

## [0.13.0] - 2021-10-01

### Potentially Breaking

* Added
  * Switch the websocket client to the [Slipstream](https://github.com/NFIBrokerage/slipstream)
    library for communication with NervesHub. There are no API changes. This should only be
    a change to the internals, but you may notice timing differences especially around retries.

## [0.12.1] - 2021-08-19

* Added
  * `NervesHubLink.reconnect/0` to force reconnection of the socket and channels

## 0.12.0

* fwup 1.0.0

* Enhancements
  * added `:fwup_env` option to the Configurator to support
    environment variables which are needed in `fwup`

## 0.11.0

* Breaking Changes
  * This release includes a change to how CA certificates are used in the connection
    to NervesHub. If you are connecting to the publicly hosted https://nerves-hub.org,
    then no changes are required.
    If you are manually supplying `:ca_certs` config value to connect to another instance
    of NervesHub, then you will need to update you config following the instructions of
    [CA Certificates](https://hexdocs.pm/nerves_hub_link/readme.html#ca-certificates) in the README.

## 0.10.2

* Fixes
  * Fix issue that allowed unresolved atom keys in `:fwup_public_keys`
    config which would break firmware updates by failing to validate
    the public key
  * Add missing dependency on `:inets`

## 0.10.1

* Fixes
  * Fix typo that would cause the device to fail to reboot after applying
    an update

## 0.10.0

* `nerves_hub_link_common 0.2.0`

* Potential Breaking Changes
  * This enforces the update data structure exchanged between device and server
    and is mostly internal. However, if you implement your own `NervesHubLink.Client`
    behavior, then you will need to your `NervesHubLink.Client.update_available/1` to
    accept a `%NervesHubLink.Message.UpdateInfo{}` struct as the parameter
    instead of a map with string keys which was used until this point.

* Enhancements
  * Report API version to NervesHub. While there's currently only one version of
    the Device API, this is anticipation that we may want to change it in the future.
  * On reconnect, notify NervesHub of firmware currently being downloaded so
    that NervesHub can differentiate failed firmware updates from network hiccups.
  * Allow devices to implement their own reboot logic by implementing the
    `NervesHubLink.Client.reboot/0` callback

* Fixes
  * Check `firmware_url` is valid before attempting update

## 0.9.4

* Enhancements
  * Supports resuming failed downloads by offloading the responsibility of downloading
  and applying updates to a new package: `nerves_hub_link_common`

## v0.9.3

* Fixes
  * Fixes misleading default error message report
  * Ensures `:nerves_key` is started before use to deal with optional dependency
  start order bug

## v0.9.2

* Enhancements
  * Supports incoming `window_size` message from web channel to change the TTY size

## v0.9.1

* Enhancements
  * Send fwup version to server when connecting. This is required If you are using patchable firmware updates.

## v0.9.0

This release supports the new NervesHub console terminal. After upgrading,
remote sessions should look almost the same as `ssh`-based ones: tab-completion,
colors, and commandline history work as expected now.

## v0.8.2

* Bug Fixes
  * Fixes a broken call to `handle_fwup_message` on fwup success (thanks @bmteller! :heart:)

## v0.8.1

* Enhancements
  * Flatten console data being sent to NervesHub
  * Log all fwup progress percentage messages

## v0.8.0

* `nerves_hub_cli -> 0.10.0` - This decouples the CLI from the deprecated `:nerves_hub`
lib and frees this lib to do the same. If you are setting `:nerves_hub, org: org` in
your config, compilation will fail until you change it to use this lib key:

```elixir
config :nerves_hub_link, org: org
```
* `nerves_hub_user_api -> 0.6.0`

* Enhancements
  * Updates example app
  * Cleanup and structural changes
  * The default NervesHub certificates are no longer stored in the `priv` directory so
  if you're not using them, they won't be included.

* Fixes
  * Fixes an issue where a device may get an update message from the server while
  performing an update which would cause things to crash.
  * decouples `:nerves_hub` config values - see note above

## v0.7.6

Various cleanup and structure changes

* Enhancements
  * Add `Configurator` behavior - Gives the user a chance to do some configuration at runtime
  * `:nerves_key` as optional dep

## v0.7.5

* Bug fixes
  * Check NervesKey is provisioned before attempting to use it

## v0.7.4

* Enhancements
  * Rename to `NervesHubDevice`
  * Remove `HTTP` support to use channels exclusively
  * Reorganize as a an `Application` and remove ability to start a supervisor separately
  * Support using `NervesKey` via a configuration flag

## v0.7.3

* Bug fixes
  * Fix a NervesHub remote console issue due to missing `:io_request` handling

* Enhancements
  * Add support for querying the NervesHub connection state so that this is
    easier to plug into Erlang's heart callback. This makes it possible to have
    a device automatically reboot if it can't reach NervesHub for a long
    time as a last ditch attempt at recovery. This has to be hooked up.

## v0.7.2

* Enhancements
  * Report firmware update progress so it can be monitored on NervesHub.

## v0.7.1

* Bug fixes
  * Handle firmware download connection timeout to fail more quickly when
    connections fail

## v0.7.0

* New features
  * Support remote IEx access from authorized NervesHub users, but only if
    enabled. To enable, add `config :nerves_hub, remote_iex: true` to your
    `config.exs`

## v0.6.0

* New features
  * Support remote reboot request from NervesHub

* Bug fixes
  * Fix decoding of private key from KV

## v0.5.1

* Bug fixes
  * Increased download hang timeout to deal with slow networks and <1 minute
    long hiccups
  * Fixed naming collision with a named process

## v0.5.0

* Enhancements
  * nerves_hub_cli: Bump to v0.7.0
  * The Phoenix Channel connection no longer uses the topic `firmware:firmware_uuid`
    and instead connects to the topic `device`.

## v0.4.0

This release has backwards incompatible changes so please read carefully.

The configuration key for firmware signing keys has changed from `:public_keys`
to `:fwup_public_keys`.

If you are not using nerves-hub.org for your NervesHub server, the configuration
keys for specifying the device endpoint for the server have changed. Look for
`:device_api_host` and `:device_api_port` in the documentation and example for
setting these.

* Enhancements
  * All firmware metadata is now passed up to the NervesHub. This will make it
    possible for the server to make decisions on firmware that has been loaded
    outside of NervesHub or old firmware that has been unloaded from NervesHub.
  * Code cleanup and refactoring throughout. More passes are planned.

## v0.3.0

* Enhancements
  * Add uuid and dn to http headers for polling requests

* Bug fixes
  * Fix crash when no updates were available

## v0.2.1

* Bug fixes
  * Use CA certificates from `:nerves_hub` instead of `:nerves_hub_core`.

## v0.2.0

* Enhancements
  * Updated docs.
  * Added support for [NervesKey](https://github.com/nerves-hub/nerves_key).
  * Added support for performing conditional updates.
  * Include `fwup` elixir dependency for interfacing with `fwup`.
  * Update deps and code to make it possible to run on host for testing.
  * Automatically call `NervesHub.connect()` instead of requiring it to be specified.
  * Improved error handling and reporting.

## v0.1.0

Initial release
