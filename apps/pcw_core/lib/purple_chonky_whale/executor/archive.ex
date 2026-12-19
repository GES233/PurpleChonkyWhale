defmodule PurpleChonkyWhale.Executor.Archive do
  @moduledoc """
  Behaviour for command-output archives used by `PurpleChonkyWhale.Executor.Runner`.

  `PurpleChonkyWhale.Executor.NullArchive` (the default) keeps only the bounded
  head/tail preview. `PurpleChonkyWhale.Executor.OutputArchive` implements
  session-owned spooling on the brain node and is injected via
  `env[:output_archive]`, so a remote runner can stream raw bytes back to the
  brain without the execution node knowing about sessions.
  """

  @type t :: term()

  @callback start(env :: map(), decode :: (binary() -> binary())) :: t()
  @callback append(t(), binary()) :: :ok
  @callback finish(t(), String.t()) :: map() | nil
  @callback note(map() | nil) :: String.t()
end

defmodule PurpleChonkyWhale.Executor.NullArchive do
  @moduledoc false
  @behaviour PurpleChonkyWhale.Executor.Archive

  @impl true
  def start(_env, _decode), do: nil

  @impl true
  def append(_archive, _bytes), do: :ok

  @impl true
  def finish(_archive, _outcome), do: nil

  @impl true
  def note(_saved), do: ""
end
