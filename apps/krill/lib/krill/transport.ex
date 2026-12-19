defmodule Krill.Transport do
  @moduledoc """
  Transport between the brain node (A) and a krill execution node (B).

  `Krill.Transport.Erpc` implements this over Erlang distribution (`:erpc`).
  A future SSH stdio transport implements the same callbacks by framing
  requests as JSON lines over an SSH port; the B-side `Krill` handlers stay
  transport-agnostic.

  `remote` is a keyword list or map identifying the target (e.g.
  `[node: :"krill@192.168.137.2"]`), optionally carrying `:transport` and
  handshake-cached `:encoding`.
  """

  @typedoc "Opaque target descriptor (node name, transport module, cached encoding)."
  @type remote :: keyword() | map()

  @typedoc "Opaque per-exec identifier chosen by the caller."
  @type req_id :: term()

  @type info :: %{
          os: {:win32 | :unix, atom()},
          cwd: String.t(),
          shell: String.t(),
          encoding: nil | String.t()
        }

  @callback connect(remote()) :: {:ok, remote()} | {:error, String.t()}
  @callback info(remote()) :: {:ok, info()} | {:error, String.t()}
  @callback call_tool(remote(), module(), map(), map()) :: {:ok, term()} | {:error, term()}
  @callback start_exec(remote(), req_id(), Krill.target(), keyword(), pid()) ::
              :ok | {:error, String.t()}
  @callback cancel_exec(remote(), req_id()) :: :ok
end
