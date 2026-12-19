defmodule Noctilucent.CLI do
  @moduledoc """
  Terminal client of the supervised Noctilucent conversation service.
  Parsing, attachment syntax and rendering live in CLI helper modules; the
  backend owns runs, queued messages and approvals. /quit and EOF detach only.
  The BEAM service must remain running for background work to continue.
  """
  alias Noctilucent.CLI.{Options, Terminal}

  def main(argv) do
    case Options.parse_args(argv) do
      {:ok, %{help: true}} ->
        IO.puts(Options.usage())

      {:error, message} ->
        IO.puts(:stderr, "#{message}\n\n#{Options.usage()}")
        System.halt(2)

      {:ok, config} ->
        Terminal.run(config)
    end
  end

  @doc "Attach a terminal to an existing background conversation in this node."
  def connect(server, opts \\ []), do: Terminal.connect(server, opts)

  defdelegate parse_args(argv), to: Options
  defdelegate build_prompt(message, cwd, vision? \\ true), to: Noctilucent.CLI.Attachments
  defdelegate parse_approval_choice(line, request), to: Noctilucent.CLI.Renderer
  defdelegate format_approval_prompt(request), to: Noctilucent.CLI.Renderer
  defdelegate format_leases(leases), to: Noctilucent.CLI.Renderer
  defdelegate format_usage(usage, client \\ nil), to: Noctilucent.CLI.Renderer
end
