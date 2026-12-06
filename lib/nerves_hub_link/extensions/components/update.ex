# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.Update do
  @moduledoc """
  One artifact NervesHub wants on the device's components, and which of them
  still need it.

  An installer gets a list of these (see
  `NervesHubLink.Extensions.Components.Installer`). Each is one artifact from
  the device's release, for one component model and `versions` key: install
  it on every component in `serials`, then report how each one went with
  `NervesHubLink.Extensions.Components.report_update_status/4`.

  ## Fields

    * `update_id` - identifies this artifact on this device. Every status
      about it carries it. It changes only when the release changes, or when a
      person retries it from the web UI.
    * `namespace`, `vendor`, `model` - the model it is for.
    * `key` - the `versions` key it fills.
    * `version` - what a component reports under `key` once it runs the
      artifact. Report it in the component's `versions` after installing, and
      the next snapshot tells NervesHub the update took.
    * `label` - what a person calls the version (`1.0.6` for `0x00001006`, a
      tag for a container's digest). For logs and local displays; never
      compared. May be `nil`.
    * `format` - what the artifact is: `:uf2`, `:zigbee_ota`,
      `:docker_archive`, `:image_reference` or `:binary`. A format this version
      of NervesHubLink doesn't know is left as the string NervesHub sent.
    * `serials` - the components on this device that need it: of its model,
      not already reporting `version` (or another version that counts as it),
      and not already finished with this `update_id`.

  Every format but `:image_reference` is a file:

    * `url` - where to download it, without credentials.
    * `size` - in bytes.
    * `sha256` - lower case hex. Check the file against it before installing
      anything.
    * `expires_at` - when `url` stops working. Past it, call
      `NervesHubLink.Extensions.Components.request_target_versions/0`, and the
      next list carries a fresh one.
    * `platform` - for `:docker_archive`, the one platform the archive holds,
      such as `linux/arm64`.
    * `index_digest` - for `:docker_archive`, the digest the archive's
      `index.json` points to, which Docker's containerd image store reports as
      the image's ID in place of `version`.

  An `:image_reference` names an image to pull from its registry instead:

    * `reference` - pinned by digest, which is `version`: it ends in
      `@` and `version`. Pull by this.
    * `tag` - the tag it was looked up from, to apply locally if you want to.
      Never pull by it.
    * `manifest_digests` - each platform's manifest digest, when `reference`
      is a multi-platform index. A container reporting any of them is up to
      date.

  Fields that don't apply to the format are `nil`, or `[]` for
  `manifest_digests`. A file NervesHub sent without a `url`, or without a
  `sha256` of 64 lower case hex characters, and an image without a
  `reference` pinned to a `version` of `sha256:` and 64 lower case hex
  characters, never reach the installer: each is left out of the list with a
  warning.

  ## Trust

  Artifacts aren't signed, unlike firmware. `sha256` and a pinned digest only
  prove the device got what NervesHub named, so anybody who can make a release
  for the device can send it any artifact. A component that must only run
  code you built checks the artifact against a key of its own, as a
  bootloader that only takes signed images does.
  """

  @formats %{
    "uf2" => :uf2,
    "zigbee_ota" => :zigbee_ota,
    "docker_archive" => :docker_archive,
    "image_reference" => :image_reference,
    "binary" => :binary
  }

  @typedoc "What the artifact is, so the device knows how to install it."
  @type format() :: :uf2 | :zigbee_ota | :docker_archive | :image_reference | :binary | String.t()

  @type t() :: %__MODULE__{
          update_id: String.t(),
          namespace: String.t(),
          vendor: String.t(),
          model: String.t(),
          key: String.t(),
          version: String.t(),
          label: String.t() | nil,
          format: format(),
          url: String.t() | nil,
          size: non_neg_integer() | nil,
          sha256: String.t() | nil,
          expires_at: DateTime.t() | nil,
          platform: String.t() | nil,
          index_digest: String.t() | nil,
          reference: String.t() | nil,
          tag: String.t() | nil,
          manifest_digests: [String.t()],
          serials: [String.t()]
        }

  # `url` may carry a signature in its query, which is a credential: it is
  # kept out of logs and crash reports, and stays readable as `update.url`.
  @derive {Inspect, except: [:url]}
  @enforce_keys [:update_id, :namespace, :vendor, :model, :key, :version, :format]
  defstruct [
    :update_id,
    :namespace,
    :vendor,
    :model,
    :key,
    :version,
    :label,
    :format,
    :url,
    :size,
    :sha256,
    :expires_at,
    :platform,
    :index_digest,
    :reference,
    :tag,
    manifest_digests: [],
    serials: []
  ]

  @required ~w(update_id namespace vendor model key version format)

  @doc false
  # One entry of `components:target_versions`, as NervesHub sent it. An entry
  # missing what identifies it can't be installed or reported on, and one
  # without where to get it or what to check it against mustn't be, so either
  # is refused whole; anything optional that is malformed is left out.
  @spec parse(term()) :: {:ok, t()} | {:error, String.t()}
  def parse(artifact) when is_map(artifact) do
    case Enum.find(@required, &(not non_empty_string?(artifact[&1]))) do
      nil ->
        artifact |> build() |> check_source()

      field ->
        {:error, "artifact #{inspect(artifact["update_id"])} has no #{field}"}
    end
  end

  def parse(artifact), do: {:error, "artifact must be a map, got #{inspect(artifact, limit: 5)}"}

  @doc false
  # Whether a component, as it would be sent in a snapshot, is of the model
  # the update is for.
  @spec for_model?(t(), map()) :: boolean()
  def for_model?(%__MODULE__{} = update, component) do
    component["namespace"] == update.namespace and component["vendor"] == update.vendor and
      component["model"] == update.model
  end

  @doc false
  # Whether a component already reports what the update would install: its
  # `version`, or, for an image, a digest that names the same one.
  @spec up_to_date?(t(), map()) :: boolean()
  def up_to_date?(%__MODULE__{} = update, component) do
    case get_in(component, ["versions", update.key]) do
      nil -> false
      reported -> reported in accepted_versions(update)
    end
  end

  defp accepted_versions(update),
    do: Enum.reject([update.version, update.index_digest | update.manifest_digests], &is_nil/1)

  defp build(artifact) do
    %__MODULE__{
      update_id: artifact["update_id"],
      namespace: artifact["namespace"],
      vendor: artifact["vendor"],
      model: artifact["model"],
      key: artifact["key"],
      version: artifact["version"],
      format: Map.get(@formats, artifact["format"], artifact["format"]),
      label: string(artifact["label"]),
      url: string(artifact["url"]),
      size: size(artifact["size"]),
      sha256: string(artifact["sha256"]),
      expires_at: timestamp(artifact["expires_at"]),
      platform: string(artifact["platform"]),
      index_digest: string(artifact["index_digest"]),
      reference: string(artifact["reference"]),
      tag: string(artifact["tag"]),
      manifest_digests: digests(artifact["manifest_digests"])
    }
  end

  # An image is pulled by its reference, which must be pinned to the digest
  # it is checked against: a tag could pull anything. Anything else is a
  # file, which must say where it is and what to check it against, so an
  # installer never has to decide what to do without either.
  defp check_source(%__MODULE__{format: :image_reference} = update) do
    cond do
      update.reference == nil ->
        {:error, "artifact #{inspect(update.update_id)} has no reference"}

      not (update.version =~ ~r/\Asha256:[0-9a-f]{64}\z/) ->
        {:error,
         "artifact #{inspect(update.update_id)} has no version of sha256: and 64 lower case hex"}

      not String.ends_with?(update.reference, "@" <> update.version) ->
        {:error,
         "artifact #{inspect(update.update_id)} has a reference not pinned to its version"}

      true ->
        {:ok, update}
    end
  end

  defp check_source(%__MODULE__{url: nil} = update),
    do: {:error, "artifact #{inspect(update.update_id)} has no url"}

  defp check_source(%__MODULE__{} = update) do
    if is_binary(update.sha256) and update.sha256 =~ ~r/\A[0-9a-f]{64}\z/,
      do: {:ok, update},
      else: {:error, "artifact #{inspect(update.update_id)} has no sha256 of 64 lower case hex"}
  end

  defp non_empty_string?(value), do: is_binary(value) and value != ""

  defp string(value) when is_binary(value) and value != "", do: value
  defp string(_value), do: nil

  defp size(value) when is_integer(value) and value >= 0, do: value
  defp size(_value), do: nil

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      {:error, _reason} -> nil
    end
  end

  defp timestamp(_value), do: nil

  defp digests(values) when is_list(values), do: Enum.filter(values, &non_empty_string?/1)
  defp digests(_values), do: []
end
