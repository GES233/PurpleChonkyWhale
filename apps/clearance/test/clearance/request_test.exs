defmodule Clearance.RequestTest do
  use ExUnit.Case, async: true

  alias Clearance.Request

  defp request_ctx(lint) do
    %{
      name: "execute",
      args: %{"code" => "example"},
      caps: [:exec],
      lint: lint,
      high_risk?: true
    }
  end

  test "network_requested? comes from the structured flag, not the warning wording" do
    lint = %{verdict: :ask, risk: :high, reasons: ["custom wording"], flags: %{network?: true}}

    request = Request.build(%{}, request_ctx(lint), %{lease_ttl_ms: 60_000})

    assert request.network_requested? == true
    assert request.warnings == ["custom wording"]
  end

  test "a warning containing the old sentinel text does not mark a network request" do
    lint = %{
      verdict: :ask,
      risk: :high,
      reasons: ["network access or package installation"],
      flags: %{network?: false}
    }

    request = Request.build(%{}, request_ctx(lint), %{lease_ttl_ms: 60_000})

    assert request.network_requested? == false
  end

  test "custom lints that omit flags default to no network request" do
    lint = %{verdict: :ask, risk: :high, reasons: ["legacy lint"]}

    request = Request.build(%{}, request_ctx(lint), %{lease_ttl_ms: 60_000})

    assert request.network_requested? == false
  end
end
