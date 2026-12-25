defmodule Noctilucent.CLI.Options do
  @moduledoc false
  alias Noctilucent.Presets

  @switches [
    persona: :string,
    model: :string,
    base_url: :string,
    session: :string,
    cwd: :string,
    home: :string,
    remote: :string,
    help: :boolean
  ]
  @aliases [p: :persona, m: :model, s: :session, c: :cwd, h: :help]

  @commands [
    {"/quit, /exit", "detach this terminal (backend retains the session)"},
    {"/cancel", "cancel the active run"},
    {"/steer TEXT", "inject a steering message into the active run"},
    {"/compact [PROMPT]", "compact context now; PROMPT adds summary focus instructions"},
    {"/reset", "start a fresh session log (the old one stays on disk)"},
    {"/sessions", "list saved session ids"},
    {"/resume ID", "switch to (or open) session ID"},
    {"/log", "print the durable event count"},
    {"/usage", "show token and cost totals for this session"},
    {"/grants", "list active capability leases"},
    {"/revoke", "revoke all active capability leases"},
    {"/help", "show the commands and options"}
  ]

  ## Entry

  @doc false
  def parse_args(argv) do
    {opts, args, invalid} = OptionParser.parse(argv, strict: @switches, aliases: @aliases)

    cond do
      opts[:help] ->
        {:ok, %{help: true}}

      invalid != [] ->
        {:error, "unknown or invalid options: #{inspect(invalid)}"}

      args != [] ->
        {:error, "unexpected arguments: #{Enum.join(args, " ")} (options only)"}

      true ->
        with {:ok, persona} <- parse_persona(opts[:persona]) do
          {:ok,
           %{
             help: false,
             persona: persona,
             model: opts[:model],
             base_url: opts[:base_url],
             session: opts[:session],
             cwd: opts[:cwd],
             home: opts[:home],
             remote: parse_remote(opts[:remote])
           }}
        end
    end
  end

  defp parse_persona(nil), do: {:ok, :personal}

  defp parse_persona(name) do
    case Enum.find(Presets.personas(), &(Atom.to_string(&1) == name)) do
      nil ->
        {:error, "unknown persona: #{name} (choose from: #{Enum.join(Presets.personas(), ", ")})"}

      persona ->
        {:ok, persona}
    end
  end

  defp parse_remote(nil), do: nil
  defp parse_remote(node) when is_binary(node), do: [node: String.to_atom(node)]

  def commands_help do
    Enum.map_join(@commands, "\n", fn {cmd, doc} ->
      "  #{String.pad_trailing(cmd, 20)} #{doc}"
    end)
  end

  def usage do
    """
    usage: mix noctilucent [options]

    Options:
      --persona, -p NAME   coding | personal | tutor (default: personal)
      --model, -m SPEC     ReqLLM model spec (default: the persona's)
      --base-url URL       custom provider endpoint (relays)
      --session, -s ID     open or resume session ID
      --cwd, -c PATH       working directory (default: current, or krill root)
      --home PATH          persona state home (default: ~/.pcw)
      --remote NODE        run file tools and execute on krill NODE (BEAM dist)
      --help, -h           show this help

    Commands while chatting:
    #{commands_help()}
    """
  end
end
