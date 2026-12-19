defmodule Noctilucent.CLI.Attachments do
  @moduledoc false
  @doc false
  def build_prompt(message, cwd, vision? \\ true) do
    tokens =
      Regex.scan(~r/@(\S+)/, message)
      |> Enum.map(fn [_full, token] -> Regex.replace(~r/[?!.,;:'"\)\]\}]+$/, token, "") end)
      |> Enum.uniq()

    image_tokens =
      Enum.filter(tokens, fn token ->
        match?({:ok, _}, PurpleChonkyWhale.Tools.Read.image_media_type(token))
      end)

    cond do
      image_tokens == [] ->
        {message, [], []}

      not vision? ->
        {message, [], ["image attachments ignored: the current model has no image input"]}

      true ->
        {parts, notices} =
          Enum.reduce(image_tokens, {[], []}, fn token, {parts, notices} ->
            case attach_image(token, cwd) do
              {:ok, part, notice} -> {parts ++ [part], [notice | notices]}
              {:skip, notice} -> {parts, [notice | notices]}
              :not_an_image -> {parts, notices}
            end
          end)

        {message, parts, Enum.reverse(notices)}
    end
  end

  defp attach_image(token, cwd) do
    path = Path.expand(token, cwd)

    with {:ok, media_type} <- PurpleChonkyWhale.Tools.Read.image_media_type(path),
         {:ok, %{size: size}} <- File.stat(path),
         :ok <- check_attach_size(token, size),
         {:ok, data} <- File.read(path),
         :ok <- check_attach_valid(token, data, media_type) do
      {:ok, PurpleChonkyWhale.ToolResult.image_part(data, media_type),
       "attached @#{token} (#{media_type}, #{size} bytes)"}
    else
      :error -> :not_an_image
      {:error, _} -> :not_an_image
      {:skip, notice} -> {:skip, notice}
    end
  end

  # A corrupt or truncated image must never enter the session log: it rides
  # along on every later request, and one bad image makes the provider reject
  # the whole payload. Same policy as the read tool.
  defp check_attach_valid(token, data, media_type) do
    if PurpleChonkyWhale.Tools.Read.valid_image_data?(data, media_type) do
      :ok
    else
      {:skip, "skipped @#{token}: corrupt or truncated image (not a complete #{media_type} file)"}
    end
  end

  defp check_attach_size(token, size) do
    limit = PurpleChonkyWhale.Tools.Read.max_image_bytes()

    if size > limit do
      {:skip, "skipped @#{token}: over the #{div(limit, 1_048_576)} MB image limit"}
    else
      :ok
    end
  end
end
