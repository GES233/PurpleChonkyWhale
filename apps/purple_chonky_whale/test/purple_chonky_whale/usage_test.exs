defmodule PurpleChonkyWhale.UsageTest do
  use ExUnit.Case, async: false

  alias PurpleChonkyWhale.{Session, Usage}

  test "normalizes provider usage and preserves reported cost" do
    record = Usage.record(%{input_tokens: 10, output_tokens: 4, total_cost: 0.001})

    assert record["input_tokens"] == 10
    assert record["output_tokens"] == 4
    assert record["total_tokens"] == 14
    assert record["total_cost"] == 0.001
  end

  test "aggregates tokens and keeps unpriced calls visible" do
    summary =
      Usage.summarize([
        %{input_tokens: 10, output_tokens: 5, total_cost: 0.25},
        %{input_tokens: 2, output_tokens: 1}
      ])

    assert summary.calls == 2
    assert summary.input_tokens == 12
    assert summary.output_tokens == 6
    assert summary.total_tokens == 18
    assert summary.total_cost == 0.25
    assert summary.priced_calls == 1
    assert summary.unpriced_calls == 1
  end

  test "sums usage events and filters runs" do
    dir = Path.join(System.tmp_dir!(), "pcw-usage-test-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)
    scope = :"usage_test_#{System.unique_integer([:positive])}"
    {:ok, session} = Session.start_link(id: :usage, dir: dir, scope: scope)

    {:ok, _} =
      Usage.append(session, "r1", 0, %{input_tokens: 3, output_tokens: 2, total_cost: 0.01})

    {:ok, _} = Usage.append(session, "r2", 0, %{input_tokens: 1, output_tokens: 1})

    summary = Usage.for_session(session)
    assert summary.calls == 2
    assert summary.total_tokens == 7
    assert summary.unpriced_calls == 1

    run_one = Usage.for_run(session, "r1")
    assert run_one.calls == 1
    assert run_one.total_tokens == 5
    assert run_one.total_cost == 0.01
  end
end
