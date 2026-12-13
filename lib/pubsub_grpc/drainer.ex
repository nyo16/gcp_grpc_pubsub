defmodule PubsubGrpc.Drainer do
  @moduledoc """
  Supervision-tree child that gracefully drains Pub/Sub gRPC connection pool(s)
  during application shutdown.

  Wraps `GrpcConnectionPool.Drainer` with `:pubsub_grpc` defaults: when `:pool`
  and `:pools` are omitted, it automatically drains the configured Pub/Sub pool
  (`PubsubGrpc.ConnectionPool`, or the custom name set under
  `config :pubsub_grpc, GrpcConnectionPool, pool: [name: ...]`), using the
  pool's configured `:drain_timeout` (default `30_000` ms).

  ## How it works

  OTP supervisors terminate their children in **reverse start order**. When
  placed in your application supervision tree:

  1. Workers/endpoints started **after** `PubsubGrpc.Drainer` stop first (while
     still able to finish in-flight Pub/Sub calls).
  2. `PubsubGrpc.Drainer` terminates next and calls `GrpcConnectionPool.drain/2`
     on each configured pool.
  3. Each pool immediately stops accepting new calls (returning
     `{:error, %PubsubGrpc.Error{code: :connection_error, details: :draining}}`)
     and waits for all active Pub/Sub RPCs to finish up to `:timeout`.
  4. Once drained (or on timeout), `PubsubGrpc.Drainer` exits and OTP proceeds
     to shut down the pool (and `Goth`, if started before the drainer) and
     disconnect all HTTP/2 sockets cleanly.

  ## Usage in an Application Supervision Tree

  ### Default setup (`:pubsub_grpc` starts the pool)

  Place `PubsubGrpc.Drainer` after `Goth` (if used) and before workers or
  endpoints that call `PubsubGrpc`:

      defmodule MyApp.Application do
        use Application

        @impl true
        def start(_type, _args) do
          children = [
            {Goth, name: MyApp.Goth, source: {:metadata, []}},
            {PubsubGrpc.Drainer, timeout: 15_000},
            MyAppWeb.Endpoint
          ]

          Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
        end
      end

  With defaults (`timeout: 30_000` or the pool's configured `:drain_timeout`),
  you can pass the bare module:

      children = [
        {Goth, name: MyApp.Goth, source: {:metadata, []}},
        PubsubGrpc.Drainer,
        MyAppWeb.Endpoint
      ]

  ### Supervising the pool yourself (`config :pubsub_grpc, :start_pool, false`)

  Place `PubsubGrpc.Drainer` **after** `PubsubGrpc` and **before** consumers so
  OTP drains in-flight RPCs before stopping the pool:

      defmodule MyApp.Application do
        use Application

        @impl true
        def start(_type, _args) do
          children = [
            {Goth, name: MyApp.Goth, source: {:metadata, []}},
            PubsubGrpc,
            {PubsubGrpc.Drainer, timeout: 15_000},
            MyAppWeb.Endpoint
          ]

          Supervisor.start_link(children, strategy: :one_for_one, name: MyApp.Supervisor)
        end
      end

  ### Draining multiple pools concurrently

  If your application also runs custom `GrpcConnectionPool` pools alongside the
  default Pub/Sub pool, drain them all concurrently:

      {PubsubGrpc.Drainer,
       pools: [PubsubGrpc.ConnectionPool, MyApp.AnalyticsPubsubPool],
       timeout: 15_000}

  ### Alternative: `c:Application.prep_stop/1`

  If you prefer draining inside your `Application` callback rather than as a
  supervision-tree child, call `PubsubGrpc.drain/1` from `prep_stop/1`.

  ## Options

  - `:pool` — Single pool name atom to drain (default: the configured Pub/Sub
    pool, `PubsubGrpc.ConnectionPool` unless overridden in application env).
  - `:pools` — Non-empty list of pool name atoms to drain concurrently
    (overrides `:pool`).
  - `:timeout` — Maximum time in milliseconds to wait for in-flight RPCs to
    complete (positive integer; default: the configured pool's `:drain_timeout`,
    `30_000`). The child spec automatically sets `shutdown: timeout + 5_000` so
    the parent supervisor gives draining enough time to finish.
  - `:disconnect` — Whether to terminate pool workers immediately after drain
    completes (default: `false`; the supervisor stops the pool next).
  - `:name` — Optional registered process name (`t:GenServer.name/0`).
  - `:id` — Optional supervisor child ID (default: `{PubsubGrpc.Drainer, pools}`).
  """

  alias PubsubGrpc.Config

  @allowed_opts [:pool, :pools, :timeout, :disconnect, :name, :id]

  @doc """
  Returns a child specification with `shutdown` sized to cover `:timeout`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts \\ []) do
    {pools, drainer_opts, id} = resolve_opts!(opts)
    spec = GrpcConnectionPool.Drainer.child_spec(drainer_opts)

    %{spec | id: id || {__MODULE__, pools}, start: {__MODULE__, :start_link, [drainer_opts]}}
  end

  @doc """
  Starts the drainer process.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {_pools, drainer_opts, _id} = resolve_opts!(opts)
    GrpcConnectionPool.Drainer.start_link(drainer_opts)
  end

  # Option resolution & validation

  defp resolve_opts!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "PubsubGrpc.Drainer expects a keyword list, got: #{inspect(opts)}"
    end

    check_unknown_opts!(opts)

    {pools, pool_opt} = resolve_pools!(opts)
    timeout = resolve_timeout!(opts)
    disconnect = resolve_disconnect!(opts)
    name = resolve_name!(opts)
    id = Keyword.get(opts, :id)

    drainer_opts =
      [pool_opt, {:timeout, timeout}]
      |> maybe_put(:disconnect, disconnect)
      |> maybe_put(:name, name)

    {pools, drainer_opts, id}
  end

  defp resolve_opts!(opts) do
    raise ArgumentError, "PubsubGrpc.Drainer expects a keyword list, got: #{inspect(opts)}"
  end

  defp check_unknown_opts!(opts) do
    unknown = for {key, _} <- opts, key not in @allowed_opts, uniq: true, do: key

    if unknown != [] do
      raise ArgumentError,
            "PubsubGrpc.Drainer got unknown option(s) #{inspect(unknown)}; " <>
              "accepted: #{inspect(@allowed_opts)}"
    end
  end

  defp resolve_pools!(opts) do
    case Keyword.fetch(opts, :pools) do
      {:ok, nil} ->
        resolve_single_pool!(opts)

      {:ok, pools} when is_list(pools) and pools != [] ->
        validate_pool_list!(pools)
        {pools, {:pools, pools}}

      {:ok, other} ->
        raise ArgumentError,
              "PubsubGrpc.Drainer :pools must be a non-empty list of pool name atoms, " <>
                "got: #{inspect(other)}"

      :error ->
        resolve_single_pool!(opts)
    end
  end

  defp resolve_single_pool!(opts) do
    case Keyword.get(opts, :pool) do
      nil ->
        pool = Config.pool_name()
        {[pool], {:pool, pool}}

      pool when is_atom(pool) and not is_boolean(pool) ->
        {[pool], {:pool, pool}}

      other ->
        raise ArgumentError,
              "PubsubGrpc.Drainer :pool must be a pool name atom, got: #{inspect(other)}"
    end
  end

  defp validate_pool_list!(pools) do
    unless Enum.all?(pools, &(is_atom(&1) and not is_nil(&1) and not is_boolean(&1))) do
      raise ArgumentError,
            "PubsubGrpc.Drainer :pools must be a non-empty list of pool name atoms, " <>
              "got: #{inspect(pools)}"
    end
  end

  defp resolve_timeout!(opts) do
    case Keyword.get(opts, :timeout) do
      nil ->
        Config.drain_timeout()

      timeout when is_integer(timeout) and timeout > 0 ->
        timeout

      other ->
        raise ArgumentError,
              "PubsubGrpc.Drainer :timeout must be a positive integer (milliseconds), " <>
                "got: #{inspect(other)}"
    end
  end

  defp resolve_disconnect!(opts) do
    case Keyword.fetch(opts, :disconnect) do
      :error ->
        nil

      {:ok, value} when is_boolean(value) ->
        value

      {:ok, other} ->
        raise ArgumentError,
              "PubsubGrpc.Drainer :disconnect must be a boolean, got: #{inspect(other)}"
    end
  end

  defp resolve_name!(opts) do
    case Keyword.get(opts, :name) do
      nil ->
        nil

      name when is_atom(name) and not is_boolean(name) ->
        name

      {:global, _} = name ->
        name

      {:via, mod, _} = name when is_atom(mod) ->
        name

      other ->
        raise ArgumentError,
              "PubsubGrpc.Drainer :name must be a valid GenServer name, got: #{inspect(other)}"
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: opts ++ [{key, value}]
end
