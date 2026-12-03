# SPDX-FileCopyrightText: 2020 Jacob Arellano
# SPDX-FileCopyrightText: 2020 Jon Carstens
#
# SPDX-License-Identifier: Apache-2.0
#
defmodule NervesHubLink.ConfiguratorTest do
  # async: false because some tests change application config.
  use ExUnit.Case, async: false

  alias NervesHubLink.Configurator

  defmodule NoOpinion do
    @behaviour NervesHubLink.Configurator

    @impl NervesHubLink.Configurator
    def build(config), do: config
  end

  defmodule Unavailable do
    @behaviour NervesHubLink.Configurator

    @impl NervesHubLink.Configurator
    def available?(_config), do: false

    @impl NervesHubLink.Configurator
    def build(config), do: config
  end

  defmodule AlsoUnavailable do
    @behaviour NervesHubLink.Configurator

    @impl NervesHubLink.Configurator
    def available?(_config), do: false

    @impl NervesHubLink.Configurator
    def build(config), do: config
  end

  test "inserts socket_opts from ssl" do
    ssl = [
      versions: [:"tlsv1.2"],
      cert: "ima cert!",
      key: "ima key!",
      cacerts: ["Everyone", "gets", "a", "CA"],
      server_name_indication: "what_is_up",
      verify: :verify_peer
    ]

    config = NervesHubLink.Configurator.build()
    assert config.socket[:transport_opts][:socket_opts] == ssl
  end

  test "fwup_version is included in params" do
    config = NervesHubLink.Configurator.build()
    assert Map.has_key?(config.params, "fwup_version")
  end

  test "only includes binary in fwup_public_keys" do
    keys = [
      # cspell:disable-next-line
      "thisisavalidkey==",
      :not_valid,
      false,
      {:also, :not, :valid},
      nil,
      1234
    ]

    Application.put_env(:nerves_hub_link, :fwup_public_keys, keys)

    config = NervesHubLink.Configurator.build()

    # cspell:disable-next-line
    assert ["thisisavalidkey=="] == config.fwup_public_keys
  end

  describe "the socket's User-Agent" do
    test "names this library and its version" do
      config = Configurator.build()

      assert user_agents(config) == [Configurator.user_agent()]
      assert "NHL/" <> version = Configurator.user_agent()
      assert {:ok, _version} = Version.parse(version)
    end

    test "is added after a shared secret replaces the headers" do
      put_env(:configurator, Configurator.SharedSecret)

      put_env(:shared_secret,
        product_key: "nhp_test",
        product_secret: "test-secret",
        identifier: "tnh-unit-test"
      )

      config = Configurator.build()

      assert user_agents(config) == [Configurator.user_agent()]
      assert List.keymember?(config.socket[:headers], "x-nh-signature", 0)
    end

    test "is left as the app configured it" do
      put_env(:socket, headers: [{"User-Agent", "custom#acme-link/1.4.0"}])

      config = Configurator.build()

      assert user_agents(config) == ["custom#acme-link/1.4.0"]
    end
  end

  describe "choosing a configurator" do
    # The test environment has both the nerves_key and tpm dependencies, and
    # no shared secret configured.

    test "is the NervesKey by default when its dependency is present, as it always was" do
      assert Configurator.fetch_configurator() == Configurator.NervesKey
    end

    test "is still the NervesKey by default when a shared secret is configured too" do
      put_shared_secret()

      assert Configurator.fetch_configurator() == Configurator.NervesKey
    end

    test "uses :configurator over :configurator_order" do
      put_env(:configurator, NoOpinion)
      put_env(:configurator_order, [Configurator.SharedSecret])

      assert Configurator.fetch_configurator() == NoOpinion
    end

    test "uses :configurator even when it says it isn't available" do
      put_env(:configurator, Unavailable)

      assert Configurator.fetch_configurator() == Unavailable
    end

    test "takes the first available configurator in :configurator_order" do
      put_env(:configurator_order, [Unavailable, NoOpinion, Configurator.NervesKey])

      assert Configurator.fetch_configurator() == NoOpinion
    end

    test "skips configurators that aren't loaded" do
      put_env(:configurator_order, [NervesHubLink.Configurator.NotLoaded, NoOpinion])

      assert Configurator.fetch_configurator() == NoOpinion
    end

    test "can prefer a shared secret when one is configured, and fall back to the NervesKey" do
      put_env(:configurator_order, [Configurator.SharedSecret, Configurator.NervesKey])

      assert Configurator.fetch_configurator() == Configurator.NervesKey

      put_shared_secret()

      assert Configurator.fetch_configurator() == Configurator.SharedSecret
    end

    test "uses the last loaded configurator when none is available" do
      put_env(:configurator_order, [Unavailable, AlsoUnavailable, NotLoaded])

      assert Configurator.fetch_configurator() == AlsoUnavailable
    end

    test "refuses an order where nothing is loaded" do
      put_env(:configurator_order, [NotLoaded])

      assert_raise ArgumentError,
                   ~r/none of the configurators/,
                   &Configurator.fetch_configurator/0
    end

    test "refuses an order that isn't a list of modules" do
      for order <- [[], NoOpinion, ["NoOpinion"]] do
        put_env(:configurator_order, order)

        assert_raise ArgumentError,
                     ~r/must be a list of configurator modules/,
                     &Configurator.fetch_configurator/0
      end
    end
  end

  describe "the log line naming the configurator" do
    import ExUnit.CaptureLog

    test "says when :configurator chose it" do
      put_env(:configurator, NoOpinion)

      log = capture_log(&Configurator.build/0)

      assert log =~ "[info]"
      assert log =~ "Configuring the connection with #{inspect(NoOpinion)}, set by :configurator"
    end

    test "says when :configurator_order chose it" do
      put_env(:configurator_order, [Unavailable, NoOpinion])

      log = capture_log(&Configurator.build/0)

      assert log =~ "[info]"

      assert log =~
               "Configuring the connection with #{inspect(NoOpinion)}, the first available in :configurator_order"
    end

    test "warns when the default order passed a configured shared secret over" do
      put_shared_secret()

      log = capture_log(&Configurator.build/0)

      assert log =~ "[warning]"

      assert log =~
               "Configuring the connection with NervesHubLink.Configurator.NervesKey, the first of " <>
                 "[NervesHubLink.Configurator.NervesKey, NervesHubLink.Configurator.TPM, NervesHubLink.Configurator.SharedSecret]"

      assert log =~ "Set :configurator or :configurator_order to choose one explicitly."
    end

    test "doesn't warn when :configurator_order was set explicitly" do
      put_shared_secret()

      put_env(:configurator_order, [
        Configurator.NervesKey,
        Configurator.TPM,
        Configurator.SharedSecret
      ])

      log = capture_log(&Configurator.build/0)

      refute log =~ "[warning]"
      assert log =~ "the first available in :configurator_order"
    end

    test "warns when none was available" do
      put_env(:configurator_order, [Unavailable])

      log = capture_log(&Configurator.build/0)

      assert log =~ "[warning]"

      assert log =~
               "None of the configurators in :configurator_order is available: [#{inspect(Unavailable)}]. " <>
                 "Trying #{inspect(Unavailable)}, the last one that is loaded."
    end
  end

  defp put_shared_secret() do
    put_env(:shared_secret, product_key: "nhp_test", product_secret: "test-secret")
  end

  defp user_agents(config) do
    for {name, value} <- config.socket[:headers], String.downcase(name) == "user-agent", do: value
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:nerves_hub_link, key)
    Application.put_env(:nerves_hub_link, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous} -> Application.put_env(:nerves_hub_link, key, previous)
        :error -> Application.delete_env(:nerves_hub_link, key)
      end
    end)
  end
end
