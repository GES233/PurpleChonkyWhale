defmodule PurpleChonkyWhale.TokenMeterTest do
  use ExUnit.Case, async: true

  alias PurpleChonkyWhale.{LLM.Client, TokenMeter}

  test "estimate_text is conservative and zero for empty input" do
    assert TokenMeter.estimate_text("") == 0
    assert TokenMeter.estimate_text("hello") == 2
    assert TokenMeter.estimate_text("你好") == 2
    assert TokenMeter.estimate_text(nil) == 0
  end

  test "measure accounts for messages and tool definitions" do
    context =
      ReqLLM.Context.new([
        ReqLLM.Context.system("be helpful"),
        ReqLLM.Context.user("hi")
      ])

    tools = [%{name: "read", description: "read a file", parameter_schema: %{"type" => "object"}}]
    measured = TokenMeter.measure(context, tools)

    assert measured.total == measured.messages + measured.tools
    assert measured.messages == measured.system + measured.conversation
    assert measured.system > 0
    assert measured.conversation > 0
    assert measured.tools > 0
  end

  test "check refuses an estimated input over the context window" do
    messages = [ReqLLM.Context.user("hello")]
    measured = TokenMeter.measure(messages)
    client = %Client{context_window: measured.total, context_reserve: 0}

    assert TokenMeter.input_limit(client) == measured.total
    assert :ok = TokenMeter.check(client, messages)

    tight = %{client | context_window: measured.total - 1}

    assert {:error, error} = TokenMeter.check(tight, messages)
    assert error.type == :context_budget_exceeded
    assert error.estimated_input_tokens == measured.total
    assert error.max_input_tokens == measured.total - 1
    assert error.message =~ "context budget exceeded"
  end

  test "explicit input limits and response reserves bound the input ceiling" do
    client = %Client{context_window: 1_000, context_reserve: 100, opts: [max_tokens: 200]}
    assert TokenMeter.input_limit(client) == 800

    assert TokenMeter.input_limit(%Client{max_input_tokens: 0}) == 0

    assert {:error, %{type: :context_budget_exceeded}} =
             TokenMeter.check(%Client{max_input_tokens: 0}, [ReqLLM.Context.user("x")])
  end

  test "tool definitions count toward the budget" do
    messages = [ReqLLM.Context.user("hi")]
    message_tokens = TokenMeter.measure(messages).total
    client = %Client{context_window: message_tokens, context_reserve: 0}
    tools = [%{name: "read", description: String.duplicate("x", 300), parameter_schema: %{}}]

    assert :ok = TokenMeter.check(client, messages)

    assert {:error, error} = TokenMeter.check(client, messages, tools)
    assert error.estimated_input_tokens > message_tokens
    assert error.breakdown.tools > 0
  end
end
