# SPDX-FileCopyrightText: 2025 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Health.MetricSet.Disk do
  @moduledoc """
  Health report metrics for total, available, and used disk space.

  The keys used in the report are:
    - disk_total_kb: Total disk space in kilobytes
    - disk_available_kb: Available disk space in kilobytes
    - disk_used_percentage: Used disk space percentage
  """
  @behaviour NervesHubLink.Extensions.Health.MetricSet

  @impl NervesHubLink.Extensions.Health.MetricSet
  def sample() do
    case Application.ensure_all_started(:os_mon) do
      {:ok, _} ->
        disk_info()

      {:error, {:already_started, _}} ->
        disk_info()

      _ ->
        %{}
    end
  end

  defp disk_info(), do: report(:disksup.get_disk_info())

  @doc false
  @spec report([{charlist(), non_neg_integer(), non_neg_integer(), non_neg_integer()}]) :: map()
  def report(disks) do
    case List.keyfind(disks, ~c"/root", 0) do
      nil ->
        %{}

      {_, total_kb, available_kb, used_percentage} ->
        %{
          disk_total_kb: total_kb,
          disk_available_kb: available_kb,
          disk_used_percentage: used_percentage
        }
    end
  end
end
