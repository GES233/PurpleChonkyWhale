defmodule Noctilucent.Conversation.Resources do
  @moduledoc """
  Owns a conversation's composition and event subscriptions. This linked
  GenServer traps exits so even a brutally killed conversation causes its
  resources to be retired. It adds no interaction state or harness seam.
  """
  use GenServer
  alias Dexterous.Context
  alias Noctilucent.Host

  def start_link(opts, owner) do
    GenServer.start_link(__MODULE__, {opts, owner},
      name:
        {:via, Registry,
         {Noctilucent.ConversationRegistry, {:resources, Keyword.fetch!(opts, :key)}}}
    )
  end

  def host(server), do: GenServer.call(server, :host)

  @impl true
  def init({opts, owner}) do
    Process.flag(:trap_exit, true)
    opts = Keyword.put(opts, :ctx, Context.new({__MODULE__, make_ref()}))

    case Host.start(opts) do
      {:ok, host} ->
        monitor = Process.monitor(host.session)
        key = Keyword.fetch!(opts, :key)

        {:ok,
         %{
           host: host,
           key: key,
           monitor: monitor,
           disposers: subscribe(host.ctx, owner)
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:host, _from, state), do: {:reply, state.host, state}

  @impl true
  def handle_info({:EXIT, pid, reason}, %{host: %{loader: pid}} = state),
    do: {:stop, {:loader_down, reason}, state}

  def handle_info({:DOWN, ref, :process, _, reason}, %{monitor: ref} = state),
    do: {:stop, {:session_down, reason}, state}

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Registry.unregister(Noctilucent.ConversationRegistry, {:resources, state.key})
    Enum.each(state.disposers, & &1.())
    Host.close(state.host)
  end

  defp subscribe(ctx, owner) do
    for {event, label} <- [
          {:"llm/chunk", :llm_chunk},
          {:"tools/post-execute", :tool_result},
          {:"memory/remember", :memory_remember},
          {:"memory/update", :memory_update},
          {:"memory/delete", :memory_delete},
          {:"tools/todo", :todos},
          {:"session/event", :session_event}
        ] do
      {:ok, dispose} =
        Context.on(ctx, event, fn payload ->
          data = if label == :session_event, do: payload.event, else: payload
          send(owner, {:bus, {label, data}})
        end)

      dispose
    end
  end
end
