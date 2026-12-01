# SPDX-FileCopyrightText: 2023 Eric Oestrich
# SPDX-FileCopyrightText: 2025 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Message.UpdateInfo do
  @moduledoc """
  Payload received from NervesHub when an update is available.
  """

  alias NervesHubLink.Message.FirmwareMetadata

  defstruct [:firmware_url, :firmware_meta, :size, :checksum, :update_id, partials_checksums: []]

  @type t() :: %__MODULE__{
          firmware_url: URI.t(),
          firmware_meta: FirmwareMetadata.t(),
          size: non_neg_integer() | nil,
          checksum: String.t() | nil,
          partials_checksums: [String.t()],
          update_id: String.t() | nil
        }

  @doc """
  Parse an update message from NervesHub.

  `size`, `checksum` and `partials_checksums` describe the firmware file itself
  rather than the firmware's metadata. `checksum` is a hex encoded SHA256 of the
  whole file, and `partials_checksums` holds one hex encoded SHA256 per fixed
  size part of the file, in order. They are only sent by newer NervesHub
  servers, so they may be missing.

  `update_id` names this attempt at the update, so NervesHub can tell the
  device's reports about it from reports about any other. NervesHubLink sends it
  back with every progress and status report about the update. It is `nil` from
  a server that doesn't send one.
  """
  @spec parse(message :: map()) :: {:ok, t()} | {:error, :invalid_params}
  def parse(%{"firmware_meta" => %{} = meta, "firmware_url" => url} = params) do
    with {:ok, firmware_meta} <- FirmwareMetadata.parse(meta) do
      {:ok,
       %__MODULE__{
         firmware_url: URI.parse(url),
         firmware_meta: firmware_meta,
         size: params["size"],
         checksum: params["checksum"],
         partials_checksums: params["partials_checksums"] || [],
         update_id: parse_update_id(params["update_id"])
       }}
    end
  end

  def parse(_), do: {:error, :invalid_params}

  # NervesHub reads an empty ID as no ID, so it's dropped here rather than sent
  # back with every report.
  defp parse_update_id(update_id) when is_binary(update_id) and update_id != "", do: update_id
  defp parse_update_id(_update_id), do: nil
end
