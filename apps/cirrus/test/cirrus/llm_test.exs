defmodule Cirrus.LLMTest do
  use ExUnit.Case, async: false

  alias Cirrus.LLM
  alias Dexterous.Context
  alias PurpleChonkyWhale.LLM.Client

  defmodule FakeBackend do
    @moduledoc false

    def stream_text(model, context, opts) do
      send(self(), {:backend_stream, model, context, opts})

      {:ok,
       %ReqLLM.StreamResponse{
         stream: [],
         metadata_handle: nil,
         cancel: fn -> :ok end,
         model: model,
         context: context
       }}
    end
  end

  setup do
    scope = :"cirrus_llm_test_#{System.unique_integer([:positive])}"
    {:ok, ctx: Context.new(scope), scope: scope}
  end

  test "provides a :llm client resolved from an alias", %{ctx: ctx, scope: scope} do
    {:ok, _} = Context.use(ctx, LLM, model: :fast, temperature: 0.5, backend: FakeBackend)

    client =
      eventually(fn ->
        case Context.get(ctx, :llm) do
          {:ok, client} -> client
          :error -> nil
        end
      end)

    assert %Client{
             model: "deepseek:deepseek-flash",
             scope: ^scope,
             backend: FakeBackend,
             opts: opts
           } =
             client

    assert opts == [temperature: 0.5]
  end

  test "alias transport defaults flow through the kernel's relay normalization", %{ctx: ctx} do
    Application.put_env(:cirrus, :aliases,
      relayed: [
        model: "anthropic:claude-sonnet-4-5",
        base_url: "https://relay.example.com/api/anthropic/v1/",
        auth_mode: :bearer,
        api_key: "sk-relay-123"
      ]
    )

    on_exit(fn -> Application.delete_env(:cirrus, :aliases) end)

    {:ok, _} = Context.use(ctx, LLM, model: {:cirrus, :relayed}, backend: FakeBackend)

    client =
      eventually(fn ->
        case Context.get(ctx, :llm) do
          {:ok, client} -> client
          :error -> nil
        end
      end)

    assert %Client{model: "anthropic:claude-sonnet-4-5", opts: opts} = client
    assert opts[:base_url] == "https://relay.example.com/api/anthropic"
    assert opts[:auth_mode] == :oauth
    assert opts[:access_token] == "sk-relay-123"
  end

  test "fills the kernel client's context window from LLMDB", %{ctx: ctx} do
    model = "deepseek:deepseek-flash"
    expected = Cirrus.context_window(model)
    assert is_integer(expected)

    {:ok, _} = Context.use(ctx, LLM, model: model, backend: FakeBackend)

    client =
      eventually(fn ->
        case Context.get(ctx, :llm) do
          {:ok, client} -> client
          :error -> nil
        end
      end)

    assert client.context_window == expected
  end

  test "keeps an explicit context window", %{ctx: ctx} do
    {:ok, _} =
      Context.use(ctx, LLM, model: :fast, context_window: 123, backend: FakeBackend)

    client =
      eventually(fn ->
        case Context.get(ctx, :llm) do
          {:ok, client} -> client
          :error -> nil
        end
      end)

    assert client.context_window == 123
  end

  defp eventually(fun, attempts \\ 50)
  defp eventually(_fun, 0), do: nil

  defp eventually(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(10)
        eventually(fun, attempts - 1)

      other ->
        other
    end
  end
end
