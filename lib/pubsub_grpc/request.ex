defmodule PubsubGrpc.Request do
  @moduledoc false
  # Request plumbing shared by `PubsubGrpc` and `PubsubGrpc.Schema`: per-call gRPC
  # options, resource paths, and pool checkout. Every public operation accepts the
  # common options `:timeout` and `:pool` and passes its `opts` through here.
  #
  # Authentication is decided per checked-out channel, never from global config:
  # the bearer token is attached only to TLS channels (see `Auth.request_opts/1`),
  # so a per-call `:pool` that points at a plaintext endpoint never receives it.

  alias PubsubGrpc.{Auth, Client, Config}

  @doc """
  Checks out a channel from `opts[:pool]` (default: the configured pool) and
  runs `call/3` on it. The timeout and pool are resolved once per request.
  """
  @spec execute((PubsubGrpc.channel(), keyword() -> term()), keyword()) ::
          {:ok, term()} | {:error, term()}
  def execute(fun, opts) when is_function(fun, 2) do
    {target_pool, timeout, configured?} = resolve_call_opts(opts)

    Client.execute_on(target_pool, timeout, fn channel ->
      do_call(channel, fun, timeout, configured?)
    end)
  end

  @doc """
  Builds the gRPC call options for `channel` (auth metadata only over TLS, plus
  the `:timeout`) and calls `fun.(channel, grpc_opts)`. If the call fails with
  UNAUTHENTICATED on the configured pool, the token it carried is invalidated
  (only if it is still the cached one).
  """
  @spec call(PubsubGrpc.channel(), (PubsubGrpc.channel(), keyword() -> term()), keyword()) ::
          term()
  def call(channel, fun, opts) do
    {_target_pool, timeout, configured?} = resolve_call_opts(opts)
    do_call(channel, fun, timeout, configured?)
  end

  defp resolve_call_opts([]) do
    %{pool_name: default_pool, default_timeout: default_timeout} = Config.hot()
    {default_pool, default_timeout, true}
  end

  defp resolve_call_opts(opts) do
    %{pool_name: default_pool, default_timeout: default_timeout} = Config.hot()
    pool = opts[:pool]
    timeout = opts[:timeout] || default_timeout
    target_pool = pool || default_pool
    {target_pool, timeout, target_pool == default_pool}
  end

  defp do_call(channel, fun, timeout, configured?) do
    with {:ok, auth_opts} <- Auth.request_opts(channel) do
      result = fun.(channel, [{:timeout, timeout} | auth_opts])
      maybe_invalidate_rejected_token(result, configured?, auth_opts)
      result
    end
  end

  @doc """
  The per-call `:timeout`, or the `:default_timeout` app env (30s by default).
  """
  @spec timeout(keyword()) :: timeout()
  def timeout(opts), do: opts[:timeout] || Config.default_timeout()

  @doc """
  The `:page_size` from already validated `opts`, defaulting to `0`.
  """
  @spec page_size(keyword()) :: non_neg_integer()
  def page_size([]), do: 0
  def page_size(opts), do: Keyword.get(opts, :page_size) || 0

  @doc """
  The `:page_token` from already validated `opts`, defaulting to `""`.
  """
  @spec page_token(keyword()) :: String.t()
  def page_token([]), do: ""
  def page_token(opts), do: Keyword.get(opts, :page_token) || ""

  @spec project_path(String.t()) :: String.t()
  def project_path(project_id), do: "projects/#{project_id}"

  @spec topic_path(String.t(), String.t()) :: String.t()
  def topic_path(project_id, topic_id), do: "projects/#{project_id}/topics/#{topic_id}"

  @spec subscription_path(String.t(), String.t()) :: String.t()
  def subscription_path(project_id, subscription_id),
    do: "projects/#{project_id}/subscriptions/#{subscription_id}"

  @spec schema_path(String.t(), String.t()) :: String.t()
  def schema_path(project_id, schema_id), do: "projects/#{project_id}/schemas/#{schema_id}"

  # UNAUTHENTICATED (16) on the configured (Google) pool: the token was rejected
  # (revoked, rotated or expired early). Drop it from the cache, unless a newer
  # token has replaced it already. Only checked on status 16 so the happy path
  # does zero work.
  defp maybe_invalidate_rejected_token({:error, %GRPC.RPCError{status: 16}}, true, auth_opts) do
    case auth_opts[:metadata] do
      %{"authorization" => token} -> Auth.invalidate(token)
      _ -> :ok
    end
  end

  defp maybe_invalidate_rejected_token(_result, _configured?, _auth_opts), do: :ok
end
