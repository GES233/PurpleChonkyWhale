defmodule Noctilucent.Gateway do
  @moduledoc """
  Trusted, in-process entry point for clients. No new harness seam or network
  listener. A future transport must authenticate callers and authorize access
  before invoking this API; a message's claimed sender is not authentication.

  `open/1` starts or locates a supervised conversation by home/persona/session.
  Reattaching never reopens its log or seals its active tool calls. Existing
  conversations retain their original model and cwd. `close/1` unregisters
  synchronously, and `open/1` retries briefly past dying registrations so an
  immediate reopen after `Conversation.close/1` never gets a dead pid. Clients subscribe through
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
    do_open(opts, key, 50)
  end

  # Registry unregisters via monitor :DOWN, which can lag behind process exit
  # (and even behind GenServer.stop/2 returning for a killed peer). Never hand
  # out a dead pid, and retry briefly while a just-exited registration clears.
  defp do_open(opts, key, attempts) do
    case Registry.lookup(Noctilucent.ConversationRegistry, key) do
      [{pid, _}] ->
        if Process.alive?(pid), do: {:ok, pid}, else: retry_open(opts, key, attempts)

      [] ->
        DynamicSupervisor.start_child(Noctilucent.ConversationSupervisor, {Conversation, opts})
        |> handle_start(opts, key, attempts)
    end
  end

  defp handle_start({:ok, pid}, _opts, _key, _attempts), do: {:ok, pid}

  defp handle_start({:error, {:already_started, pid}}, opts, key, attempts) when is_pid(pid) do
    if Process.alive?(pid), do: {:ok, pid}, else: retry_open(opts, key, attempts)
  end

  defp handle_start({:error, {:already_registered, _}}, opts, key, attempts),
    do: retry_open(opts, key, attempts)

  defp handle_start(
         {:error, {:shutdown, {:failed_to_start_child, _, _} = failure}} = error,
         opts,
         key,
         attempts
       ) do
    case failure do
      {:failed_to_start_child, _, {:already_started, pid}} when is_pid(pid) ->
        if Process.alive?(pid), do: {:ok, pid}, else: retry_open(opts, key, attempts)

      {:failed_to_start_child, _, {:already_registered, _}} ->
        retry_open(opts, key, attempts)

      _ ->
        error
    end
  end

  defp handle_start(error, _opts, _key, _attempts), do: error

  defp retry_open(_opts, _key, 0), do: {:error, :conversation_unavailable}

  defp retry_open(opts, key, attempts) do
    Process.sleep(5)
    do_open(opts, key, attempts - 1)
  end

  defp normalize(path) do
    if match?({:win32, _}, :os.type()), do: String.downcase(path), else: path
  end
end
