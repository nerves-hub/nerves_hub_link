# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.Support.TLSCredentials do
  @moduledoc false

  # Real certificates and keys, for tests that check credentials or open a TLS
  # connection. Each call makes new CAs, so a device given another call's
  # credentials is one the server doesn't trust.

  @doc """
  A device's certificate and key, and the options for a server whose CA
  signed them.
  """
  @spec generate() :: %{cert: binary(), key: term(), server: keyword()}
  def generate() do
    opts = [key: {:namedCurve, :secp256r1}, digest: :sha256]

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{root: opts, intermediates: [], peer: opts},
        client_chain: %{root: opts, intermediates: [], peer: opts}
      })

    %{
      cert: data.client_config[:cert],
      key: data.client_config[:key],
      server: data.server_config
    }
  end

  @doc """
  A device's certificate and key in one PEM file's contents, as a `certfile`
  given without a `keyfile` holds them.
  """
  @spec pem(%{cert: binary(), key: {atom(), binary()}}) :: binary()
  def pem(%{cert: cert, key: {key_type, key_der}}) do
    :public_key.pem_encode([
      {:Certificate, cert, :not_encrypted},
      {key_type, key_der, :not_encrypted}
    ])
  end
end
