# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Socket.Credentials do
  @moduledoc false

  # Keeps the socket's credentials usable.
  #
  # The socket checks them before each connection attempt, which is quick, and
  # won't dial with ones it can see are unusable: a handshake with them can only
  # fail, and the server can't tell which device it was. They're built again
  # when the check refuses them, and when they fail in the handshake, since the
  # check can't see every bad credential. Until they're usable it waits out the
  # reconnect backoff between builds.
  #
  # Building them runs the configurator, and telling the client they didn't
  # work runs the app's callback. Both talk to hardware that may be the reason
  # they're being built again, so either can be slow or hang. They run in a task,
  # one at a time, and the socket goes on answering calls meanwhile. A task that
  # takes longer than @build_timeout is stopped, and counts as an attempt that
  # failed.
  #
  # The functions called around a connection attempt return `{:ok, socket}`
  # when it may dial now, or `{:wait, socket}` when a build or the retry timer
  # will say when.

  import Slipstream.Socket, only: [assign: 2]

  alias NervesHubLink.Alarms
  alias NervesHubLink.Client
  alias NervesHubLink.Configurator
  alias NervesHubLink.Socket

  require Logger

  @task_supervisor NervesHubLink.CredentialsTaskSupervisor

  @build_timeout :timer.seconds(30)

  @type result() :: {:ok, Slipstream.Socket.t()} | {:wait, Slipstream.Socket.t()}

  @spec init(Slipstream.Socket.t()) :: Slipstream.Socket.t()
  def init(socket) do
    assign(socket,
      credential_failures: 0,
      credentials_timer: nil,
      credentials_build: nil,
      credentials_report: nil
    )
  end

  # Failures are counted in a row, so they start again once the device connects.
  @spec connected(Slipstream.Socket.t()) :: Slipstream.Socket.t()
  def connected(socket), do: assign(socket, credential_failures: 0, credentials_report: nil)

  # Before a connection attempt.
  @spec check(Slipstream.Socket.t()) :: result()
  def check(%{assigns: %{credentials_build: %{}}} = socket), do: {:wait, socket}

  def check(socket) do
    case Configurator.check_credentials(socket.assigns.config) do
      :ok -> {:ok, socket}
      {:error, _reason} -> {:wait, start_build(socket, [], true)}
    end
  end

  # After a connection attempt that failed.
  #
  # A handshake that failed with credentials that passed the check may still be
  # their fault: a key the hardware can no longer sign with, or a certificate
  # read wrong. That shows as an alert the server sent, the alert the device
  # sends when its key can't sign, or SSL options :ssl refused. Any other alert
  # the device sent, such as refusing the server's certificate before its clock
  # is set, says nothing about its credentials, and is an ordinary failed
  # attempt.
  #
  # Building them again doesn't fix every refusal: a chip that can no longer
  # sign passes the check every time. So a refusal counts as an attempt they
  # didn't work, as one the check refused does. The client hears about it
  # before they're built again, so a recovery it makes, such as resetting the
  # chip, is what they're built from, and what's built after it isn't counted
  # again if the check refuses it.
  #
  # A build that's running says when to dial, so another isn't started.
  @spec after_failed_attempt(Slipstream.Socket.t(), term()) :: result()
  def after_failed_attempt(%{assigns: %{credentials_build: %{}}} = socket, _reason),
    do: {:wait, socket}

  def after_failed_attempt(socket, {:error, %Mint.TransportError{reason: reason}}) do
    if refused?(reason) do
      attempts = socket.assigns.credential_failures + 1
      socket = assign(socket, credential_failures: attempts)

      {:wait, start_build(socket, [{{:handshake_failed, reason}, attempts}], false)}
    else
      check(socket)
    end
  end

  def after_failed_attempt(socket, _reason), do: check(socket)

  # The retry timer fired.
  @spec retry(Slipstream.Socket.t()) :: result()
  def retry(socket) do
    socket = assign(socket, credentials_timer: nil)

    case socket.assigns.credentials_build do
      nil -> {:wait, start_build(socket, [], true)}
      _build -> {:wait, socket}
    end
  end

  # A message from the task building the credentials: what it built, its exit,
  # or that it ran out of time. `:ignore` for any other message.
  @spec handle_info(term(), Slipstream.Socket.t()) :: result() | :ignore
  def handle_info({ref, built}, %{assigns: %{credentials_build: %{task: %{ref: ref}}}} = socket) do
    Process.demonitor(ref, [:flush])
    finish(socket, built)
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{credentials_build: %{task: %{ref: ref}}}} = socket
      ) do
    failed(socket, :build_crashed)
  end

  def handle_info(
        {:credentials_build_timeout, ref},
        %{assigns: %{credentials_build: %{task: %{ref: ref} = task}}} = socket
      ) do
    case Task.shutdown(task, :brutal_kill) do
      # It finished as it ran out of time.
      {:ok, built} -> finish(socket, built)
      _stopped -> failed(socket, :build_timeout)
    end
  end

  # From a build that has already finished, or was stopped. Its reply holds
  # the config, key included, so it's dropped rather than logged.
  def handle_info({:credentials_build_timeout, _ref}, socket), do: {:wait, socket}

  def handle_info({ref, %{config: _, check: _, counted?: _}}, socket) when is_reference(ref),
    do: {:wait, socket}

  def handle_info(_message, _socket), do: :ignore

  # As the socket stops.
  @spec stop(Slipstream.Socket.t()) :: Slipstream.Socket.t()
  def stop(%{assigns: %{credentials_build: %{task: task}}} = socket) do
    _ = Task.shutdown(task, :brutal_kill)
    assign(socket, credentials_build: nil)
  end

  def stop(socket), do: socket

  # :ssl words an alert the server sent as "received SERVER ALERT", and one the
  # device sent as "generated CLIENT ALERT". When signing with the key raises,
  # in an engine or a sign_fun, the device sends a handshake failure that names
  # the key as unacceptable (unacceptable_ecdsa_key, say).
  defp refused?({:tls_alert, {alert, description}}) do
    description = IO.chardata_to_string(description)

    String.contains?(description, "received SERVER ALERT") or
      (alert == :handshake_failure and description =~ ~r/unacceptable_\w+_key/)
  end

  defp refused?({:options, _option}), do: true
  defp refused?(_reason), do: false

  # `reports` are the failed attempts the client hasn't heard about yet, and
  # `count_refusal?` whether the check refusing what's built is a new one. It
  # isn't after a refused handshake, which was counted as that attempt.
  defp start_build(socket, reports, count_refusal?) do
    config = socket.assigns.config
    reports = List.wrap(socket.assigns.credentials_report) ++ reports
    next_attempt = socket.assigns.credential_failures + 1

    task =
      Task.Supervisor.async_nolink(@task_supervisor, fn ->
        build(config, reports, if(count_refusal?, do: next_attempt))
      end)

    # Lets tests shorten it.
    timeout = config.socket[:credentials_build_timeout] || @build_timeout
    timer = Process.send_after(self(), {:credentials_build_timeout, task.ref}, timeout)

    cancel_timer(socket.assigns.credentials_timer)

    assign(socket,
      credentials_build: %{task: task, timer: timer},
      credentials_timer: nil,
      credentials_report: nil
    )
  end

  # Runs in the task.
  defp build(config, reports, refusal_attempt) do
    Enum.each(reports, fn {reason, attempts} ->
      :ok = Client.handle_unusable_credentials(reason, attempts)
    end)

    rebuilt = rebuild(config)

    case Configurator.check_credentials(rebuilt || config) do
      {:error, reason} = refused when refusal_attempt != nil ->
        :ok = Client.handle_unusable_credentials(reason, refusal_attempt)
        %{config: rebuilt, check: refused, counted?: true}

      check ->
        %{config: rebuilt, check: check, counted?: false}
    end
  end

  defp rebuild(config) do
    case Configurator.refresh_credentials(config) do
      {:ok, rebuilt} ->
        rebuilt

      # Not built by Configurator.build/0, so there's no configurator to ask.
      {:error, :no_configurator} ->
        nil

      {:error, reason} ->
        Logger.warning(
          "[NervesHubLink] couldn't build the connection's credentials again: #{inspect(reason)}"
        )

        nil
    end
  end

  defp finish(socket, %{config: rebuilt, check: check, counted?: counted?}) do
    socket = socket |> clear_build() |> use_rebuilt_config(rebuilt)

    socket =
      if counted?,
        do: assign(socket, credential_failures: socket.assigns.credential_failures + 1),
        else: socket

    case check do
      :ok -> {:ok, socket}
      {:error, reason} -> {:wait, wait(socket, reason)}
    end
  end

  # The client hears about it as the next build starts, since telling it here
  # would run its callback in the socket's process.
  defp failed(socket, reason) do
    attempts = socket.assigns.credential_failures + 1

    socket =
      socket
      |> clear_build()
      |> assign(credential_failures: attempts, credentials_report: {reason, attempts})

    {:wait, wait(socket, reason)}
  end

  defp clear_build(%{assigns: %{credentials_build: %{timer: timer}}} = socket) do
    cancel_timer(timer)
    assign(socket, credentials_build: nil)
  end

  defp use_rebuilt_config(socket, nil), do: socket

  # A config the configurator couldn't build when NervesHubLink started is
  # replaced whole. It never connected, so there's no connection to update, but
  # the socket took some of its assigns from it.
  defp use_rebuilt_config(%{assigns: %{config: %{build: %{failed: true}}}} = socket, rebuilt) do
    assign(socket,
      config: rebuilt,
      params: rebuilt.params,
      remote_iex: rebuilt.remote_iex,
      data_path: rebuilt.data_path
    )
  end

  defp use_rebuilt_config(socket, rebuilt) do
    socket
    |> assign(config: rebuilt)
    |> put_mint_opts(rebuilt)
  end

  # Slipstream reconnects with the options the connection was first opened
  # with, so new credentials have to go there too.
  defp put_mint_opts(%{channel_config: nil} = socket, _config), do: socket

  defp put_mint_opts(socket, config) do
    %{socket | channel_config: %{socket.channel_config | mint_opts: Socket.mint_opts(config)}}
  end

  defp wait(socket, reason) do
    attempts = socket.assigns.credential_failures
    backoff = Client.reconnect_backoff()
    delay = Enum.at(backoff, attempts - 1) || List.last(backoff) || 5_000

    Logger.error(
      "[NervesHubLink] not connecting with unusable credentials, building them again in #{delay}ms: #{inspect(reason)}"
    )

    Alarms.set_alarm({NervesHubLink.Disconnected, [reason: {:unusable_credentials, reason}]})

    cancel_timer(socket.assigns.credentials_timer)
    assign(socket, credentials_timer: Process.send_after(self(), :retry_credentials, delay))
  end

  defp cancel_timer(nil), do: :ok

  defp cancel_timer(timer) do
    _ = Process.cancel_timer(timer)
    :ok
  end
end
