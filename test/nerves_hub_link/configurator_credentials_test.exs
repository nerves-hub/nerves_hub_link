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

  # What build/0 records about how it built a config.
  defp built_by(configurator, base_ssl \\ []) do
    %{configurator: configurator, base_ssl: base_ssl, failed: false}
  end

  describe "check_credentials/1" do
    setup do
      %{credentials: TLSCredentials.generate()}
    end

    test "accepts a certificate and key that decode", %{credentials: credentials} do
      assert :ok =
               Configurator.check_credentials(
                 tls_config(cert: credentials.cert, key: credentials.key)
               )
    end

    test "accepts a certificate chain", %{credentials: credentials} do
      config = tls_config(cert: [credentials.cert, credentials.cert], key: credentials.key)
      assert :ok = Configurator.check_credentials(config)
    end

    test "refuses an empty certificate", %{credentials: credentials} do
      assert {:error, {:cert, :empty}} =
               Configurator.check_credentials(tls_config(cert: "", key: credentials.key))
    end

    test "refuses a chain with an empty certificate in it", %{credentials: credentials} do
      assert {:error, {:cert, :empty}} =
               Configurator.check_credentials(
                 tls_config(cert: [credentials.cert, ""], key: credentials.key)
               )
    end

    test "refuses a certificate that doesn't decode", %{credentials: credentials} do
      assert {:error, {:cert, :undecodable}} =
               Configurator.check_credentials(tls_config(cert: "ima cert!", key: credentials.key))
    end

    test "refuses a missing certificate", %{credentials: credentials} do
      assert {:error, :no_cert} = Configurator.check_credentials(tls_config(key: credentials.key))

      assert {:error, :no_cert} =
               Configurator.check_credentials(tls_config(cert: nil, key: credentials.key))
    end

    test "refuses an empty or missing key", %{credentials: credentials} do
      assert {:error, {:key, :empty}} =
               Configurator.check_credentials(
                 tls_config(cert: credentials.cert, key: {:ECPrivateKey, ""})
               )

      assert {:error, :no_key} =
               Configurator.check_credentials(tls_config(cert: credentials.cert))
    end

    test "leaves a key held in hardware to :ssl", %{credentials: credentials} do
      engine_key = %{algorithm: :ecdsa, engine: make_ref(), key_id: "pkcs11:object=device"}

      assert :ok =
               Configurator.check_credentials(tls_config(cert: credentials.cert, key: engine_key))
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

    @tag :tmp_dir
    test "takes a certificate file with no key given to hold the key, as :ssl does", %{
      credentials: credentials,
      tmp_dir: dir
    } do
      path = Path.join(dir, "device.pem")
      File.write!(path, TLSCredentials.pem(credentials))

      assert :ok = Configurator.check_credentials(tls_config(certfile: path))

      assert {:error, {:certfile, :enoent}} =
               Configurator.check_credentials(tls_config(certfile: Path.join(dir, "missing.pem")))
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
      %{credentials: TLSCredentials.generate()}
    end

    test "builds the credentials again from the SSL options before the configurator's", %{
      credentials: credentials
    } do
      start_supervised!(
        {ScriptedConfigurator, [{:ssl, cert: credentials.cert, key: credentials.key}]}
      )

      base_ssl = [verify: :verify_peer, versions: [:"tlsv1.2"]]

      config = %{
        tls_config(base_ssl ++ [cert: "", key: credentials.key])
        | build: built_by(ScriptedConfigurator, base_ssl),
          fwup_public_keys: ["sent by NervesHub"]
      }

      assert {:ok, refreshed} = Configurator.refresh_credentials(config)

      assert_received {:configurator_build, ^base_ssl}
      assert refreshed.ssl[:cert] == credentials.cert
      assert refreshed.ssl[:verify] == :verify_peer
      # The socket's copy of the SSL options follows them.
      assert refreshed.socket[:transport_opts][:socket_opts] == refreshed.ssl
      # Everything else is kept as it was, not built again.
      assert refreshed.fwup_public_keys == ["sent by NervesHub"]
      assert refreshed.socket[:url] == @wss
    end

    test "uses the configurator's refresh/1 when it has one", %{credentials: credentials} do
      config = %{
        tls_config(cert: "")
        | build: built_by(__MODULE__.RefreshingConfigurator, verify: :verify_peer)
      }

      Process.put(:refresh_cert, credentials.cert)

      assert {:ok, refreshed} = Configurator.refresh_credentials(config)
      assert refreshed.ssl[:cert] == credentials.cert
      assert_received :refresh_called
    end

    test "passes on the configurator's error" do
      start_supervised!({ScriptedConfigurator, [{:error, :chip_busy}]})
      config = %{tls_config(cert: "") | build: built_by(ScriptedConfigurator)}

      assert {:error, :chip_busy} = Configurator.refresh_credentials(config)
    end

    test "turns a configurator that raises into an error" do
      start_supervised!({ScriptedConfigurator, [{:raise, "TPM Unavailable"}]})
      config = %{tls_config(cert: "") | build: built_by(ScriptedConfigurator)}

      assert {:error, %RuntimeError{message: "TPM Unavailable"}} =
               Configurator.refresh_credentials(config)
    end

    test "keeps only the module of an exception that may hold what the configurator was given" do
      leaks = fn config -> Keyword.fetch!([secret: "the shared secret"], config.ssl[:missing]) end
      start_supervised!({ScriptedConfigurator, [{:config, leaks}]})
      config = %{tls_config(cert: "") | build: built_by(ScriptedConfigurator)}

      assert {:error, {:raised, KeyError}} = Configurator.refresh_credentials(config)
    end

    test "keeps only the kind of an exit, not the call that exited" do
      exits = fn _config ->
        exit({:timeout, {GenServer, :call, [:chip, {:sign, "the device's key"}, 5_000]}})
      end

      start_supervised!({ScriptedConfigurator, [{:config, exits}]})
      config = %{tls_config(cert: "") | build: built_by(ScriptedConfigurator)}

      assert {:error, {:exit, :timeout}} = Configurator.refresh_credentials(config)
    end

    test "keeps a configurator's unexpected return out of the error" do
      returned = {:ok, %Config{ssl: [key: {:ECPrivateKey, "the device's key"}]}}
      start_supervised!({ScriptedConfigurator, [{:return, returned}]})
      config = %{tls_config(cert: "") | build: built_by(ScriptedConfigurator)}

      assert {:error, :unexpected_return} = Configurator.refresh_credentials(config)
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

      assert config.build.configurator == ScriptedConfigurator
      refute config.build.failed
      assert config.ssl[:cert] == "built"
      assert_received {:configurator_build, ssl}
      assert config.build.base_ssl == ssl
      refute config.build.base_ssl[:cert] == "built"
    end

    test "carries on when the configurator can't build the config, but won't connect with it" do
      start_supervised!({ScriptedConfigurator, [{:raise, "TPM Unavailable"}]})

      config = Configurator.build()

      assert config.build.configurator == ScriptedConfigurator
      assert config.build.failed
      assert config.ssl == config.build.base_ssl
      assert {:error, :configurator_failed} = Configurator.check_credentials(config)
    end

    test "builds the whole config again once the configurator can, and keeps all of it" do
      pinned = fn config ->
        %{
          config
          | fwup_public_keys: ["pinned key"],
            socket: Keyword.put(config.socket, :headers, [{"x-nh-signature", "signed"}]),
            ssl: Keyword.put(config.ssl, :cacerts, ["pinned CA"])
        }
      end

      start_supervised!(
        {ScriptedConfigurator, [{:raise, "not yet"}, {:raise, "still not"}, {:config, pinned}]}
      )

      config = Configurator.build()

      assert {:error, %RuntimeError{message: "still not"}} =
               Configurator.refresh_credentials(config)

      assert {:ok, rebuilt} = Configurator.refresh_credentials(config)
      refute rebuilt.build.failed
      assert rebuilt.fwup_public_keys == ["pinned key"]
      assert {"x-nh-signature", "signed"} in rebuilt.socket[:headers]
      assert rebuilt.ssl[:cacerts] == ["pinned CA"]
      assert rebuilt.socket[:transport_opts][:socket_opts] == rebuilt.ssl
      assert :ok = Configurator.check_credentials(rebuilt)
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
