defmodule Noctilucent.Gateway do
  @moduledoc """
  Trusted, in-process entry point for clients. No new harness seam or network
  listener. A future transport must authenticate callers and authorize access
  before invoking this API; a message's claimed sender is not authentication.

  `open/1` starts or locates a supervised conversation by home/persona/session.
  Reattaching never reopens its log or seals its active tool calls. Existing
  conversations retain their original model and cwd. Clients subscribe through
  `Conversation.attach/2` and may disconnect without cancelling work.

  Lifetime is that of the running BEAM service. Run an embedded client in a
  long-lived node (e.g. `mix run --no-halt`) when work must outlive its return.
  There is no cross-VM transport or automatic replay of interrupted tools.
  """
  alias Noctilucent.{Conversation, Host, Presets}

  defdelegate attach(server, after_seq \\ -1), to: Conversation
  defdelegate detach(server), to: Conversation
  defdelegate snapshot(server), to: Conversation
  defdelegate submit(server, text, parts \\ []), to: Conversation
  defdelegate cancel(server), to: Conversation
  defdelegate steer(server, text), to: Conversation
  defdelegate answer(server, id, choice), to: Conversation
  defdelegate history(server, after_seq \\ -1), to: Conversation
  defdelegate notify(server, sender, id, text), to: Conversation

  def open(opts) do
    persona = Keyword.get(opts, :persona, :personal)
    home = Path.expand(Keyword.get(opts, :home) || Path.join(System.user_home!(), ".pcw"))
    session = Keyword.get(opts, :session) || Host.fresh_id(persona)

    cond do
      not is_atom(persona) or Presets.descriptor(persona) == nil ->
        {:error, :unknown_persona}

      not is_binary(session) or not Regex.match?(~r/^[a-zA-Z0-9_-]+$/, session) ->
        {:error, :invalid_session_id}

      true ->
        open_session(opts, persona, home, session)
    end
  end

  defp open_session(opts, persona, home, session) do
    key = {normalize(home), persona, normalize(session)}
    opts = Keyword.merge(opts, persona: persona, home: home, session: session, key: key)

    case Registry.lookup(Noctilucent.ConversationRegistry, key) do
      [{pid, _}] ->
        {:ok, pid}

      [] ->
        case DynamicSupervisor.start_child(
               Noctilucent.ConversationSupervisor,
               {Conversation, opts}
             ) do
          {:error, {:already_started, pid}} -> {:ok, pid}
          result -> result
        end
    end
  end

  defp normalize(path) do
    if match?({:win32, _}, :os.type()), do: String.downcase(path), else: path
  end
end
