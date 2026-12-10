# SPDX-FileCopyrightText: 2026 Josh Kalderimis
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.ConfiguratorCredentialsTest do
  # async: false because the ScriptedConfigurator is registered by name, and
  # build/0 reads application config.
  use ExUnit.Case, async: false

  alias NervesHubLink.Configurator
  alias NervesHubLink.Configurator.Config
  alias NervesHubLink.Support.ScriptedConfigurator
  alias NervesHubLink.Support.TLSCredentials

  @wss URI.parse("wss://nh.test/socket/websocket")

  defp tls_config(ssl, socket \\ []) do
    %Config{ssl: ssl, socket: Keyword.put_new(socket, :url, @wss)}
  end

  describe "check_credentials/1" do
    setup do
      %{creds: TLSCredentials.generate()}
    end

    test "accepts a certificate and key that decode", %{creds: creds} do
      assert :ok = Configurator.check_credentials(tls_config(cert: creds.cert, key: creds.key))
    end

    test "accepts a certificate chain", %{creds: creds} do
      config = tls_config(cert: [creds.cert, creds.cert], key: creds.key)
      assert :ok = Configurator.check_credentials(config)
    end

    test "refuses an empty certificate", %{creds: creds} do
      assert {:error, {:cert, :empty}} =
               Configurator.check_credentials(tls_config(cert: "", key: creds.key))
    end

    test "refuses a chain with an empty certificate in it", %{creds: creds} do
      assert {:error, {:cert, :empty}} =
               Configurator.check_credentials(tls_config(cert: [creds.cert, ""], key: creds.key))
    end

    test "refuses a certificate that doesn't decode", %{creds: creds} do
      assert {:error, {:cert, :undecodable}} =
               Configurator.check_credentials(tls_config(cert: "ima cert!", key: creds.key))
    end

    test "refuses a missing certificate", %{creds: creds} do
      assert {:error, :no_cert} = Configurator.check_credentials(tls_config(key: creds.key))

      assert {:error, :no_cert} =
               Configurator.check_credentials(tls_config(cert: nil, key: creds.key))
    end

    test "refuses an empty or missing key", %{creds: creds} do
      assert {:error, {:key, :empty}} =
               Configurator.check_credentials(
                 tls_config(cert: creds.cert, key: {:ECPrivateKey, ""})
               )

      assert {:error, :no_key} = Configurator.check_credentials(tls_config(cert: creds.cert))
    end

    test "leaves a key held in hardware to :ssl", %{creds: creds} do
      engine_key = %{algorithm: :ecdsa, engine: make_ref(), key_id: "pkcs11:object=device"}

      assert :ok = Configurator.check_credentials(tls_config(cert: creds.cert, key: engine_key))
    end

    @tag :tmp_dir
    test "checks that certificate and key files exist and aren't empty", %{tmp_dir: dir} do
      cert_path = Path.join(dir, "cert.pem")
      key_path = Path.join(dir, "key.pem")
      File.write!(cert_path, "-----BEGIN CERTIFICATE-----")
      File.write!(key_path, "")

      assert {:error, {:keyfile, :empty}} =
               Configurator.check_credentials(tls_config(certfile: cert_path, keyfile: key_path))

      assert {:error, {:certfile, :enoent}} =
               Configurator.check_credentials(
                 tls_config(certfile: Path.join(dir, "missing.pem"), keyfile: key_path)
               )

      File.write!(key_path, "-----BEGIN EC PRIVATE KEY-----")

      assert :ok =
               Configurator.check_credentials(tls_config(certfile: cert_path, keyfile: key_path))
    end

    test "accepts certs_keys" do
      config = tls_config(certs_keys: [%{certfile: "/nowhere", keyfile: "/nowhere"}])
      assert :ok = Configurator.check_credentials(config)
    end

    test "has nothing to check without TLS" do
      config = tls_config([cert: ""], url: URI.parse("ws://nh.test/socket/websocket"))
      assert :ok = Configurator.check_credentials(config)
    end

    test "has nothing to check for a connection signed with a shared secret" do
      headers = [{"x-nh-key", "nhp_key"}, {"x-nh-signature", "signed"}]
      assert :ok = Configurator.check_credentials(tls_config([], headers: headers))
    end
  end

  describe "refresh_credentials/1" do
    setup do
      %{creds: TLSCredentials.generate()}
    end

    test "builds the credentials again from the SSL options before the configurator's", %{
      creds: creds
    } do
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: creds.cert, key: creds.key}]})

      base_ssl = [verify: :verify_peer, versions: [:"tlsv1.2"]]

      config = %{
        tls_config(base_ssl ++ [cert: "", key: creds.key])
        | configurator: ScriptedConfigurator,
          base_ssl: base_ssl,
          fwup_public_keys: ["sent by NervesHub"]
      }

      assert {:ok, refreshed} = Configurator.refresh_credentials(config)

      assert_received {:configurator_build, ^base_ssl}
      assert refreshed.ssl[:cert] == creds.cert
      assert refreshed.ssl[:verify] == :verify_peer
      # The socket's copy of the SSL options follows them.
      assert refreshed.socket[:transport_opts][:socket_opts] == refreshed.ssl
      # Everything else is kept as it was, not built again.
      assert refreshed.fwup_public_keys == ["sent by NervesHub"]
      assert refreshed.socket[:url] == @wss
    end

    test "uses the configurator's refresh/1 when it has one", %{creds: creds} do
      config = %{
        tls_config(cert: "")
        | configurator: __MODULE__.RefreshingConfigurator,
          base_ssl: [verify: :verify_peer]
      }

      Process.put(:refresh_cert, creds.cert)

      assert {:ok, refreshed} = Configurator.refresh_credentials(config)
      assert refreshed.ssl[:cert] == creds.cert
      assert_received :refresh_called
    end

    test "passes on the configurator's error" do
      start_supervised!({ScriptedConfigurator, [{:error, :chip_busy}]})
      config = %{tls_config(cert: "") | configurator: ScriptedConfigurator}

      assert {:error, :chip_busy} = Configurator.refresh_credentials(config)
    end

    test "turns a configurator that raises into an error" do
      start_supervised!({ScriptedConfigurator, [{:raise, "TPM Unavailable"}]})
      config = %{tls_config(cert: "") | configurator: ScriptedConfigurator}

      assert {:error, %RuntimeError{message: "TPM Unavailable"}} =
               Configurator.refresh_credentials(config)
    end

    test "has no configurator to ask for a config build/0 didn't build" do
      assert {:error, :no_configurator} = Configurator.refresh_credentials(tls_config(cert: ""))
    end
  end

  describe "build/0" do
    setup do
      previous = Application.get_env(:nerves_hub_link, :configurator)
      Application.put_env(:nerves_hub_link, :configurator, ScriptedConfigurator)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:nerves_hub_link, :configurator, previous),
          else: Application.delete_env(:nerves_hub_link, :configurator)
      end)
    end

    test "records the configurator and the SSL options it started from" do
      start_supervised!({ScriptedConfigurator, [{:ssl, cert: "built"}]})

      config = Configurator.build()

      assert config.configurator == ScriptedConfigurator
      assert config.ssl[:cert] == "built"
      assert_received {:configurator_build, ssl}
      assert config.base_ssl == ssl
      refute config.base_ssl[:cert] == "built"
    end

    test "carries on without credentials when the configurator can't build them" do
      start_supervised!({ScriptedConfigurator, [{:raise, "TPM Unavailable"}]})

      config = Configurator.build()

      assert config.configurator == ScriptedConfigurator
      assert config.ssl == config.base_ssl
    end
  end

  defmodule RefreshingConfigurator do
    @behaviour NervesHubLink.Configurator

    @impl NervesHubLink.Configurator
    def build(config),
      do: raise("build/1 shouldn't run when refresh/1 exists: #{inspect(config)}")

    @impl NervesHubLink.Configurator
    def refresh(config) do
      send(self(), :refresh_called)
      %{config | ssl: Keyword.put(config.ssl, :cert, Process.get(:refresh_cert))}
    end
  end
end
