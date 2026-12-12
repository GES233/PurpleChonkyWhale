defmodule Nacreous.Artifacts.Model do
  @moduledoc """
  Public entry points for Nacreous's artifact domain model.

  Forms are plain, string-keyed maps so their wire representation and their
  in-memory representation have the same shape. `Nacreous.Artifacts.Model.Form`
  owns validation and normalization; this module also exposes the two hashing
  operations used by artifact persistence.
  """

  alias Nacreous.Artifacts.Model.Form

  @doc "Validates and normalizes a canonical artifact map."
  @spec from_map(term()) :: {:ok, map()} | {:error, String.t()}
  defdelegate from_map(map), to: Form

  @doc "Returns the lowercase hexadecimal SHA-256 digest of `bytes`."
  @spec sha256(binary()) :: String.t()
  def sha256(bytes) when is_binary(bytes) do
    :sha256
    |> :crypto.hash(bytes)
    |> Base.encode16(case: :lower)
  end

  @doc "Returns Tamale's portable digest of a canonical term."
  @spec digest(Tamale.Digest.canonical()) :: {:ok, String.t()} | {:error, term()}
  defdelegate digest(term), to: Tamale.Digest
end
