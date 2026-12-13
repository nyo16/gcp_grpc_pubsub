defmodule PubsubGrpc.DrainerTest do
  # Sync for tests that temporarily override Config in :persistent_term.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import PubsubGrpc.Eventually, only: [eventually: 1]

  alias PubsubGrpc.{Client, Config, Drainer, Error}

  describe "PubsubGrpc.Drainer.child_spec/1" do
    test "defaults to the configured pool name and drain_timeout with 5s shutdown margin" do
      spec = Drainer.child_spec([])

      assert %{
               id: {Drainer, [PubsubGrpc.ConnectionPool]},
               start: {Drainer, :start_link, [opts]},
               type: :worker,
               restart: :permanent,
               shutdown: 35_000
             } = spec

      assert Keyword.get(opts, :pool) == PubsubGrpc.ConnectionPool
      assert Keyword.get(opts, :timeout) == 30_000

      # Bare module child spec works identically.
      assert Supervisor.child_spec(Drainer, []) == spec
    end

    test "inherits custom pool name and drain_timeout from resolved Config" do
      original = Config.resolve(Application.get_all_env(:pubsub_grpc))
      on_exit(fn -> Config.put(original) end)

      custom =
        Config.resolve([
          {GrpcConnectionPool,
           [
             endpoint: [type: :local, host: "localhost", port: 8085],
             pool: [name: MyApp.CustomPubsubPool, drain_timeout: 12_000]
           ]}
        ])

      Config.put(custom)

      spec = Drainer.child_spec([])
      assert spec.id == {Drainer, [MyApp.CustomPubsubPool]}
      assert spec.shutdown == 17_000
      assert {Drainer, :start_link, [opts]} = spec.start
      assert opts[:pool] == MyApp.CustomPubsubPool
      assert opts[:timeout] == 12_000
    end

    test "accepts custom :pool, :pools, :timeout, :disconnect, :name, and :id" do
      spec =
        Drainer.child_spec(
          pools: [:pool_a, :pool_b],
          timeout: 10_000,
          disconnect: true,
          name: :my_drainer,
          id: :custom_drainer_id
        )

      assert spec.id == :custom_drainer_id
      assert spec.shutdown == 15_000
      assert {Drainer, :start_link, [opts]} = spec.start
      assert opts[:pools] == [:pool_a, :pool_b]
      assert opts[:timeout] == 10_000
      assert opts[:disconnect] == true
      assert opts[:name] == :my_drainer
    end

    test "rejects invalid options with ArgumentError" do
      invalid_cases = [
        {:not_a_keyword, ~r/keyword list/},
        {[unknown_opt: 1], ~r/unknown option/},
        {[pool: "not_an_atom"], ~r/:pool must be/},
        {[pool: true], ~r/:pool must be/},
        {[pools: []], ~r/:pools must be/},
        {[pools: [:ok_pool, "bad"]], ~r/:pools must be/},
        {[pools: [nil]], ~r/:pools must be/},
        {[timeout: 0], ~r/:timeout must be/},
        {[timeout: -5], ~r/:timeout must be/},
        {[timeout: :infinity], ~r/:timeout must be/},
        {[timeout: "5s"], ~r/:timeout must be/},
        {[disconnect: :yes], ~r/:disconnect must be/},
        {[name: 123], ~r/:name must be/}
      ]

      for {opts, pattern} <- invalid_cases do
        assert_raise ArgumentError, pattern, fn -> Drainer.child_spec(opts) end
      end
    end
  end

  describe "PubsubGrpc.drain/1" do
    test "returns {:error, :pool_not_found} when the pool is not running" do
      assert {:error, :pool_not_found} =
               PubsubGrpc.drain(pool: :"missing_pool_#{System.unique_integer([:positive])}")
    end

    test "drains an idle pool immediately and rejects subsequent calls with :draining" do
      pool = start_fake_connected_pool()

      assert :ok = PubsubGrpc.drain(pool: pool, timeout: 1_000)
      assert %{status: :draining} = PubsubGrpc.pool_status(pool: pool)

      # Subsequent calls fail fast (do not sleep in await_ready) with :draining.
      {elapsed_us, result} =
        :timer.tc(fn ->
          PubsubGrpc.list_topics("my-project", pool: pool, timeout: 5_000)
        end)

      assert {:error, %Error{code: :connection_error, details: :draining}} = result
      assert elapsed_us < 200_000
    end

    test "waits for in-flight PubsubGrpc.execute/2 calls to finish before returning :ok" do
      pool = start_fake_connected_pool()
      parent = self()

      rpc_task =
        Task.async(fn ->
          PubsubGrpc.execute(
            fn _channel ->
              send(parent, {:rpc_started, self()})

              receive do
                :finish -> {:ok, :done}
              end
            end,
            pool: pool
          )
        end)

      assert_receive {:rpc_started, rpc_pid}, 2_000
      assert %{in_flight: 1} = PubsubGrpc.pool_status(pool: pool)

      drain_task = Task.async(fn -> PubsubGrpc.drain(pool: pool, timeout: 5_000) end)

      # Wait until the pool enters draining state while the RPC is still running.
      eventually(fn -> PubsubGrpc.pool_status(pool: pool).status == :draining end)
      assert nil == Task.yield(drain_task, 30)

      # New calls are rejected immediately while draining.
      assert {:error, %Error{code: :connection_error, details: :draining}} =
               PubsubGrpc.execute(fn _ -> :should_not_run end, pool: pool)

      # Release the in-flight RPC; both the RPC and drain complete cleanly.
      send(rpc_pid, :finish)
      assert {:ok, :done} = Task.await(rpc_task, 2_000)
      assert :ok = Task.await(drain_task, 2_000)
      assert %{in_flight: 0, status: :draining} = PubsubGrpc.pool_status(pool: pool)
    end

    test "returns {:error, {:timeout, remaining}} when an in-flight RPC outlives :timeout" do
      pool = start_fake_connected_pool()
      parent = self()

      rpc_task =
        Task.async(fn ->
          PubsubGrpc.execute(
            fn _channel ->
              send(parent, {:rpc_started, self()})

              receive do
                :finish -> {:ok, :late}
              end
            end,
            pool: pool
          )
        end)

      assert_receive {:rpc_started, rpc_pid}, 2_000

      assert {:error, {:timeout, 1}} = PubsubGrpc.drain(pool: pool, timeout: 80)

      send(rpc_pid, :finish)
      assert {:ok, :late} = Task.await(rpc_task, 2_000)
    end

    test "validates options and rejects invalid values with ArgumentError" do
      for {opts, pattern} <- [
            {:bad, ~r/keyword list/},
            {[foo: 1], ~r/unknown option/},
            {[pool: "bad"], ~r/:pool/},
            {[timeout: 0], ~r/:timeout/},
            {[timeout: :infinity], ~r/:timeout/},
            {[disconnect: :yes], ~r/:disconnect/}
          ] do
        assert_raise ArgumentError, pattern, fn -> PubsubGrpc.drain(opts) end
      end
    end

    test "accepts disconnect: true and timeout: nil" do
      pool = start_fake_connected_pool()
      assert :ok = PubsubGrpc.drain(pool: pool, timeout: nil, disconnect: true)
      assert %{status: :draining} = PubsubGrpc.pool_status(pool: pool)
    end
  end

  describe "PubsubGrpc.Drainer in a supervision tree" do
    test "drains in-flight RPCs before the supervisor stops the pool" do
      pool = unique_pool_name()
      config = fake_pool_config(pool)
      parent = self()

      {:ok, sup} =
        Supervisor.start_link(
          [
            {GrpcConnectionPool, config},
            {Drainer, pool: pool, timeout: 5_000}
          ],
          strategy: :one_for_one
        )

      register_fake_channel!(pool)

      rpc_task =
        Task.async(fn ->
          PubsubGrpc.execute(
            fn _channel ->
              send(parent, {:rpc_started, self()})

              receive do
                :finish -> {:ok, :completed_during_drain}
              end
            end,
            pool: pool
          )
        end)

      assert_receive {:rpc_started, rpc_pid}, 2_000

      # Trigger supervisor shutdown in a separate task; OTP stops Drainer first.
      stop_task = Task.async(fn -> Supervisor.stop(sup, :normal, 10_000) end)

      # Pool flips to :draining while still alive waiting for rpc_task.
      eventually(fn -> PubsubGrpc.pool_status(pool: pool).status == :draining end)
      assert nil == Task.yield(stop_task, 30)

      # Finish the in-flight RPC -> Drainer exits -> Supervisor stops the pool.
      send(rpc_pid, :finish)
      assert {:ok, :completed_during_drain} = Task.await(rpc_task, 2_000)
      assert :ok = Task.await(stop_task, 5_000)
      assert %{error: :pool_not_found} = PubsubGrpc.pool_status(pool: pool)
    end

    test "drains multiple pools concurrently on supervisor shutdown" do
      pool_a = unique_pool_name()
      pool_b = unique_pool_name()
      parent = self()

      {:ok, sup} =
        Supervisor.start_link(
          [
            {GrpcConnectionPool, fake_pool_config(pool_a)},
            {GrpcConnectionPool, fake_pool_config(pool_b)},
            {Drainer, pools: [pool_a, pool_b], timeout: 5_000}
          ],
          strategy: :one_for_one
        )

      register_fake_channel!(pool_a)
      register_fake_channel!(pool_b)

      tasks =
        for pool <- [pool_a, pool_b] do
          Task.async(fn ->
            PubsubGrpc.execute(
              fn _ch ->
                send(parent, {:started, pool, self()})

                receive do
                  :finish -> {:ok, pool}
                end
              end,
              pool: pool
            )
          end)
        end

      assert_receive {:started, ^pool_a, pid_a}, 2_000
      assert_receive {:started, ^pool_b, pid_b}, 2_000

      stop_task = Task.async(fn -> Supervisor.stop(sup, :normal, 10_000) end)

      eventually(fn ->
        PubsubGrpc.pool_status(pool: pool_a).status == :draining and
          PubsubGrpc.pool_status(pool: pool_b).status == :draining
      end)

      send(pid_a, :finish)
      send(pid_b, :finish)

      assert [{:ok, ^pool_a}, {:ok, ^pool_b}] = Task.await_many(tasks, 2_000)
      assert :ok = Task.await(stop_task, 5_000)
    end

    test "logs a warning and still stops cleanly if drain times out" do
      pool = unique_pool_name()
      parent = self()

      {:ok, sup} =
        Supervisor.start_link(
          [
            {GrpcConnectionPool, fake_pool_config(pool)},
            {Drainer, pool: pool, timeout: 80}
          ],
          strategy: :one_for_one
        )

      register_fake_channel!(pool)

      rpc_task =
        Task.async(fn ->
          PubsubGrpc.execute(
            fn _ch ->
              send(parent, {:rpc_started, self()})

              receive do
                :finish -> :ok
              end
            end,
            pool: pool
          )
        end)

      assert_receive {:rpc_started, rpc_pid}, 2_000

      log =
        capture_log(fn ->
          assert :ok = Supervisor.stop(sup, :normal, 5_000)
        end)

      assert log =~ "Timed out draining gRPC pool"
      assert %{error: :pool_not_found} = PubsubGrpc.pool_status(pool: pool)

      send(rpc_pid, :finish)
      assert {:ok, :ok} = Task.await(rpc_task, 2_000)
    end
  end

  describe "Client.execute/2 with GrpcConnectionPool.with_channel/2" do
    test "preserves raw callback return values including {:error, :not_connected} and {:error, :draining}" do
      pool = start_fake_connected_pool()

      assert {:ok, {:error, :not_connected}} =
               Client.execute(fn _ch -> {:error, :not_connected} end, pool: pool)

      assert {:ok, {:error, :draining}} =
               Client.execute(fn _ch -> {:error, :draining} end, pool: pool)

      assert {:ok, {:error, %GRPC.RPCError{status: 14, message: "down"}}} =
               Client.execute(
                 fn _ch -> {:error, %GRPC.RPCError{status: 14, message: "down"}} end,
                 pool: pool
               )
    end

    test "releases in-flight slot even when the callback raises" do
      pool = start_fake_connected_pool()

      assert_raise RuntimeError, "boom", fn ->
        PubsubGrpc.execute(fn _ch -> raise "boom" end, pool: pool)
      end

      assert %{in_flight: 0} = PubsubGrpc.pool_status(pool: pool)
      assert :ok = PubsubGrpc.drain(pool: pool, timeout: 1_000)
    end

    test "catches Mint adapter connection-process exits and returns :unavailable" do
      pool = start_fake_connected_pool()
      headers = [{"authorization", "Bearer ya29.MINT_SECRET"}]

      for {reason, message, tag} <- [
            {:timeout,
             {:request, "POST", "/google.pubsub.v1.Publisher/Publish", headers, "body", []},
             :timeout},
            {:timeout,
             {:request, "POST", "/google.pubsub.v1.Publisher/Publish", :redacted, :redacted, []},
             :timeout},
            {:noproc, {:stream_body, make_ref(), :redacted}, :noproc},
            {{:shutdown, :closed}, {:cancel_request, make_ref()}, :shutdown}
          ] do
        assert {:error, %Error{code: :unavailable, details: ^tag} = error} =
                 PubsubGrpc.execute(
                   fn _ch -> exit({reason, {GenServer, :call, [self(), message, 5_000]}}) end,
                   pool: pool
                 )

        refute inspect(error, structs: false) =~ "MINT_SECRET"
      end

      assert %{in_flight: 0} = PubsubGrpc.pool_status(pool: pool)
    end
  end

  # Helpers

  defp unique_pool_name do
    :"pubsub_grpc_drainer_test_pool_#{System.unique_integer([:positive])}"
  end

  defp fake_pool_config(pool_name) do
    {:ok, config} =
      GrpcConnectionPool.Config.new(
        endpoint: [type: :local, host: "localhost", port: 1],
        pool: [size: 1, name: pool_name],
        connection: [
          ping_interval: nil,
          suppress_connection_errors: true,
          backoff_min: 60_000,
          backoff_max: 60_000
        ]
      )

    config
  end

  defp start_fake_connected_pool do
    pool = unique_pool_name()
    start_supervised!({GrpcConnectionPool, fake_pool_config(pool)})
    register_fake_channel!(pool)
    pool
  end

  defp register_fake_channel!(pool) do
    # Wait until PoolState is up, then register a synthetic plaintext channel
    # owned by a dedicated linked dummy process so PoolState's worker monitor
    # stays alive for the test's lifetime.
    eventually(fn -> Process.whereis(GrpcConnectionPool.PoolState.process_name(pool)) != nil end)

    holder = start_supervised!({Task, fn -> Process.sleep(:infinity) end}, id: {:holder, pool})

    {:ok, _slot} =
      GrpcConnectionPool.PoolState.register_channel(pool, holder, %GRPC.Channel{scheme: "http"})

    :ok
  end
end
