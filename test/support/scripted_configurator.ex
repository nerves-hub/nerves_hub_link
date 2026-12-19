# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Support.ScriptedConfigurator do
  @moduledoc false

  # A configurator that builds what a test scripted, one result per build, and
  # keeps returning the last once the script runs out. Each build is reported to
  # the test that started it, with the SSL options it was given.
  #
  # A result is `{:ssl, opts}`, merged into the SSL options; `{:config, fun}`,
  # which the config is passed through; `{:error, reason}` or `{:return, term}`,
  # returned as they are; or `{:raise, message}`.
  #
  #     start_supervised!({ScriptedConfigurator, [{:ssl, cert: ""}, {:ssl, cert: cert}]})

  @behaviour NervesHubLink.Configurator

  alias NervesHubLink.Configurator.Config

  @spec child_spec([term()]) :: Supervisor.child_spec()
  def child_spec(results) do
    test_pid = self()

    %{
      id: __MODULE__,
      start: {Agent, :start_link, [fn -> {results, test_pid} end, [name: __MODULE__]]}
    }
  end

  # Replaces what's left of the script, as a client that resets the hardware
  # would change what the next build reads.
  @spec script([term()]) :: :ok
  def script(results),
    do: Agent.update(__MODULE__, fn {_rest, test_pid} -> {results, test_pid} end)

  @impl NervesHubLink.Configurator
  def build(%Config{} = config) do
    {result, test_pid} = Agent.get_and_update(__MODULE__, &next/1)
    send(test_pid, {:configurator_build, config.ssl})

    case result do
      {:ssl, opts} -> %{config | ssl: Keyword.merge(config.ssl, opts)}
      {:config, fun} -> fun.(config)
      {:error, _reason} = error -> error
      {:return, term} -> term
      {:raise, message} -> raise message
    end
  end

  defp next({[result], test_pid} = state), do: {{result, test_pid}, state}
  defp next({[result | rest], test_pid}), do: {{result, test_pid}, {rest, test_pid}}
end
