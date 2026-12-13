defmodule PubsubGrpc do
  @moduledoc """
  Google Cloud Pub/Sub gRPC client with connection pooling.

  Provides a high-level API for Pub/Sub operations including topic and subscription
  management, message publishing, pulling, acknowledgment, and schema management.

  ## Configuration

  ### Production (Google Cloud)

  Tokens come from one of two sources:

    * [Goth](https://hex.pm/packages/goth) (recommended). Start a Goth process in
      your supervision tree and point the library at it:

          config :pubsub_grpc, :goth, MyApp.Goth

      GCE/GKE metadata and service account keys (e.g. the file named by
      `GOOGLE_APPLICATION_CREDENTIALS`) work through Goth's sources:
      `source: {:metadata, []}` or `source: {:service_account, credentials}`.
    * The gcloud CLI (`gcloud auth application-default print-access-token`), used
      when `:goth` is not set. For development only: each refresh forks a `gcloud`
      process.

  Tokens are cached and refreshed in the background shortly before they expire.

  ### Development/Test (Local Emulator)

      config :pubsub_grpc, :emulator, host: "localhost", port: 8085

  ### Pool size

  The pool has 5 connections by default (`config :pubsub_grpc, :default_pool_size, n`,
  or `pool: [size: n]` under `config :pubsub_grpc, GrpcConnectionPool`). grpc
  serializes request starts per connection process, and a long-polling `pull/4`
  holds a connection's stream until it returns, so size the pool to at least
  your number of concurrent pulls plus headroom for other calls.

  ### Timeouts

      # Global default (30s by default): a positive integer (ms) or :infinity,
      # read at application start. An invalid value fails startup.
      config :pubsub_grpc, :default_timeout, 30_000

  ### Supervising the connection pool yourself

  By default the `:pubsub_grpc` application starts the connection pool. To start
  it in your own supervision tree instead (for example to control start order),
  disable the built-in pool and add `PubsubGrpc` as a child:

      # config/config.exs
      config :pubsub_grpc, :start_pool, false

      # MyApp.Application
      children = [
        PubsubGrpc,
        {PubsubGrpc.Drainer, timeout: 15_000},
        # ... processes that use PubsubGrpc
      ]

  The pool is configured from the same application env as the built-in one (see
  `PubsubGrpc.Application`). See `child_spec/1`.

  ### Graceful shutdown (draining)

  Add `PubsubGrpc.Drainer` to your application supervision tree so in-flight
  Pub/Sub RPCs finish before the pool disconnects on shutdown. Place it after
  `Goth` (and after `PubsubGrpc` when `start_pool: false`) and before workers or
  endpoints that issue Pub/Sub calls:

      children = [
        {Goth, name: MyApp.Goth, source: {:metadata, []}},
        {PubsubGrpc.Drainer, timeout: 15_000},
        MyAppWeb.Endpoint
      ]

  You can also call `PubsubGrpc.drain/1` directly (for example from
  `c:Application.prep_stop/1`). See `PubsubGrpc.Drainer` for details and
  multi-pool examples.

  ## Common options

  Every operation takes a trailing keyword list `opts` that accepts:

    * `:timeout` - deadline for the gRPC call itself, in milliseconds (default:
      the `:default_timeout` app env, 30_000). Waits before the call are not
      included and come on top of it: up to `min(timeout, 2_000)` for a pool
      connection when none is ready, and up to `:auth_timeout` (10 s by
      default) for a token fetch on a cache miss. `:timeout` bounds the RPC
      deadline only: when the connection process is unresponsive, the call can
      block up to ~5 s more (grpc gun adapter) and then returns
      `{:error, %PubsubGrpc.Error{code: :unavailable}}`.
    * `:pool` - name of the connection pool to use (default: the configured pool,
      `PubsubGrpc.ConnectionPool` unless set in `config :pubsub_grpc, GrpcConnectionPool`).
      The auth token is attached only if the checked-out connection uses TLS, so
      any TLS pool passed as `:pool` receives the bearer token: only point it at
      trusted Google endpoints.

  Operations with their own options (e.g. `list_topics/2`, `pull/4`) accept the
  common options in the same keyword list. Option keys an operation does not
  accept, and ill-typed values (e.g. `timeout: "5s"`), are rejected with
  `{:error, %PubsubGrpc.Error{code: :validation_error}}` before any request is
  made. Duplicate keys are allowed; the first one wins.

  ## Request limits

  Requests that are certain to exceed a Pub/Sub limit are rejected locally with
  `{:error, %PubsubGrpc.Error{code: :validation_error}}` and a message naming the
  limit: at most 1,000 messages and 10 MiB of message data and attribute keys and
  values per `publish/4`, and 512 KiB of ack IDs per `acknowledge/4`,
  `modify_ack_deadline/5` and `nack/4`
  ([Pub/Sub quotas](https://cloud.google.com/pubsub/quotas#resource_limits)).

  ## Error Handling

  All functions return `{:ok, result}` or `{:error, %PubsubGrpc.Error{}}`.
  Pattern match on the error code for specific handling:

      case PubsubGrpc.create_topic("my-project", "my-topic") do
        {:ok, topic} -> topic
        {:error, %PubsubGrpc.Error{code: :already_exists}} -> "already exists"
        {:error, %PubsubGrpc.Error{code: :unauthenticated}} -> "auth failed"
        {:error, %PubsubGrpc.Error{} = err} -> "Error: \#{err}"
      end

  ## Examples

      # Create a topic
      {:ok, topic} = PubsubGrpc.create_topic("my-project", "my-topic")

      # Publish messages
      messages = [%{data: "Hello", attributes: %{"source" => "app"}}]
      {:ok, response} = PubsubGrpc.publish("my-project", "my-topic", messages)

      # Create subscription and pull
      {:ok, sub} = PubsubGrpc.create_subscription("my-project", "my-topic", "my-sub")
      {:ok, messages} = PubsubGrpc.pull("my-project", "my-sub", 10)

      # Acknowledge
      ack_ids = Enum.map(messages, & &1.ack_id)
      :ok = PubsubGrpc.acknowledge("my-project", "my-sub", ack_ids)

      # Per-call timeout
      {:ok, topic} = PubsubGrpc.get_topic("my-project", "my-topic", timeout: 5_000)

  """

  alias PubsubGrpc.{Client, Config, Error, Request, Result, Schema, Telemetry, Validation}
  alias PubsubGrpc.Proto.Google.Pubsub.V1, as: PubsubV1
  alias PubsubV1.Publisher.Stub, as: PublisherStub
  alias PubsubV1.Subscriber.Stub, as: SubscriberStub

  # Per-call option keys accepted by each kind of operation.
  @common_opts [:timeout, :pool]
  @list_opts @common_opts ++ [:page_size, :page_token]
  @create_subscription_opts @common_opts ++ [:ack_deadline_seconds]

  @typedoc "A Pub/Sub topic (`%PubsubGrpc.Proto.Google.Pubsub.V1.Topic{}`)."
  @type topic :: %PubsubGrpc.Proto.Google.Pubsub.V1.Topic{}

  @typedoc "A Pub/Sub subscription (`%PubsubGrpc.Proto.Google.Pubsub.V1.Subscription{}`)."
  @type subscription :: %PubsubGrpc.Proto.Google.Pubsub.V1.Subscription{}

  @typedoc "A gRPC channel checked out from the pool (`%GRPC.Channel{}`), as passed to `execute/2` callbacks."
  @type channel :: %GRPC.Channel{}

  @typedoc "A Pub/Sub schema (`%PubsubGrpc.Proto.Google.Pubsub.V1.Schema{}`)."
  @type schema :: %PubsubGrpc.Proto.Google.Pubsub.V1.Schema{}

  @typedoc "Response of `validate_schema/4` (`%PubsubGrpc.Proto.Google.Pubsub.V1.ValidateSchemaResponse{}`)."
  @type validate_schema_response :: %PubsubGrpc.Proto.Google.Pubsub.V1.ValidateSchemaResponse{}

  @typedoc "Response of `validate_message/5` and `validate_message_with_schema/6` (`%PubsubGrpc.Proto.Google.Pubsub.V1.ValidateMessageResponse{}`)."
  @type validate_message_response :: %PubsubGrpc.Proto.Google.Pubsub.V1.ValidateMessageResponse{}

  @typedoc "A schema type: Protocol Buffer or Avro."
  @type schema_type :: :protocol_buffer | :avro

  @typedoc "A message encoding for schema validation."
  @type encoding :: :json | :binary

  @doc """
  Child spec for the Pub/Sub connection pool, configured from the `:pubsub_grpc`
  application env exactly like the pool the application starts by default.

  Use it with `config :pubsub_grpc, :start_pool, false`; otherwise the pool is
  already running and starting a second one fails. Takes no options:
  `PubsubGrpc` and `{PubsubGrpc, []}` are equivalent.
  """
  @spec child_spec([]) :: Supervisor.child_spec()
  def child_spec([]) do
    Supervisor.child_spec({GrpcConnectionPool, Config.pool_config()}, id: __MODULE__)
  end

  @doc """
  Status of the connection pool, as reported by `GrpcConnectionPool.status/1`
  (e.g. `%{status: :healthy, current_size: 5, expected_size: 5, in_flight: 0, ...}`,
  or `%{error: :pool_not_found}` if the pool is not running).

  ## Options
  - `:pool` - pool name (default: the configured pool, `PubsubGrpc.ConnectionPool`
    unless set in `config :pubsub_grpc, GrpcConnectionPool`)
  """
  @spec pool_status(keyword()) :: map()
  def pool_status(opts \\ []) do
    GrpcConnectionPool.status(opts[:pool] || Config.pool_name())
  end

  @drain_opts [:pool, :timeout, :disconnect]

  @doc """
  Gracefully drains the connection pool before shutdown, delegating to
  `GrpcConnectionPool.drain/2`.

  Marks the pool as draining so new calls immediately fail with
  `{:error, %PubsubGrpc.Error{code: :connection_error, details: :draining}}`,
  then waits for in-flight RPCs to complete up to `:timeout` ms.

  For OTP supervision trees, prefer adding `PubsubGrpc.Drainer` to your
  application children. Use `drain/1` directly when orchestrating shutdown in
  `c:Application.prep_stop/1` or custom shutdown hooks.

  ## Options
  - `:pool` - pool name (default: the configured pool, `PubsubGrpc.ConnectionPool`
    unless set in `config :pubsub_grpc, GrpcConnectionPool`)
  - `:timeout` - maximum time in milliseconds to wait for in-flight RPCs to
    finish (positive integer; default: the pool's configured `:drain_timeout`,
    `30_000`)
  - `:disconnect` - if `true`, terminates pool workers immediately after drain
    completes (default: `false`)

  ## Returns
  - `:ok` - all in-flight RPCs finished before `:timeout`
  - `{:error, {:timeout, remaining}}` - `:timeout` elapsed with `remaining`
    RPCs still in flight
  - `{:error, :pool_not_found}` - the pool is not running

  ## Examples

      # In MyApp.Application
      @impl true
      def prep_stop(state) do
        PubsubGrpc.drain(timeout: 15_000)
        state
      end

  """
  @spec drain(keyword()) ::
          :ok | {:error, {:timeout, non_neg_integer()}} | {:error, :pool_not_found}
  def drain(opts \\ []) do
    {pool, drain_opts} = validate_drain_opts!(opts)
    GrpcConnectionPool.drain(pool, drain_opts)
  end

  defp validate_drain_opts!(opts) when is_list(opts) do
    unless Keyword.keyword?(opts) do
      raise ArgumentError, "PubsubGrpc.drain/1 expects a keyword list, got: #{inspect(opts)}"
    end

    unknown = for {key, _} <- opts, key not in @drain_opts, uniq: true, do: key

    if unknown != [] do
      raise ArgumentError,
            "PubsubGrpc.drain/1 got unknown option(s) #{inspect(unknown)}; " <>
              "accepted: #{inspect(@drain_opts)}"
    end

    pool =
      case Keyword.get(opts, :pool) do
        nil ->
          Config.pool_name()

        name when is_atom(name) and not is_boolean(name) ->
          name

        other ->
          raise ArgumentError,
                "PubsubGrpc.drain/1 :pool must be an atom, got: #{inspect(other)}"
      end

    drain_opts =
      []
      |> put_drain_timeout!(Keyword.get(opts, :timeout))
      |> put_drain_disconnect!(Keyword.fetch(opts, :disconnect))

    {pool, drain_opts}
  end

  defp validate_drain_opts!(opts) do
    raise ArgumentError, "PubsubGrpc.drain/1 expects a keyword list, got: #{inspect(opts)}"
  end

  defp put_drain_timeout!(acc, nil), do: acc
  defp put_drain_timeout!(acc, t) when is_integer(t) and t > 0, do: [{:timeout, t} | acc]

  defp put_drain_timeout!(_acc, other) do
    raise ArgumentError,
          "PubsubGrpc.drain/1 :timeout must be a positive integer (milliseconds), got: #{inspect(other)}"
  end

  defp put_drain_disconnect!(acc, :error), do: acc
  defp put_drain_disconnect!(acc, {:ok, v}) when is_boolean(v), do: [{:disconnect, v} | acc]

  defp put_drain_disconnect!(_acc, {:ok, other}) do
    raise ArgumentError,
          "PubsubGrpc.drain/1 :disconnect must be a boolean, got: #{inspect(other)}"
  end

  # Topics

  @doc """
  Creates a new Pub/Sub topic.

  ## Parameters
  - `project_id` - Google Cloud project ID
  - `topic_id` - Topic identifier (without full path)
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, %PubsubGrpc.Proto.Google.Pubsub.V1.Topic{}}` on success
  - `{:error, %PubsubGrpc.Error{code: :already_exists}}` if topic exists
  - `{:error, %PubsubGrpc.Error{}}` on other errors

  """
  @spec create_topic(String.t(), String.t(), keyword()) ::
          {:ok, topic()} | {:error, Error.t()}
  def create_topic(project_id, topic_id, opts \\ []) do
    Telemetry.span(%{operation: :create_topic, project_id: project_id, topic_id: topic_id}, fn ->
      do_create_topic(project_id, topic_id, opts)
    end)
  end

  defp do_create_topic(project_id, topic_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_topic_id(topic_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.Topic{name: Request.topic_path(project_id, topic_id)}

      fn channel, grpc_opts -> PublisherStub.create_topic(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap()
    end
  end

  @doc """
  Gets details of a topic.

  Accepts the [common options](#module-common-options).

  ## Returns
  - `{:ok, %PubsubGrpc.Proto.Google.Pubsub.V1.Topic{}}` on success
  - `{:error, %PubsubGrpc.Error{code: :not_found}}` if topic doesn't exist

  """
  @spec get_topic(String.t(), String.t(), keyword()) ::
          {:ok, topic()} | {:error, Error.t()}
  def get_topic(project_id, topic_id, opts \\ []) do
    Telemetry.span(%{operation: :get_topic, project_id: project_id, topic_id: topic_id}, fn ->
      do_get_topic(project_id, topic_id, opts)
    end)
  end

  defp do_get_topic(project_id, topic_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_topic_id(topic_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.GetTopicRequest{topic: Request.topic_path(project_id, topic_id)}

      fn channel, grpc_opts -> PublisherStub.get_topic(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap()
    end
  end

  @doc """
  Deletes a Pub/Sub topic.

  Accepts the [common options](#module-common-options).

  ## Returns
  - `:ok` on success
  - `{:error, %PubsubGrpc.Error{}}` on error

  """
  @spec delete_topic(String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def delete_topic(project_id, topic_id, opts \\ []) do
    Telemetry.span(%{operation: :delete_topic, project_id: project_id, topic_id: topic_id}, fn ->
      do_delete_topic(project_id, topic_id, opts)
    end)
  end

  defp do_delete_topic(project_id, topic_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_topic_id(topic_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.DeleteTopicRequest{topic: Request.topic_path(project_id, topic_id)}

      fn channel, grpc_opts -> PublisherStub.delete_topic(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_empty()
    end
  end

  @doc """
  Lists topics in a project.

  ## Options
  - `:page_size` - Maximum number of topics to return
  - `:page_token` - Token for pagination
  - [common options](#module-common-options)

  ## Returns
  - `{:ok, %{topics: [topic], next_page_token: token}}`

  """
  @spec list_topics(String.t(), keyword()) ::
          {:ok, %{topics: list(), next_page_token: String.t()}} | {:error, Error.t()}
  def list_topics(project_id, opts \\ []) do
    Telemetry.span(%{operation: :list_topics, project_id: project_id}, fn ->
      do_list_topics(project_id, opts)
    end)
  end

  defp do_list_topics(project_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @list_opts) do
      request = %PubsubV1.ListTopicsRequest{
        project: Request.project_path(project_id),
        page_size: Request.page_size(opts),
        page_token: Request.page_token(opts)
      }

      fn channel, grpc_opts -> PublisherStub.list_topics(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_list(:topics, :next_page_token)
    end
  end

  # Publishing

  @doc """
  Publishes messages to a topic.

  ## Parameters
  - `messages` - Non-empty list of message maps, each with `:data` (binary)
    and/or `:attributes` (map). At most 1,000 messages and 10 MiB of data and
    attributes (see [Request limits](#module-request-limits)).
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, %{message_ids: [String.t()]}}`

  ## Examples

      messages = [
        %{data: "Hello World", attributes: %{"source" => "app"}},
        %{data: "Another message"}
      ]
      {:ok, response} = PubsubGrpc.publish("my-project", "my-topic", messages)

  """
  @spec publish(String.t(), String.t(), [map()], keyword()) ::
          {:ok, %{message_ids: [String.t()]}} | {:error, Error.t()}
  def publish(project_id, topic_id, messages, opts \\ []) do
    # Validates and builds the request messages in one pass, before the span, so
    # the span metadata can carry the message count.
    prepared = Validation.build_publish_messages(messages)

    message_count =
      case prepared do
        {:ok, _messages, count} -> count
        {:error, _} -> Validation.list_length(messages)
      end

    Telemetry.span(
      %{
        operation: :publish,
        project_id: project_id,
        topic_id: topic_id,
        message_count: message_count
      },
      fn -> do_publish(project_id, topic_id, prepared, opts) end
    )
  end

  defp do_publish(project_id, topic_id, prepared, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_topic_id(topic_id),
         {:ok, pubsub_messages, _count} <- prepared,
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.PublishRequest{
        topic: Request.topic_path(project_id, topic_id),
        messages: pubsub_messages
      }

      fn channel, grpc_opts -> PublisherStub.publish(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_publish()
    end
  end

  @doc """
  Convenience function to publish a single message.

  `opts` are the [common options](#module-common-options). Without attributes,
  they can be passed in place of `attributes`:
  `publish_message(project_id, topic_id, data, timeout: 5_000)`. A list in that
  position is taken as options only if it is a keyword list of common options
  (`:timeout`, `:pool`); any other list is validated as attributes (and rejected,
  since attributes must be a map).
  """
  @spec publish_message(String.t(), String.t(), binary(), map() | keyword(), keyword()) ::
          {:ok, %{message_ids: [String.t()]}} | {:error, Error.t()}
  def publish_message(project_id, topic_id, data, attributes \\ %{}, opts \\ [])

  def publish_message(project_id, topic_id, data, [_ | _] = maybe_opts, []) do
    if common_opts?(maybe_opts),
      do: publish_message(project_id, topic_id, data, %{}, maybe_opts),
      else: publish(project_id, topic_id, [%{data: data, attributes: maybe_opts}], [])
  end

  def publish_message(project_id, topic_id, data, attributes, opts) do
    publish(project_id, topic_id, [%{data: data, attributes: attributes}], opts)
  end

  defp common_opts?(list) do
    Keyword.keyword?(list) and Enum.all?(list, fn {key, _} -> key in @common_opts end)
  end

  # Subscriptions

  @doc """
  Creates a subscription to a topic.

  ## Options
  - `:ack_deadline_seconds` - Ack deadline in seconds (10-600, default: 60)
  - [common options](#module-common-options)

  """
  @spec create_subscription(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, subscription()} | {:error, Error.t()}
  def create_subscription(project_id, topic_id, subscription_id, opts \\ []) do
    Telemetry.span(
      %{
        operation: :create_subscription,
        project_id: project_id,
        topic_id: topic_id,
        subscription_id: subscription_id
      },
      fn -> do_create_subscription(project_id, topic_id, subscription_id, opts) end
    )
  end

  defp do_create_subscription(project_id, topic_id, subscription_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_topic_id(topic_id),
         {:ok, _} <- Validation.validate_subscription_id(subscription_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @create_subscription_opts),
         ack_deadline = Keyword.get(opts, :ack_deadline_seconds, 60),
         {:ok, _} <- Validation.validate_ack_deadline(ack_deadline) do
      request = %PubsubV1.Subscription{
        name: Request.subscription_path(project_id, subscription_id),
        topic: Request.topic_path(project_id, topic_id),
        ack_deadline_seconds: ack_deadline
      }

      fn channel, grpc_opts -> SubscriberStub.create_subscription(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap()
    end
  end

  @doc """
  Gets details of a subscription.

  Accepts the [common options](#module-common-options).

  ## Returns
  - `{:ok, %PubsubGrpc.Proto.Google.Pubsub.V1.Subscription{}}` on success
  - `{:error, %PubsubGrpc.Error{code: :not_found}}` if subscription doesn't exist

  """
  @spec get_subscription(String.t(), String.t(), keyword()) ::
          {:ok, subscription()} | {:error, Error.t()}
  def get_subscription(project_id, subscription_id, opts \\ []) do
    Telemetry.span(
      %{
        operation: :get_subscription,
        project_id: project_id,
        subscription_id: subscription_id
      },
      fn -> do_get_subscription(project_id, subscription_id, opts) end
    )
  end

  defp do_get_subscription(project_id, subscription_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_subscription_id(subscription_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.GetSubscriptionRequest{
        subscription: Request.subscription_path(project_id, subscription_id)
      }

      fn channel, grpc_opts -> SubscriberStub.get_subscription(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap()
    end
  end

  @doc """
  Deletes a subscription.

  Accepts the [common options](#module-common-options).

  ## Returns
  - `:ok` on success

  """
  @spec delete_subscription(String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def delete_subscription(project_id, subscription_id, opts \\ []) do
    Telemetry.span(
      %{
        operation: :delete_subscription,
        project_id: project_id,
        subscription_id: subscription_id
      },
      fn -> do_delete_subscription(project_id, subscription_id, opts) end
    )
  end

  defp do_delete_subscription(project_id, subscription_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_subscription_id(subscription_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.DeleteSubscriptionRequest{
        subscription: Request.subscription_path(project_id, subscription_id)
      }

      fn channel, grpc_opts -> SubscriberStub.delete_subscription(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_empty()
    end
  end

  @doc """
  Lists subscriptions in a project.

  ## Options
  - `:page_size` - Maximum number of subscriptions to return
  - `:page_token` - Token for pagination
  - [common options](#module-common-options)

  ## Returns
  - `{:ok, %{subscriptions: [subscription], next_page_token: token}}`

  """
  @spec list_subscriptions(String.t(), keyword()) ::
          {:ok, %{subscriptions: list(), next_page_token: String.t()}} | {:error, Error.t()}
  def list_subscriptions(project_id, opts \\ []) do
    Telemetry.span(%{operation: :list_subscriptions, project_id: project_id}, fn ->
      do_list_subscriptions(project_id, opts)
    end)
  end

  defp do_list_subscriptions(project_id, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, opts} <- Validation.validate_request_opts(opts, @list_opts) do
      request = %PubsubV1.ListSubscriptionsRequest{
        project: Request.project_path(project_id),
        page_size: Request.page_size(opts),
        page_token: Request.page_token(opts)
      }

      fn channel, grpc_opts -> SubscriberStub.list_subscriptions(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_list(:subscriptions, :next_page_token)
    end
  end

  # Message Operations

  @doc """
  Pulls messages from a subscription.

  ## Parameters
  - `max_messages` - Maximum number of messages to pull (default: 10, must be
    positive). Pub/Sub returns at most 1,000 messages per pull. Without it,
    `opts` can be passed in its place: `pull(project_id, subscription_id, timeout: 5_000)`.
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, [%PubsubGrpc.Proto.Google.Pubsub.V1.ReceivedMessage{}]}`

  ## Long polling

  On an empty subscription the server can hold the request open until messages
  arrive or the deadline passes, so a pull can take the full `:timeout`
  (default: the `:default_timeout` app env, 30 s) and occupies a pool
  connection meanwhile. When calling `pull` inside a `GenServer.call` or other
  bounded wait, pass a `:timeout` below that bound. Size the pool for your
  concurrent long polls (see "Pool size" in the module docs).

  """
  @spec pull(String.t(), String.t(), pos_integer() | keyword(), keyword()) ::
          {:ok, list()} | {:error, Error.t()}
  def pull(project_id, subscription_id, max_messages \\ 10, opts \\ [])

  def pull(project_id, subscription_id, opts, []) when is_list(opts) do
    pull(project_id, subscription_id, 10, opts)
  end

  def pull(project_id, subscription_id, max_messages, opts) do
    Telemetry.span(
      %{
        operation: :pull,
        project_id: project_id,
        subscription_id: subscription_id,
        max_messages: max_messages
      },
      fn -> do_pull(project_id, subscription_id, max_messages, opts) end
    )
  end

  defp do_pull(project_id, subscription_id, max_messages, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_subscription_id(subscription_id),
         {:ok, _} <- Validation.validate_max_messages(max_messages),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.PullRequest{
        subscription: Request.subscription_path(project_id, subscription_id),
        max_messages: max_messages
      }

      fn channel, grpc_opts -> SubscriberStub.pull(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_field(:received_messages)
    end
  end

  @doc """
  Acknowledges received messages.

  ## Parameters
  - `ack_ids` - Non-empty list of acknowledgment IDs from received messages, at
    most 512 KiB in total (see [Request limits](#module-request-limits))
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `:ok` on success

  """
  @spec acknowledge(String.t(), String.t(), [String.t()], keyword()) ::
          :ok | {:error, Error.t()}
  def acknowledge(project_id, subscription_id, ack_ids, opts \\ []) do
    # Validates and counts the ack IDs in one pass, before the span, so the span
    # metadata can carry the count.
    prepared = Validation.validate_ack_ids(ack_ids)

    Telemetry.span(
      %{
        operation: :acknowledge,
        project_id: project_id,
        subscription_id: subscription_id,
        ack_count: ack_count(prepared)
      },
      fn -> do_acknowledge(project_id, subscription_id, ack_ids, prepared, opts) end
    )
  end

  defp do_acknowledge(project_id, subscription_id, ack_ids, prepared, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_subscription_id(subscription_id),
         {:ok, _count} <- prepared,
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.AcknowledgeRequest{
        subscription: Request.subscription_path(project_id, subscription_id),
        ack_ids: ack_ids
      }

      fn channel, grpc_opts -> SubscriberStub.acknowledge(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_empty()
    end
  end

  @doc """
  Modifies the ack deadline for received messages.

  Setting `ack_deadline_seconds` to 0 causes immediate redelivery (nack).
  Use `nack/3` as a convenience for this.

  ## Parameters
  - `ack_ids` - Non-empty list of acknowledgment IDs, at most 512 KiB in total
  - `ack_deadline_seconds` - New deadline in seconds (0-600)
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `:ok` on success

  """
  @spec modify_ack_deadline(
          String.t(),
          String.t(),
          [String.t()],
          non_neg_integer(),
          keyword()
        ) ::
          :ok | {:error, Error.t()}
  def modify_ack_deadline(project_id, subscription_id, ack_ids, ack_deadline_seconds, opts \\ []) do
    prepared = Validation.validate_ack_ids(ack_ids)

    Telemetry.span(
      %{
        operation: :modify_ack_deadline,
        project_id: project_id,
        subscription_id: subscription_id,
        ack_count: ack_count(prepared),
        ack_deadline_seconds: ack_deadline_seconds
      },
      fn ->
        do_modify_ack_deadline(
          project_id,
          subscription_id,
          ack_ids,
          prepared,
          ack_deadline_seconds,
          opts
        )
      end
    )
  end

  defp ack_count({:ok, count}), do: count
  defp ack_count({:error, _}), do: 0

  defp do_modify_ack_deadline(project_id, subscription_id, ack_ids, prepared, deadline, opts) do
    with {:ok, _} <- Validation.validate_project_id(project_id),
         {:ok, _} <- Validation.validate_subscription_id(subscription_id),
         {:ok, _count} <- prepared,
         {:ok, _} <- Validation.validate_ack_deadline_with_zero(deadline),
         {:ok, opts} <- Validation.validate_request_opts(opts, @common_opts) do
      request = %PubsubV1.ModifyAckDeadlineRequest{
        subscription: Request.subscription_path(project_id, subscription_id),
        ack_ids: ack_ids,
        ack_deadline_seconds: deadline
      }

      fn channel, grpc_opts -> SubscriberStub.modify_ack_deadline(channel, request, grpc_opts) end
      |> Request.execute(opts)
      |> Result.unwrap_empty()
    end
  end

  @doc """
  Negatively acknowledges messages, causing immediate redelivery.

  This is a convenience wrapper around `modify_ack_deadline/5` with a deadline of 0.

  ## Parameters
  - `ack_ids` - Non-empty list of acknowledgment IDs
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `:ok` on success

  """
  @spec nack(String.t(), String.t(), [String.t()], keyword()) :: :ok | {:error, Error.t()}
  def nack(project_id, subscription_id, ack_ids, opts \\ []) do
    modify_ack_deadline(project_id, subscription_id, ack_ids, 0, opts)
  end

  # Custom Operations

  @doc """
  Executes a custom gRPC operation using a connection from the pool.

  The function receives a gRPC channel and should return the result of a
  gRPC stub call. `opts` are the [common options](#module-common-options);
  `:timeout` here only bounds the wait for a pool connection (pass a timeout to
  the stub call yourself).

  ## Returns
  - `{:ok, result}` - the callback returned `{:ok, result}`
  - `{:error, %PubsubGrpc.Error{}}` - the callback returned `{:error, reason}`,
    or no connection could be checked out from the pool
  - `{:error, %PubsubGrpc.Error{code: :unavailable}}` - the connection process
    exited during the callback's gRPC call (busy or dead); the raw exit reason,
    which embeds the request headers, is discarded
  - `{:ok, value}` - the callback returned any other value (e.g. `:ok` or a map)

  ## Examples

      operation = fn channel ->
        request = %PubsubGrpc.Proto.Google.Pubsub.V1.GetTopicRequest{topic: "projects/my-project/topics/my-topic"}
        {:ok, auth_opts} = PubsubGrpc.Auth.request_opts(channel)
        PubsubGrpc.Proto.Google.Pubsub.V1.Publisher.Stub.get_topic(channel, request, auth_opts)
      end

      {:ok, topic} = PubsubGrpc.execute(operation)

  """
  @spec execute((channel() -> term()), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def execute(operation_fn, opts \\ []) when is_function(operation_fn, 1) do
    case Validation.validate_request_opts(opts, @common_opts) do
      {:ok, opts} -> Client.execute(operation_fn, opts) |> Result.unwrap_any()
      {:error, _} = error -> error
    end
  end

  @doc """
  Same as `execute/2`.

  Deprecated: call `execute/2`, which takes the same callback and options and
  returns the same values.
  """
  @deprecated "Use PubsubGrpc.execute/2"
  @spec with_connection((channel() -> term()), keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def with_connection(fun, opts \\ []) when is_function(fun, 1) do
    execute(fun, opts)
  end

  # Schema management (delegated to the internal PubsubGrpc.Schema)

  @doc """
  Lists schemas in a project.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `opts` - Optional parameters:
    - `:view` - `:basic` (name and type only) or `:full` (with the definition);
      default `:basic`
    - `:page_size` - Maximum number of schemas to return (default: server default)
    - `:page_token` - Token from a previous response's `next_page_token`
    - [common options](#module-common-options)

  ## Returns
  - `{:ok, %{schemas: [schema()], next_page_token: String.t()}}` - `next_page_token`
    is `""` on the last page
  - `{:error, %PubsubGrpc.Error{}}`

  ## Examples

      {:ok, %{schemas: schemas}} = PubsubGrpc.list_schemas("my-project", view: :full)

  """
  @spec list_schemas(String.t(), keyword()) ::
          {:ok, %{schemas: list(), next_page_token: String.t()}} | {:error, Error.t()}
  defdelegate list_schemas(project_id, opts \\ []), to: Schema

  @doc """
  Gets a schema.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `schema_id` - The schema ID
  - `opts` - Optional parameters:
    - `:view` - `:basic` or `:full` (default: `:full`)
    - [common options](#module-common-options)

  ## Returns
  - `{:ok, schema}` - the `t:schema/0`
  - `{:error, %PubsubGrpc.Error{code: :not_found}}` - the schema does not exist
  - `{:error, %PubsubGrpc.Error{}}`

  ## Examples

      {:ok, schema} = PubsubGrpc.get_schema("my-project", "my-schema")

  """
  @spec get_schema(String.t(), String.t(), keyword()) :: {:ok, schema()} | {:error, Error.t()}
  defdelegate get_schema(project_id, schema_id, opts \\ []), to: Schema

  @doc """
  Creates a schema.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `schema_id` - The schema ID
  - `type` - `:protocol_buffer` or `:avro`
  - `definition` - The schema definition string
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, schema}` - the created `t:schema/0`
  - `{:error, %PubsubGrpc.Error{code: :already_exists}}` - the schema ID is taken
  - `{:error, %PubsubGrpc.Error{}}`

  ## Examples

      definition = ~s({"type": "record", "name": "Event", "fields": [{"name": "id", "type": "string"}]})
      {:ok, schema} = PubsubGrpc.create_schema("my-project", "event", :avro, definition)

  """
  @spec create_schema(String.t(), String.t(), schema_type(), String.t(), keyword()) ::
          {:ok, schema()} | {:error, Error.t()}
  defdelegate create_schema(project_id, schema_id, type, definition, opts \\ []), to: Schema

  @doc """
  Deletes a schema.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `schema_id` - The schema ID
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `:ok`
  - `{:error, %PubsubGrpc.Error{code: :not_found}}` - the schema does not exist
  - `{:error, %PubsubGrpc.Error{}}`

  """
  @spec delete_schema(String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  defdelegate delete_schema(project_id, schema_id, opts \\ []), to: Schema

  @doc """
  Validates a schema definition without creating it.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `type` - `:protocol_buffer` or `:avro`
  - `definition` - The schema definition string
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, response}` - the definition is valid (`t:validate_schema_response/0`)
  - `{:error, %PubsubGrpc.Error{code: :invalid_argument}}` - the definition is invalid
  - `{:error, %PubsubGrpc.Error{}}`

  """
  @spec validate_schema(String.t(), schema_type(), String.t(), keyword()) ::
          {:ok, validate_schema_response()} | {:error, Error.t()}
  defdelegate validate_schema(project_id, type, definition, opts \\ []), to: Schema

  @doc """
  Lists the revisions of a schema, newest first.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `schema_id` - The schema ID
  - `opts` - Optional parameters:
    - `:view` - `:basic` or `:full` (default: `:basic`)
    - `:page_size` - Maximum number of revisions to return (default: server default)
    - `:page_token` - Token from a previous response's `next_page_token`
    - [common options](#module-common-options)

  ## Returns
  - `{:ok, %{schemas: [schema()], next_page_token: String.t()}}`
  - `{:error, %PubsubGrpc.Error{}}`

  """
  @spec list_schema_revisions(String.t(), String.t(), keyword()) ::
          {:ok, %{schemas: list(), next_page_token: String.t()}} | {:error, Error.t()}
  defdelegate list_schema_revisions(project_id, schema_id, opts \\ []), to: Schema

  @doc """
  Validates a message against an existing schema.

  ## Parameters
  - `project_id` - The Google Cloud project ID; a bare schema ID is resolved in it
  - `schema_name` - Schema ID, or full name `projects/<project>/schemas/<schema_id>`
  - `message` - Message bytes to validate
  - `encoding` - `:json` or `:binary`
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, response}` - the message is valid (`t:validate_message_response/0`)
  - `{:error, %PubsubGrpc.Error{code: :invalid_argument}}` - the message does not match
  - `{:error, %PubsubGrpc.Error{}}`

  ## Examples

      {:ok, _} = PubsubGrpc.validate_message("my-project", "event", ~s({"id": "1"}), :json)

  """
  @spec validate_message(String.t(), String.t(), binary(), encoding(), keyword()) ::
          {:ok, validate_message_response()} | {:error, Error.t()}
  defdelegate validate_message(project_id, schema_name, message, encoding, opts \\ []),
    to: Schema

  @doc """
  Validates a message against an inline schema definition.

  ## Parameters
  - `project_id` - The Google Cloud project ID
  - `type` - `:protocol_buffer` or `:avro`
  - `definition` - Schema definition string
  - `message` - Message bytes to validate
  - `encoding` - `:json` or `:binary`
  - `opts` - [common options](#module-common-options)

  ## Returns
  - `{:ok, response}` - the message is valid (`t:validate_message_response/0`)
  - `{:error, %PubsubGrpc.Error{code: :invalid_argument}}` - the message or definition
    is invalid
  - `{:error, %PubsubGrpc.Error{}}`

  """
  @spec validate_message_with_schema(
          String.t(),
          schema_type(),
          String.t(),
          binary(),
          encoding(),
          keyword()
        ) :: {:ok, validate_message_response()} | {:error, Error.t()}
  defdelegate validate_message_with_schema(
                project_id,
                type,
                definition,
                message,
                encoding,
                opts \\ []
              ),
              to: Schema
end
