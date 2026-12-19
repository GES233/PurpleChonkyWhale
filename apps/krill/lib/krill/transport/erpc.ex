defmodule Krill.Transport.Erpc do
  @moduledoc """
  `Krill.Transport` over Erlang distribution (`:erpc`).

  Both nodes must share an Erlang cookie and be able to reach each other's
  EPMD (TCP 4369) and distribution port. Output chunks travel as plain BEAM
  messages from the B-side worker to the A-side collector pid, so distributed
  process monitors clean up remote subprocess trees when the collector dies.
  """

  @behaviour Krill.Transport

  alias Krill

  @rpc_timeout 30_000

  @impl true
  def connect(remote) do
    node = node!(remote)

    cond do
      not Node.alive?() ->
        {:error,
         "local BEAM is not distributed; start with --name/--sname and a matching --cookie"}

      Node.connect(node) == true ->
        {:ok, remote}

      true ->
        {:error,
         "cannot connect to krill node #{node} (check network, firewall ports 4369/distribution, and matching Erlang cookie)"}
    end
  end

  @impl true
  def info(remote), do: rpc(remote, :info, [])

  @impl true
  def call_tool(remote, module, args, opts), do: rpc(remote, :call_tool, [module, args, opts])

  @impl true
  def start_exec(remote, req_id, plan, opts, collector),
    do: rpc(remote, :start_exec, [req_id, plan, opts, collector])

  @impl true
  def cancel_exec(remote, req_id) do
    node = node!(remote)

    if Node.alive?() and node in Node.list() do
      :erpc.cast(node, Krill, :cancel_exec, [req_id])
    end

    :ok
  end

  defp rpc(remote, fun, args) do
    node = node!(remote)
    do_rpc(node, fun, args)
  end

  defp do_rpc(node, fun, args) do
    :erpc.call(node, Krill, fun, args, @rpc_timeout)
  catch
    :error, {:erpc, reason} ->
      {:error, "krill RPC #{fun} failed on #{node}: #{inspect(reason)}"}

    :exit, reason ->
      {:error, "krill RPC #{fun} exited on #{node}: #{inspect(reason)}"}
  end

  defp node!(remote) when is_list(remote), do: Keyword.fetch!(remote, :node)
  defp node!(remote) when is_map(remote), do: Map.fetch!(remote, :node)
end
