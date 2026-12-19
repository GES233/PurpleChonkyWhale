defmodule Noctilucent.HostTest do
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Noctilucent.Host
  alias PurpleChonkyWhale.Session
  alias Dexterous.Context

  defp start_host(tmp_dir, extra \\ []) do
    opts =
      [
        persona: :personal,
        home: Path.join(tmp_dir, "home"),
        cwd: tmp_dir,
        ask: fn _request -> :deny end,
        ctx: Context.new(:"host_test_#{System.unique_integer([:positive])}")
      ]
      |> Keyword.merge(extra)

    Host.start(opts)
  end

  test "start/1 composes all seams and opens a fresh session", %{tmp_dir: tmp_dir} do
    assert {:ok, host} = start_host(tmp_dir)

    assert host.persona == :personal
    assert host.cwd == Path.expand(tmp_dir)
    assert host.session_id =~ ~r/^personal-[0-9a-f]{8}$/
    assert host.vision? == true
    assert host.system =~ "personal agent"

    for handle <- [:llm, :sessions, :sandbox, :tools, :memory, :policy] do
      assert Map.fetch!(host, handle) != nil, "expected #{handle} to be bound"
    end
  end

  test "a fresh session is seeded with the system prompt and recalled memory", %{
    tmp_dir: tmp_dir
  } do
    memory_dir = Path.join([tmp_dir, "home", "personal", "memory"])
    File.mkdir_p!(memory_dir)
    File.write!(Path.join(memory_dir, "MEMORY.md"), "- likes tea\n")

    assert {:ok, host} = start_host(tmp_dir)

    assert [
             %{type: :"system/message", data: %{"content" => system}},
             %{type: :"system/message", data: %{"content" => recalled}}
           ] = Session.events(host.session)

    assert system == host.system
    assert recalled =~ "Recalled long-term memory:"
    assert recalled =~ "likes tea"
  end

  test "resuming an existing session does not re-seed it", %{tmp_dir: tmp_dir} do
    assert {:ok, host} = start_host(tmp_dir)
    event_count = length(Session.events(host.session))

    assert {:ok, resumed} = Host.open_session(host, host.session_id)
    assert resumed.session_id == host.session_id
    assert length(Session.events(resumed.session)) == event_count

    assert {:ok, other} = Host.open_session(host, "second-session")
    assert other.session_id == "second-session"
    assert other.session_id in Host.list_sessions(other)
  end

  test "start/1 refuses a working directory that does not exist", %{tmp_dir: tmp_dir} do
    missing = Path.join(tmp_dir, "nope")

    assert {:error, {:invalid_cwd, ^missing}} = start_host(tmp_dir, cwd: missing)
    assert Host.describe_open_error({:invalid_cwd, missing}) =~ missing
  end

  defmodule LocalTransport do
    @behaviour Krill.Transport

    @impl true
    def connect(remote), do: {:ok, remote}

    @impl true
    def info(_remote), do: Krill.info()

    @impl true
    def call_tool(_remote, module, args, opts),
      do: Krill.call_tool(module, args, opts)

    @impl true
    def start_exec(_remote, req_id, plan, opts, collector),
      do: Krill.start_exec(req_id, plan, opts, collector)

    @impl true
    def cancel_exec(_remote, req_id), do: Krill.cancel_exec(req_id)
  end

  defmodule DownTransport do
    @behaviour Krill.Transport

    @impl true
    def connect(_remote), do: {:error, "cookie mismatch"}

    @impl true
    def info(_remote), do: {:error, "unreachable"}

    @impl true
    def call_tool(_remote, _module, _args, _opts), do: {:error, "unreachable"}

    @impl true
    def start_exec(_remote, _req_id, _plan, _opts, _collector), do: {:error, "unreachable"}

    @impl true
    def cancel_exec(_remote, _req_id), do: :ok
  end

  test "remote host resolves cwd on the krill node and routes tools there", %{tmp_dir: tmp_dir} do
    remote_root = Path.join(tmp_dir, "remote-root")
    File.mkdir_p!(Path.join(remote_root, "proj"))
    {:ok, _} = Krill.configure(cwd: remote_root)

    assert {:ok, host} =
             start_host(tmp_dir,
               persona: :coding,
               cwd: "proj",
               remote: [node: Node.self(), transport: LocalTransport],
               ask: fn _req -> :once end
             )

    try do
      assert host.cwd == Path.join(remote_root, "proj")
      assert host.system =~ "remote krill node"
      assert host.tools.env[:runner] == Krill.RemoteRunner

      assert {:ok, _} =
               PurpleChonkyWhale.Tools.execute(host.tools, "write", %{
                 "file_path" => "hello.txt",
                 "content" => "from remote host"
               })

      assert File.read!(Path.join([remote_root, "proj", "hello.txt"])) == "from remote host"
      refute File.exists?(Path.join([tmp_dir, "hello.txt"]))

      assert {:ok, "1\tfrom remote host"} =
               PurpleChonkyWhale.Tools.execute(host.tools, "read", %{"file_path" => "hello.txt"})
    after
      Host.close(host)
    end
  end

  test "remote host surfaces handshake failures as remote_unavailable", %{tmp_dir: tmp_dir} do
    assert {:error, {:remote_unavailable, "cookie mismatch"}} =
             start_host(tmp_dir, remote: [node: :nowhere, transport: DownTransport])

    assert Host.describe_open_error({:remote_unavailable, "cookie mismatch"}) =~
             "cookie mismatch"
  end
end
