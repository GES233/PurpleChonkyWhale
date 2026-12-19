defmodule KrillTest do
  use ExUnit.Case, async: false

  alias Krill.{RemoteRunner, Transport}
  alias PurpleChonkyWhale.Tools
  alias PurpleChonkyWhale.Security.Grant
  alias PurpleChonkyWhale.Tools.Executor

  defmodule LocalTransport do
    @behaviour Transport

    @impl true
    def connect(remote), do: {:ok, remote}

    @impl true
    def info(_remote), do: Krill.info()

    @impl true
    def call_tool(_remote, module, args, opts), do: Krill.call_tool(module, args, opts)

    @impl true
    def start_exec(_remote, req_id, plan, opts, collector),
      do: Krill.start_exec(req_id, plan, opts, collector)

    @impl true
    def cancel_exec(_remote, req_id), do: Krill.cancel_exec(req_id)
  end

  defmodule TestArchive do
    @behaviour PurpleChonkyWhale.Executor.Archive

    @impl true
    def start(env, decode) do
      %{test_pid: env[:test_pid], decode: decode}
    end

    @impl true
    def append(archive, bytes) do
      send(archive.test_pid, {:archive_bytes, bytes})
      :ok
    end

    @impl true
    def finish(archive, outcome) do
      raw = collect_bytes([])

      send(archive.test_pid, {:archive_finished, outcome, archive.decode.(raw)})

      %{
        path: "test-archive",
        total: byte_size(raw),
        saved: byte_size(raw),
        complete: true
      }
    end

    @impl true
    def note(%{path: path}), do: "\n[Full output: #{path}]"

    defp collect_bytes(acc) do
      receive do
        {:archive_bytes, bytes} -> collect_bytes([bytes | acc])
      after
        0 -> acc |> Enum.reverse() |> IO.iodata_to_binary()
      end
    end
  end

  setup do
    base = Path.join(System.tmp_dir!(), "krill-test-#{System.unique_integer([:positive])}")
    dir = Path.join(base, "workspace")
    extra = Path.join(base, "extra")
    File.mkdir_p!(Path.join(dir, "sub"))
    File.mkdir_p!(extra)
    on_exit(fn -> File.rm_rf(base) end)

    {:ok, info} = Krill.configure(cwd: dir, writable_roots: [extra])
    remote = [node: Node.self(), transport: LocalTransport, encoding: info.encoding]
    %{dir: dir, extra: extra, remote: remote}
  end

  test "info reports the configured workspace root", %{dir: dir} do
    assert {:ok, info} = Krill.info()
    assert norm_path(info.cwd) == norm_path(dir)
    assert is_binary(info.shell)
  end

  test "file tools run inside B's root and refuse escaping paths", %{dir: dir, remote: remote} do
    outside =
      Path.join(Path.dirname(dir), "krill-outside-#{System.unique_integer([:positive])}.txt")

    on_exit(fn -> File.rm(outside) end)

    assert {:ok, written} =
             call(remote, Tools.Write, %{"file_path" => "sub/a.txt", "content" => "hello"})

    assert written =~ "wrote 1 lines"
    assert {:ok, "1\thello"} = call(remote, Tools.Read, %{"file_path" => "sub/a.txt"})

    assert {:error, escape_err} =
             call(remote, Tools.Write, %{"file_path" => "../escape.txt", "content" => "x"})

    assert escape_err =~ "outside"
    refute File.exists?(Path.join(Path.dirname(dir), "escape.txt"))

    assert {:error, abs_err} =
             call(remote, Tools.Write, %{"file_path" => outside, "content" => "x"})

    assert abs_err =~ "outside"
    refute File.exists?(outside)
  end

  test "non-allowlisted tools are refused", %{remote: remote} do
    assert {:error, message} = call(remote, Tools.Executor, %{"code" => "echo hi"})
    assert message =~ "not allowed"
  end

  test "grants narrow B's extra writable roots monotonically", %{
    dir: dir,
    extra: extra,
    remote: remote
  } do
    assert {:ok, _} =
             call(remote, Tools.Write, %{
               "file_path" => Path.join(extra, "open.txt"),
               "content" => "ok"
             })

    grant = Grant.new(capabilities: [:fs_write], writable_roots: [Path.join(dir, "sub")])

    assert {:ok, _} =
             call(remote, Tools.Write, %{"file_path" => "sub/ok.txt", "content" => "ok"}, %{
               grant: grant
             })

    assert {:error, _} =
             call(
               remote,
               Tools.Write,
               %{"file_path" => Path.join(extra, "no.txt"), "content" => "no"},
               %{
                 grant: grant
               }
             )

    refute File.exists?(Path.join(extra, "no.txt"))
  end

  test "exec rejects a cwd outside B's workspace root", %{remote: remote} do
    plan = %{exe: "echo", args: ["hi"], cwd: nil, script: nil}

    assert {:error, message} =
             RemoteRunner.run(plan, %{
               cwd: Path.dirname(remote_cwd()),
               env: %{remote: remote},
               timeout_ms: 5_000,
               max_output_bytes: 1_000
             })

    assert message =~ "outside"
  end

  test "remote execute resolves runtime policy on B, ignoring A's allowed_runtimes", %{
    dir: dir,
    remote: remote
  } do
    {:ok, _} = Krill.configure(cwd: dir, allowed_runtimes: ["shell"])

    env = %{
      cwd: dir,
      remote: remote,
      runner: RemoteRunner,
      allowed_runtimes: ["shell", "python", "elixir"]
    }

    assert {:error, message} =
             Executor.execute(%{"runtime" => "python", "code" => "print(1)"}, env)

    assert message =~ "runtime \"python\" is disabled"

    if posix_shell() do
      assert {:ok, "on-b"} = Executor.execute(%{"code" => "printf on-b"}, env)
    end
  end

  test "start_exec refuses tool targets other than Executor", %{dir: dir} do
    assert {:error, message} =
             Krill.start_exec(
               :req_bad_tool,
               {:tool, Tools.Read, %{"file_path" => "a.txt"}},
               [cwd: dir],
               self()
             )

    assert message =~ "not allowed for remote exec"
  end

  defp posix_shell do
    Enum.find_value(~w(bash sh), fn name ->
      case System.find_executable(name) do
        nil ->
          nil

        path ->
          root = (System.get_env("SystemRoot") || "C:\\Windows") <> "\\"
          normalized = String.replace(path, "/", "\\")

          if String.starts_with?(String.downcase(normalized), String.downcase(root)),
            do: nil,
            else: path
      end
    end)
  end

  test "RemoteRunner streams output, reports exit status and enforces timeout", %{
    dir: dir,
    remote: remote
  } do
    if posix_shell() do
      env = %{cwd: dir, remote: remote, runner: RemoteRunner}

      assert {:ok, "hello-remote"} =
               Executor.execute(%{"code" => "printf hello-remote", "cwd" => dir}, env)

      assert {:ok, "boom\nexit status 3"} =
               Executor.execute(%{"code" => "echo boom; exit 3"}, env)

      assert {:error, timeout_msg} =
               Executor.execute(
                 %{"code" => "echo before-sleep; sleep 5", "timeout_ms" => 300},
                 env
               )

      assert timeout_msg =~ "timed out after 300ms"
      assert timeout_msg =~ "before-sleep"
    end
  end

  test "RemoteRunner archives full output on A while capping the preview", %{
    dir: dir,
    remote: remote
  } do
    if posix_shell() do
      env = %{
        cwd: dir,
        remote: remote,
        runner: RemoteRunner,
        output_archive: TestArchive,
        test_pid: self()
      }

      assert {:ok, output} =
               Executor.execute(
                 %{
                   "code" => "printf 'HEAD'; printf 'x%.0s' {1..200}; printf 'TAIL'",
                   "max_output_bytes" => 20
                 },
                 env
               )

      assert output =~ "HEAD"
      assert output =~ "TAIL"
      assert output =~ "bytes omitted"
      assert output =~ "[Full output: test-archive]"
      assert_received {:archive_finished, "exit:0", archived}
      assert archived == "HEAD" <> String.duplicate("x", 200) <> "TAIL"
    end
  end

  test "killing the collector tears down the remote exec worker", %{dir: dir} do
    collector =
      spawn(fn ->
        plan = sleep_plan()
        :ok = Krill.start_exec(:req_1, plan, [cwd: dir, timeout_ms: 30_000], self())

        receive do
          :never -> :ok
        end
      end)

    wait_until(fn -> map_size(:sys.get_state(Krill).workers) == 1 end)
    Process.exit(collector, :kill)
    wait_until(fn -> :sys.get_state(Krill).workers == %{} end)
  end

  defp call(remote, module, args, opts \\ %{}) do
    remote[:transport].call_tool(remote, module, args, opts)
  end

  defp remote_cwd, do: Krill.info() |> elem(1) |> Map.fetch!(:cwd)

  defp norm_path(path) do
    path = path |> Path.expand() |> String.replace("\\", "/")
    if match?({:win32, _}, :os.type()), do: String.downcase(path), else: path
  end

  defp sleep_plan do
    case :os.type() do
      {:win32, _} ->
        %{
          exe: System.find_executable("ping") || "ping",
          args: ["-n", "30", "127.0.0.1"],
          cwd: nil,
          script: nil
        }

      _ ->
        exe = System.find_executable("sleep") || "/bin/sleep"
        %{exe: exe, args: ["30"], cwd: nil, script: nil}
    end
  end

  defp wait_until(fun, attempts \\ 50)
  defp wait_until(_fun, 0), do: flunk("condition not met within timeout")

  defp wait_until(fun, attempts) do
    if fun.() do
      :ok
    else
      Process.sleep(20)
      wait_until(fun, attempts - 1)
    end
  end
end
