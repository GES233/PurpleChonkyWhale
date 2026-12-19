defmodule PurpleChonkyWhale.Session.Projection do
  @moduledoc """
  Model-visible event projection. Tool batches remain indivisible and results
  follow call order; an unsettled batch raises in the projecting caller.
  The caller selects the compaction window before invoking this module.
  """

  alias PurpleChonkyWhale.ToolResult
  alias PurpleChonkyWhale.Session.Media
  alias ReqLLM.Message.ContentPart

  def project_events(events, blob_dir) do
    {messages_rev, batch} =
      Enum.reduce(events, {[], nil}, fn event, acc -> project_event(event, acc, blob_dir) end)

    if batch do
      unsettled = Enum.reject(batch.ids, &Map.has_key?(batch.results, &1))
      raise ArgumentError, "cannot project unsettled tool calls: #{Enum.join(unsettled, ", ")}"
    end

    Enum.reverse(messages_rev)
  end

  defp project_event(%{type: :"tool/result", data: data} = event, {_out, nil}, blob_dir) do
    message = data |> canonical_result(event.at) |> Media.rehydrate_media(blob_dir)
    raise ArgumentError, "tool result has no open tool-call batch: #{message["toolCallId"]}"
  end

  defp project_event(%{type: :"tool/result", data: data} = event, {out, batch}, blob_dir) do
    message = data |> canonical_result(event.at) |> Media.rehydrate_media(blob_dir)
    id = message["toolCallId"]

    if id in batch.ids and not Map.has_key?(batch.results, id) do
      results = Map.put(batch.results, id, message)
      batch = %{batch | results: results}

      if Enum.all?(batch.ids, &Map.has_key?(results, &1)) do
        out = emit(out, Enum.map(batch.ids, &to_reqllm(results[&1])))

        batch.deferred
        |> Enum.reverse()
        |> Enum.reduce({out, nil}, fn deferred, acc -> project_event(deferred, acc, blob_dir) end)
      else
        {out, batch}
      end
    else
      raise ArgumentError, "unknown or duplicate tool result: #{id}"
    end
  end

  defp project_event(%{type: type} = event, {out, batch}, blob_dir)
       when type in [:"system/message", :"user/message", :"assistant/message"] do
    if batch do
      {out, %{batch | deferred: [event | batch.deferred]}}
    else
      case project_message(event, blob_dir) do
        {message, []} -> {[message | out], nil}
        {message, ids} -> {[message | out], %{ids: ids, results: %{}, deferred: []}}
      end
    end
  end

  defp project_event(_event, state, _blob_dir), do: state

  defp project_message(%{type: :"system/message", data: data}, _blob_dir) do
    {ReqLLM.Context.system(data["content"]), []}
  end

  # A user message may carry attachments in "parts" (see
  # `PurpleChonkyWhale.ToolResult.text_part/1` and `image_part/2`); image parts
  # are rehydrated from blobs like tool results are. Without parts the message
  # projects as plain text, exactly as before.
  defp project_message(%{type: :"user/message", data: data}, blob_dir) do
    case data["parts"] do
      parts when is_list(parts) and parts != [] ->
        text = prefix_actor(data["content"] || "", data["userId"])

        content =
          if(text == "", do: [], else: [ReqLLM.Message.ContentPart.text(text)]) ++
            Enum.map(parts, &(&1 |> Media.rehydrate_part(blob_dir) |> project_user_part()))

        {ReqLLM.Context.user(content), []}

      _ ->
        {ReqLLM.Context.user(prefix_actor(data["content"], data["userId"])), []}
    end
  end

  defp project_message(%{type: :"assistant/message", data: data}, _blob_dir) do
    tool_calls =
      for call <- data["tool_calls"] || [] do
        project_tool_call(call)
      end

    message =
      (data["content"] || "")
      |> ReqLLM.Context.assistant(tool_calls: tool_calls)
      |> maybe_project_thinking(data["thinking"])
      |> maybe_project_reasoning_details(data["reasoning_details"])

    ids = Enum.map(data["tool_calls"] || [], & &1["id"])
    {message, ids}
  end

  defp project_user_part(%{"type" => "image", "data" => data} = part) do
    ReqLLM.Message.ContentPart.image(data, part["mediaType"] || "image/png")
  end

  defp project_user_part(%{"type" => "text", "text" => text}) do
    ReqLLM.Message.ContentPart.text(text)
  end

  defp project_user_part(other) do
    ReqLLM.Message.ContentPart.text(Jason.encode!(other))
  end

  # Multi-actor logs (e.g. a work session with several members) carry a
  # "userId" per message; prefix it so the model can tell speakers apart.
  # Single-user logs omit the key and project unchanged.
  defp prefix_actor(content, user_id) when is_binary(user_id) and user_id != "" do
    "#{user_id}: #{content}"
  end

  defp prefix_actor(content, _user_id), do: content

  defp project_tool_call(call) do
    input = call["input"] || %{}
    args_json = if is_binary(input), do: input, else: Jason.encode!(input)
    tc = ReqLLM.ToolCall.new(call["id"], call["name"], args_json)

    case call["metadata"] do
      meta when is_map(meta) and map_size(meta) > 0 ->
        ReqLLM.ToolCall.put_metadata(tc, atomize_known_metadata_keys(meta))

      _ ->
        tc
    end
  end

  defp atomize_known_metadata_keys(meta) do
    Map.new(meta, fn
      {"thought_signature", v} -> {:thought_signature, v}
      {"signature", v} -> {:signature, v}
      {k, v} -> {k, v}
    end)
  end

  defp maybe_project_thinking(message, thinking) when is_binary(thinking) and thinking != "" do
    %{message | content: message.content ++ [ReqLLM.Message.ContentPart.thinking(thinking)]}
  end

  defp maybe_project_thinking(message, _thinking), do: message

  defp maybe_project_reasoning_details(message, details)
       when is_list(details) and details != [] do
    decoded =
      details
      |> Enum.with_index()
      |> Enum.map(fn {item, idx} -> decode_reasoning_detail(item, idx) end)

    %{message | reasoning_details: decoded}
  end

  defp maybe_project_reasoning_details(message, _details), do: message

  defp decode_reasoning_detail(%ReqLLM.Message.ReasoningDetails{} = detail, _idx), do: detail

  defp decode_reasoning_detail(item, fallback_idx) when is_map(item) do
    %ReqLLM.Message.ReasoningDetails{
      text: item["text"] || item[:text],
      signature: item["signature"] || item[:signature],
      encrypted?: (item["encrypted"] || item[:encrypted?] || item["signature_encrypted"]) == true,
      provider: decode_provider_atom(item["provider"] || item[:provider]),
      format: item["format"] || item[:format],
      index: item["index"] || item[:index] || fallback_idx,
      provider_data: item["provider_data"] || item[:provider_data] || %{}
    }
  end

  defp decode_provider_atom(nil), do: nil
  defp decode_provider_atom(provider) when is_atom(provider), do: provider

  defp decode_provider_atom(provider) when is_binary(provider) do
    String.to_existing_atom(provider)
  rescue
    ArgumentError -> nil
  end

  # Project a canonical toolResult map to ReqLLM's tool-role message.
  defp to_reqllm(message) do
    content =
      Enum.map(message["content"] || [], fn
        %{"type" => "text", "text" => text} -> ContentPart.text(text)
        %{"type" => "image", "data" => data} = part -> image_content_part(part, data)
        %{"text" => text} -> ContentPart.text(text)
        other -> ContentPart.text(Jason.encode!(other))
      end)

    ReqLLM.Context.tool_result_message(
      message["toolName"],
      message["toolCallId"],
      content,
      %{is_error: message["isError"]}
    )
  end

  defp image_content_part(part, data) do
    ContentPart.image(data, part["mediaType"] || "image/png")
  end

  defp canonical_result(%{"message" => %{"role" => "toolResult"}} = data, _at),
    do: data["message"]

  defp canonical_result(data, at), do: ToolResult.from_legacy(data, at)

  defp emit(out, messages), do: Enum.reverse(messages, out)
end
