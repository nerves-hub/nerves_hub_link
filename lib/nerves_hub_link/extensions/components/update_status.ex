# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Extensions.Components.UpdateStatus do
  @moduledoc false

  # One `components:update_status`, checked against what NervesHub accepts
  # and written for the wire.

  alias NervesHubLink.Extensions.Components.Check

  @statuses ~w(queued waiting downloading installing installed retrying failed)a
  @reasons ~w(not_applicable download_failed checksum_mismatch rejected install_failed rolled_back unreachable cancelled interrupted other)a

  # What a component goes through before it is done. NervesHub limits these
  # apart from the rest, and only the latest one matters.
  @progress ~w(queued waiting downloading installing)

  @type status() ::
          :queued | :waiting | :downloading | :installing | :installed | :retrying | :failed

  @type reason() ::
          :not_applicable
          | :download_failed
          | :checksum_mismatch
          | :rejected
          | :install_failed
          | :rolled_back
          | :unreachable
          | :cancelled
          | :interrupted
          | :other

  @doc "Every status, in the order an update goes through them."
  @spec statuses() :: [status(), ...]
  def statuses(), do: @statuses

  @doc "Every reason a `retrying` or `failed` can give."
  @spec reasons() :: [reason(), ...]
  def reasons(), do: @reasons

  @doc """
  Check a status report and write it for the wire.

  `reason` is required with `:retrying` and `:failed`, and left out of any
  other status, which NervesHub reads none from.
  """
  @spec new(term(), term(), term(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def new(update_id, serial, status, opts \\ []) do
    with {:ok, update_id} <- Check.required(update_id, "update_id"),
         {:ok, serial} <- Check.required(serial, "serial"),
         {:ok, status} <- one_of(status, @statuses, "status"),
         {:ok, reason} <- reason(status, Keyword.get(opts, :reason)),
         {:ok, progress} <- integer(Keyword.get(opts, :progress), 0..100, "progress"),
         {:ok, attempt} <- integer(Keyword.get(opts, :attempt), 1..1_000_000, "attempt"),
         {:ok, detail} <- Check.optional(Keyword.get(opts, :detail), "detail") do
      {:ok,
       %{
         "update_id" => update_id,
         "serial" => serial,
         "status" => status,
         "reason" => reason,
         "progress" => progress,
         "attempt" => attempt,
         "detail" => detail
       }
       |> Map.reject(fn {_key, value} -> is_nil(value) end)}
    end
  end

  @doc "Whether a status is one a component goes through, rather than ends on."
  @spec progress?(String.t()) :: boolean()
  def progress?(status), do: status in @progress

  @doc "Whether a status ends the update for its component."
  @spec final?(String.t() | nil) :: boolean()
  def final?(status), do: status in ["installed", "failed"]

  defp reason(status, reason) when status in ["retrying", "failed"] do
    case reason do
      nil -> {:error, "#{status} needs a reason"}
      reason -> one_of(reason, @reasons, "reason")
    end
  end

  defp reason(_status, _reason), do: {:ok, nil}

  defp one_of(value, allowed, what) do
    if Enum.any?(allowed, &(Atom.to_string(&1) == to_text(value))),
      do: {:ok, to_text(value)},
      else:
        {:error,
         "#{what} must be one of #{Enum.map_join(allowed, ", ", &inspect/1)}, got #{inspect(value, limit: 5)}"}
  end

  defp to_text(value) when is_atom(value) and value not in [nil, true, false],
    do: Atom.to_string(value)

  defp to_text(value) when is_binary(value), do: value
  defp to_text(_value), do: nil

  defp integer(nil, _range, _what), do: {:ok, nil}

  defp integer(value, first..last//_ = range, what) when is_integer(value) do
    if value in range,
      do: {:ok, value},
      else: {:error, "#{what} must be from #{first} to #{last}, got #{value}"}
  end

  defp integer(value, _range, what),
    do: {:error, "#{what} must be an integer, got #{inspect(value, limit: 5)}"}
end
