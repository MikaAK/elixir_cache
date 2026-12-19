defmodule Cache.RedisTimeoutTest do
  @moduledoc """
  A Redis cache configured with `timeout:` gives up on a slow Redis after that
  long, for the pool checkout and for the command, and returns an error tuple.

  Without it every call waited Redix's and poolboy's fixed 5 seconds, and a
  checkout that timed out exited the caller.
  """
  use ExUnit.Case, async: true

  @timeout 100
  @blocking_seconds "1"

  defmodule ShortTimeoutRedisCache do
    use Cache,
      adapter: Cache.Redis,
      name: :test_timeout_redis_adapter,
      opts: [uri: "redis://localhost:6379", size: 1, max_overflow: 1, timeout: 100]
  end

  setup do
    start_supervised!({Cache, [ShortTimeoutRedisCache]})

    %{key: Base.encode32(:crypto.strong_rand_bytes(32))}
  end

  test "get/put/delete work with a configured timeout", %{key: key} do
    assert :ok = ShortTimeoutRedisCache.put(key, %{value: 1})
    assert {:ok, %{value: 1}} = ShortTimeoutRedisCache.get(key)
    assert :ok = ShortTimeoutRedisCache.delete(key)
  end

  test "a command slower than the timeout returns service_unavailable", %{key: key} do
    {elapsed_us, result} =
      :timer.tc(fn -> ShortTimeoutRedisCache.command(["BLPOP", key, @blocking_seconds]) end)

    assert {:error, %ErrorMessage{code: :service_unavailable}} = result
    assert elapsed_us < :timer.seconds(1) * 1000 / 2
  end

  test "a per-call timeout wins over the configured one", %{key: key} do
    assert {:ok, nil} =
             ShortTimeoutRedisCache.command(["BLPOP", key, @blocking_seconds], timeout: 5_000)
  end

  test "an exhausted pool returns service_unavailable instead of exiting", %{key: key} do
    blockers =
      for index <- 1..2 do
        Task.async(fn ->
          ShortTimeoutRedisCache.command(["BLPOP", "#{key}:#{index}", @blocking_seconds],
            timeout: 5_000
          )
        end)
      end

    Process.sleep(@timeout)

    {elapsed_us, result} = :timer.tc(fn -> ShortTimeoutRedisCache.get(key) end)

    assert {:error, %ErrorMessage{code: :service_unavailable}} = result
    assert elapsed_us < :timer.seconds(1) * 1000 / 2

    Task.await_many(blockers, 5_000)
  end

  test "the timeout is not used as Redix's connect timeout" do
    {_id, {:poolboy, :start_link, [_pool_args, worker_args]}, _restart, _shutdown, _type,
     _modules} =
      Cache.Redis.child_spec(
        {:test_timeout_child_spec, [uri: "redis://localhost:6379", timeout: @timeout]}
      )

    refute Keyword.has_key?(worker_args, :timeout)
  end
end
