defmodule PurpleChonkyWhale.ToolResultTest do
  use ExUnit.Case, async: true

  alias PurpleChonkyWhale.{Session, ToolResult}

  test "a settled subprocess failure remains a successful tool result" do
    result = ToolResult.from_result("c1", "execute", {:ok, "failed\nexit status 1"}, 123)

    assert result["isError"] == false
    assert result["details"] == %{}
    assert result["timestamp"] == 123
    assert [%{"type" => "text", "text" => "failed\nexit status 1"}] = result["content"]
  end

  test "non-text success is JSON content without duplicate metadata" do
    result = ToolResult.from_result("c1", "calc", {:ok, %{"answer" => 42}})

    assert [%{"type" => "text", "text" => ~s({"answer":42})}] = result["content"]
    assert result["details"] == %{}
    assert result["isError"] == false
  end

  test "errors preserve machine classification and project is_error" do
    result =
      ToolResult.from_result("c1", "read", {:error, %{type: :denied, message: "not allowed"}})

    assert result["isError"] == true
    assert result["details"]["error"] == %{"type" => "denied", "message" => "not allowed"}
    assert [%{"type" => "text", "text" => "not allowed"}] = result["content"]

    projected = project(result)
    assert projected.role == :tool
    assert projected.tool_call_id == "c1"
    assert projected.metadata.is_error == true
    assert [%{type: :text, text: "not allowed"}] = projected.content
  end

  test "legacy error wrappers normalize without mistaking other maps for errors" do
    error =
      ToolResult.from_legacy(%{
        "tool_call_id" => "c1",
        "name" => "read",
        "output" => %{"ok" => false, "error" => %{"type" => "crashed", "message" => "boom"}}
      })

    success =
      ToolResult.from_legacy(%{
        "tool_call_id" => "c2",
        "name" => "calc",
        "output" => %{"answer" => 42}
      })

    assert error["isError"] == true
    assert error["details"]["error"]["type"] == "crashed"
    assert success["isError"] == false
    assert [%{"text" => ~s({"answer":42})}] = success["content"]
  end

  test "multi-part outputs keep text and image parts through the projection" do
    png = <<137, 80, 78, 71, 13, 10, 26, 10>>

    result =
      ToolResult.from_result(
        "c1",
        "read",
        {:ok, {:parts, [ToolResult.image_part(png, "image/png"), ToolResult.text_part("a png")]}}
      )

    assert result["isError"] == false

    assert [
             %{"type" => "image", "data" => ^png, "mediaType" => "image/png"},
             %{"type" => "text", "text" => "a png"}
           ] = result["content"]

    projected = project(result)

    assert [
             %{type: :image, data: ^png, media_type: "image/png"},
             %{type: :text, text: "a png"}
           ] = projected.content
  end

  defp project(result) do
    events = [
      %{
        type: :"assistant/message",
        at: 1,
        data: %{
          "content" => "",
          "tool_calls" => [
            %{"id" => result["toolCallId"], "name" => result["toolName"], "input" => %{}}
          ]
        }
      },
      %{type: :"tool/result", at: 2, data: %{"message" => result}}
    ]

    [_, projected] = Session.Projection.project_events(events, nil)
    projected
  end
end
