# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.AlarmsWithoutAlarmistTest do
  # The suite loads Alarmist, so the branch of NervesHubLink.Alarms a device
  # without it runs is never compiled here. This compiles it in a VM of its
  # own, where Alarmist isn't loaded, against OTP's default alarm handler.
  use ExUnit.Case, async: true

  @alarms Path.expand("../../lib/nerves_hub_link/alarms.ex", __DIR__)

  # Sets the alarm in the order the socket does: when it starts, when a
  # connection ends, and twice when its credentials are refused.
  @script ~S"""
  {:ok, _} = Application.ensure_all_started(:sasl)
  false = Code.ensure_loaded?(Alarmist)

  alias NervesHubLink.Alarms
  disconnected = NervesHubLink.Disconnected
  refused = {disconnected, [reason: {:unusable_credentials, {:cert, :empty}}]}

  Alarms.set_alarm({disconnected, []})
  :alarm_handler.set_alarm({disconnected, [reason: :closed]})
  Alarms.set_alarm(refused)
  after_refused = Alarms.get_alarms()
  Alarms.set_alarm(refused)
  refused_again = Alarms.get_alarms()
  Alarms.clear_alarm(disconnected)

  result = %{refused: after_refused, again: refused_again, cleared: Alarms.get_alarms()}
  IO.puts("RESULT " <> Base.encode64(:erlang.term_to_binary(result)))
  """

  test "an alarm set again with another description replaces it, as Alarmist does" do
    elixir = System.find_executable("elixir") || flunk("no elixir executable on the PATH")
    {output, 0} = System.cmd(elixir, ["-r", @alarms, "-e", @script], stderr_to_stdout: true)

    [encoded] = Regex.run(~r/^RESULT (\S+)$/m, output, capture: :all_but_first)
    result = encoded |> Base.decode64!() |> :erlang.binary_to_term()
    refused = {NervesHubLink.Disconnected, [reason: {:unusable_credentials, {:cert, :empty}}]}

    assert result.refused == [refused]
    assert result.again == [refused]
    assert result.cleared == []
  end
end
