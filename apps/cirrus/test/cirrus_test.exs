defmodule CirrusTest do
  use ExUnit.Case, async: true

  alias Cirrus

  test "built-in aliases resolve from atoms, {:cirrus, name} tuples and cirrus: strings" do
    assert Cirrus.resolve(:fast) == {"deepseek:deepseek-flash", []}
    assert Cirrus.resolve({:cirrus, :strong}) == {"anthropic:claude-sonnet-4-5", []}
    assert Cirrus.resolve("cirrus:fast") == {"deepseek:deepseek-flash", []}
    assert :fast in Cirrus.aliases()
  end

  test "plain ReqLLM specs pass through untouched" do
    model = LLMDB.Model.new!(%{id: "m", provider: :acme})

    assert Cirrus.resolve("openai:gpt-4o") == {"openai:gpt-4o", []}
    assert Cirrus.resolve({:openai, "gpt-4o"}) == {{:openai, "gpt-4o"}, []}
    assert Cirrus.resolve(model) == {model, []}
  end

  test "unknown aliases raise and string lookups never create atoms" do
    assert_raise ArgumentError, ~r/unknown model alias.*fast, strong/s, fn ->
      Cirrus.resolve("cirrus:definitely_not_an_alias_xyz")
    end

    assert_raise ArgumentError, fn ->
      String.to_existing_atom("definitely_not_an_alias_xyz")
    end
  end

  test "vision?/1 checks input modalities and fails open for unknown models" do
    text_only = LLMDB.Model.new!(%{id: "t", provider: :acme, modalities: %{input: [:text]}})
    sighted = LLMDB.Model.new!(%{id: "v", provider: :acme, modalities: %{input: [:text, :image]}})
    no_modalities = LLMDB.Model.new!(%{id: "n", provider: :acme})

    refute Cirrus.vision?(text_only)
    assert Cirrus.vision?(sighted)
    assert Cirrus.vision?(no_modalities)
    assert Cirrus.vision?("acme:not-in-the-catalog")
  end

  test "capabilities/1 and context_window/1 read LLMDB metadata" do
    model =
      LLMDB.Model.new!(%{
        id: "m",
        provider: :acme,
        limits: %{context: 128_000},
        capabilities: %{chat: true, tools: %{enabled: true}}
      })

    assert Cirrus.context_window(model) == 128_000
    caps = Cirrus.capabilities(model)
    assert caps.chat == true
    assert caps.tools.enabled == true

    bare = LLMDB.Model.new!(%{id: "bare", provider: :acme})
    assert Cirrus.context_window(bare) == nil
    assert Cirrus.context_window("acme:not-in-the-catalog") == nil
    assert Cirrus.capabilities("acme:not-in-the-catalog") == nil
  end
end

defmodule CirrusConfigTest do
  use ExUnit.Case, async: false

  alias Cirrus

  setup do
    on_exit(fn -> Application.delete_env(:cirrus, :aliases) end)
    :ok
  end

  test "config aliases merge over built-ins and carry endpoint defaults" do
    Application.put_env(:cirrus, :aliases,
      fast: "google:gemini-2.5-flash",
      sonnet_relay: [
        model: "anthropic:claude-sonnet-4-5",
        base_url: "https://relay.example.com/api/anthropic/v1/",
        auth_mode: :bearer,
        temperature: 0.7
      ]
    )

    assert Cirrus.resolve(:fast) == {"google:gemini-2.5-flash", []}

    assert Cirrus.resolve(:sonnet_relay) ==
             {"anthropic:claude-sonnet-4-5",
              [
                base_url: "https://relay.example.com/api/anthropic/v1/",
                auth_mode: :bearer,
                temperature: 0.7
              ]}

    assert Cirrus.resolve_config(model: :sonnet_relay, temperature: 0.2) == [
             model: "anthropic:claude-sonnet-4-5",
             base_url: "https://relay.example.com/api/anthropic/v1/",
             auth_mode: :bearer,
             temperature: 0.2
           ]
  end
end
