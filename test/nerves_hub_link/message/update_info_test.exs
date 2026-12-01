# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Message.UpdateInfoTest do
  use ExUnit.Case, async: true

  alias NervesHubLink.Message.UpdateInfo

  @update_id "0b6a3c4e-6f4f-4a8e-9f3c-6d2b1a7e5c90"

  describe "update_id" do
    test "is the update's ID when NervesHub sends one" do
      assert {:ok, %UpdateInfo{update_id: @update_id}} =
               UpdateInfo.parse(Map.put(payload(), "update_id", @update_id))
    end

    test "is nil from a server that doesn't send one" do
      assert {:ok, %UpdateInfo{update_id: nil}} = UpdateInfo.parse(payload())
    end

    test "is nil when NervesHub sends it as null" do
      assert {:ok, %UpdateInfo{update_id: nil}} =
               UpdateInfo.parse(Map.put(payload(), "update_id", nil))
    end

    test "is nil when it's empty, which NervesHub reads as none" do
      assert {:ok, %UpdateInfo{update_id: nil}} =
               UpdateInfo.parse(Map.put(payload(), "update_id", ""))
    end

    test "is nil when it isn't a string" do
      assert {:ok, %UpdateInfo{update_id: nil}} =
               UpdateInfo.parse(Map.put(payload(), "update_id", 42))
    end
  end

  defp payload() do
    %{
      "firmware_url" => "http://localhost:4000/firmware.fw",
      "firmware_meta" => %{"uuid" => "8a8b902c-d1a9-58aa-6111-04ab57c2f2a8"}
    }
  end
end
