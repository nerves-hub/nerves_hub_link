# SPDX-FileCopyrightText: 2027 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Health.MetricSet.DiskTest do
  use ExUnit.Case, async: true

  alias NervesHubLink.Extensions.Health.MetricSet.Disk

  test "reports the application partition's total, available and used space" do
    disks = [
      {~c"/dev", 1_024, 1_024, 0},
      {~c"/root", 3_259_392, 2_945_120, 9}
    ]

    assert Disk.report(disks) == %{
             disk_total_kb: 3_259_392,
             disk_available_kb: 2_945_120,
             disk_used_percentage: 9
           }
  end

  test "reports nothing when the application partition isn't mounted" do
    assert Disk.report([{~c"/dev", 1_024, 1_024, 0}]) == %{}
    assert Disk.report([{~c"none", 0, 0, 0}]) == %{}
  end
end
