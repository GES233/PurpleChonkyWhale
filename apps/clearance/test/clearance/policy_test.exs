defmodule Clearance.PolicyTest do
  use ExUnit.Case, async: true

  alias Clearance.Policy
  alias PurpleChonkyWhale.Security.Grant

  defp start(opts), do: start_supervised!({Policy, opts})

  defp write_call,
    do: %{name: "write", arguments: %{"file_path" => "a.txt"}, capabilities: [:fs_write]}

  defp write_call(id), do: Map.put(write_call(), :tool_call_id, id)

  defp controlled_asker(test_pid) do
    fn request ->
      asker_pid = self()
      send(test_pid, {:asked, request.tool_call_id, asker_pid})

      receive do
        {:clearance_answer, answer} -> answer
      end
    end
  end

  defp await_queue(policy, expected, attempts \\ 100)

  defp await_queue(policy, expected, attempts) when attempts > 0 do
    if :queue.len(:sys.get_state(policy).queue) == expected do
      :ok
    else
      Process.sleep(5)
      await_queue(policy, expected, attempts - 1)
    end
  end

  defp await_queue(policy, expected, 0) do
    flunk("expected policy queue length #{expected}, got: #{inspect(:sys.get_state(policy))}")
  end

  test "auto-allowed capabilities never reach the asker" do
    test_pid = self()

    policy =
      start(
        auto_allow: [:fs_read],
        asker: fn _request ->
          send(test_pid, :asked)
          :deny
        end
      )

    assert {:allow, %Grant{source: :policy}} =
             Policy.check(policy, %{name: "read", capabilities: [:fs_read]})

    refute_received :asked
  end

  test "a one-shot approval allows the call and stores no lease" do
    policy = start(asker: fn _request -> :once end)

    assert {:allow, %Grant{source: :once}} = Policy.check(policy, write_call())
    assert Policy.leases(policy) == []
  end

  test "a lease answer stores a lease that the next call reuses without asking" do
    {:ok, answers} = Agent.start_link(fn -> [{:lease, 30_000}, :deny] end)

    asker = fn _request -> Agent.get_and_update(answers, fn [head | tail] -> {head, tail} end) end
    policy = start(asker: asker)

    assert {:allow, %Grant{source: :lease}} = Policy.check(policy, write_call())
    assert [%Grant{}] = Policy.leases(policy)

    # If this asked again the agent would answer :deny and the assertion would fail.
    assert {:allow, %Grant{source: :lease}} = Policy.check(policy, write_call())
  end

  test "programmatic leases can be granted and revoked" do
    policy = start(asker: fn _request -> :deny end)

    assert {:ok, %Grant{} = lease} = Policy.grant_lease(policy, [:fs_write], ttl_ms: 60_000)
    assert [^lease] = Policy.leases(policy)

    assert {:allow, _} = Policy.check(policy, write_call())

    assert :ok = Policy.revoke_all(policy)
    assert Policy.leases(policy) == []
    assert {:deny, "denied by user"} = Policy.check(policy, write_call())
  end

  test "no asker means non-interactive fail-closed" do
    policy = start([])

    assert {:deny, reason} = Policy.check(policy, write_call())
    assert reason =~ "requires approval (non-interactive policy)"
  end

  test "a crashing asker fails closed instead of taking the policy down" do
    policy = start(asker: fn _request -> raise "prompt exploded" end)

    assert {:deny, "denied by user"} = Policy.check(policy, write_call())
    assert Process.alive?(policy)
  end

  test "the asker receives the request map built for it" do
    test_pid = self()

    policy =
      start(
        asker: fn request ->
          send(test_pid, {:request, request})
          :deny
        end
      )

    assert {:deny, _} = Policy.check(policy, write_call())
    assert_received {:request, request}
    assert request.tool == "write"
    assert request.leaseable_capabilities == [:fs_write]
    refute request.high_risk?
    assert request.summary =~ "write"
  end

  test "finite timeout kills an active asker and invalidates its late answer" do
    policy = start(asker: controlled_asker(self()))

    task =
      Task.async(fn ->
        Policy.check(policy, write_call("active-timeout"), 40)
      end)

    assert_receive {:asked, "active-timeout", asker_pid}
    asker_monitor = Process.monitor(asker_pid)

    assert {:deny, "policy check timed out"} = Task.await(task)
    assert_receive {:DOWN, ^asker_monitor, :process, ^asker_pid, _reason}

    send(asker_pid, {:clearance_answer, {:lease, 60_000}})
    assert Policy.leases(policy) == []
    assert Process.alive?(policy)
  end

  test "an approval already sent cannot win the result versus timeout cancel race" do
    policy = start(asker: controlled_asker(self()))

    task =
      Task.async(fn ->
        Policy.check(policy, write_call("timeout-race"), 200)
      end)

    assert_receive {:asked, "timeout-race", asker_pid}
    asker_monitor = Process.monitor(asker_pid)
    assert :ok = :sys.suspend(policy)

    send(asker_pid, {:clearance_answer, {:lease, 60_000}})
    assert_receive {:DOWN, ^asker_monitor, :process, ^asker_pid, :normal}
    assert {:deny, "policy check timed out"} = Task.await(task)

    assert :ok = :sys.resume(policy)
    assert Policy.leases(policy) == []
    assert :sys.get_state(policy).active == nil
  end

  test "an unacknowledged finite lease cannot authorize another request" do
    policy = start(asker: controlled_asker(self()))

    first =
      Task.async(fn ->
        Policy.check(policy, write_call("provisional-owner"), 5_000)
      end)

    assert_receive {:asked, "provisional-owner", first_asker}
    assert :erlang.suspend_process(first.pid)

    try do
      send(first_asker, {:clearance_answer, {:lease, 60_000}})
      second = Task.async(fn -> Policy.check(policy, write_call("provisional-reader")) end)

      # The first caller is suspended and therefore cannot ack. Reusing its
      # provisional lease would allow the second call without this new prompt.
      assert_receive {:asked, "provisional-reader", second_asker}
      send(second_asker, {:clearance_answer, :deny})
      assert {:deny, "denied by user"} = Task.await(second)
      assert Policy.leases(policy) == []
    after
      :erlang.resume_process(first.pid)
    end

    assert {:allow, %Grant{source: :lease}} = Task.await(first)
    assert [%Grant{source: :lease}] = Policy.leases(policy)
  end

  test "finite timeout removes a queued request without starting its asker" do
    policy = start(asker: controlled_asker(self()))
    active = Task.async(fn -> Policy.check(policy, write_call("active")) end)
    assert_receive {:asked, "active", active_asker}

    queued =
      Task.async(fn ->
        Policy.check(policy, write_call("queued-timeout"), 40)
      end)

    assert :ok = await_queue(policy, 1)
    assert {:deny, "policy check timed out"} = Task.await(queued)
    assert :ok = await_queue(policy, 0)

    send(active_asker, {:clearance_answer, :once})
    assert {:allow, %Grant{source: :once}} = Task.await(active)
    refute_receive {:asked, "queued-timeout", _asker_pid}, 50
    assert Policy.leases(policy) == []
  end

  test "auto-allow and final deny do not wait behind an active prompt" do
    lint = fn _args, _opts -> %{verdict: :deny, risk: :high, reasons: ["wipe"]} end

    policy =
      start(
        asker: controlled_asker(self()),
        auto_allow: [:fs_read],
        lint: lint,
        lint_tools: ["execute"]
      )

    active = Task.async(fn -> Policy.check(policy, write_call("active")) end)
    assert_receive {:asked, "active", active_asker}

    read = %{name: "read", arguments: %{}, capabilities: [:fs_read]}

    assert {:allow, %Grant{source: :policy}} = Policy.check(policy, read, 200)

    execute = %{
      name: "execute",
      arguments: %{"code" => "rm -rf /"},
      capabilities: [:exec]
    }

    assert {:deny, reason} = Policy.check(policy, execute, 200)
    assert reason =~ "blocked by shell lint: wipe"

    send(active_asker, {:clearance_answer, :deny})
    assert {:deny, "denied by user"} = Task.await(active)
  end

  test "reusing an initial grant preserves every restriction" do
    scoped =
      Grant.new(
        capabilities: [:fs_write, :exec],
        tools: ["write"],
        writable_roots: ["workspace/output"],
        readable_roots: ["workspace/input"],
        allowed_runtimes: ["shell"],
        network?: false,
        expires_at: System.monotonic_time(:millisecond) + 60_000,
        source: :lease,
        reason: "scoped initial lease"
      )

    policy = start(initial_leases: [scoped], asker: fn _request -> :deny end)

    assert {:allow, %Grant{} = returned} = Policy.check(policy, write_call())
    assert returned == scoped
    assert returned.writable_roots == ["workspace/output"]
    assert returned.readable_roots == ["workspace/input"]
    assert returned.allowed_runtimes == ["shell"]
    assert returned.network? == false
    assert returned.expires_at == scoped.expires_at
    assert returned.tools == scoped.tools
  end

  test "programmatic lease rejects zero, negative, and non-integer TTLs" do
    policy = start([])

    for ttl_ms <- [0, -1, 1.5] do
      assert {:error, {:invalid_ttl_ms, ^ttl_ms}} =
               Policy.grant_lease(policy, [:fs_write], ttl_ms: ttl_ms)

      assert Policy.leases(policy) == []
    end

    assert {:ok, %Grant{expires_at: expires_at}} =
             Policy.grant_lease(policy, [:fs_write], ttl_ms: 60_000)

    assert is_integer(expires_at)
  end

  test "startup rejects invalid default and initial tuple TTLs" do
    Process.flag(:trap_exit, true)

    for ttl_ms <- [0, -1] do
      assert {:error, {:invalid_lease_ttl_ms, ^ttl_ms}} =
               Policy.start_link(lease_ttl_ms: ttl_ms)

      assert {:error, {:invalid_initial_lease_ttl_ms, ^ttl_ms}} =
               Policy.start_link(initial_leases: [{[:fs_write], ttl_ms}])
    end
  end

  test "an explicit initial grant without expiry remains permanent" do
    permanent =
      Grant.new(
        capabilities: [:fs_write],
        expires_at: nil,
        source: :lease,
        reason: "deliberately permanent"
      )

    policy = start(initial_leases: [permanent], lease_ttl_ms: 1)

    assert {:allow, ^permanent} = Policy.check(policy, write_call())
    assert [^permanent] = Policy.leases(policy)
  end

  test "revoke_all invalidates the old approval and re-evaluates queued calls" do
    policy = start(asker: controlled_asker(self()))
    active = Task.async(fn -> Policy.check(policy, write_call("before-revoke")) end)
    assert_receive {:asked, "before-revoke", old_asker}

    queued = Task.async(fn -> Policy.check(policy, write_call("queued-revoke")) end)
    assert :ok = await_queue(policy, 1)

    assert :ok = Policy.revoke_all(policy)
    send(old_asker, {:clearance_answer, {:lease, 60_000}})

    assert {:deny, "approval invalidated by revoke_all"} = Task.await(active)
    assert_receive {:asked, "queued-revoke", new_asker}
    assert Policy.leases(policy) == []

    send(new_asker, {:clearance_answer, :once})
    assert {:allow, %Grant{source: :once}} = Task.await(queued)
    assert Policy.leases(policy) == []
  end
end
