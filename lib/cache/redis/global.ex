defmodule Cache.Redis.Global do
  @moduledoc false

  @default_scan_count 10

  # Options accepted by `Cache.Redis`'s config but meaningful only to poolboy
  # and `Redix.start_link/2`. Redix's command functions validate their options
  # with NimbleOptions and raise on anything they do not know, so these have to
  # be dropped before a command runs — otherwise every command on a pool
  # configured with `size:` crashes.
  @non_command_opts [:uri, :size, :max_overflow, :strategy]

  # poolboy's and Redix's own default
  @default_timeout 5_000

  def cache_key(pool_name, key) do
    "#{pool_name}:#{key}"
  end

  def command(pool_name, command, opts \\ []) do
    opts = Keyword.drop(opts, @non_command_opts)

    checkout(pool_name, opts, fn pid ->
      pid |> Redix.command(command, opts) |> handle_response
    end)
  end

  def command!(pool_name, command, opts \\ []) do
    opts = Keyword.drop(opts, @non_command_opts)

    :poolboy.transaction(pool_name, &Redix.command!(&1, command, opts), checkout_timeout(opts))
  end

  def pipeline(pool_name, commands, opts \\ []) do
    opts = Keyword.drop(opts, @non_command_opts)

    checkout(pool_name, opts, fn pid ->
      pid |> Redix.pipeline(commands, opts) |> handle_response
    end)
  end

  def pipeline!(pool_name, commands, opts \\ []) do
    opts = Keyword.drop(opts, @non_command_opts)

    :poolboy.transaction(pool_name, &Redix.pipeline!(&1, commands, opts), checkout_timeout(opts))
  end

  # A pool with no free connection exits the caller after the timeout: return it as an error.
  defp checkout(pool_name, opts, fun) do
    :poolboy.transaction(pool_name, fun, checkout_timeout(opts))
  catch
    :exit, {:timeout, _call} ->
      {:error, ErrorMessage.service_unavailable("redis pool had no free connection in time")}
  end

  defp checkout_timeout(opts), do: opts[:timeout] || @default_timeout

  def scan(pool_name, scan_opts, opts) do
    match = scan_opts[:match] || "*"
    count = scan_opts[:count] || @default_scan_count
    type = scan_opts[:type]

    command_for_cursor = &redis_scan_command(pool_name, "SCAN", nil, &1, match, count, type)

    with {:ok, elements} <- scan_and_paginate(pool_name, command_for_cursor, 0, opts) do
      keys = Enum.map(elements, &String.replace_leading(&1, "#{pool_name}:", ""))

      {:ok, keys}
    end
  end

  defguard is_scan_op(operation) when operation in ["HSCAN", "SSCAN", "ZSCAN"]

  def scan_collection(pool_name, operation, key, scan_opts, opts) when is_scan_op(operation) do
    match = scan_opts[:match] || "*"
    count = scan_opts[:count] || @default_scan_count
    type = scan_opts[:type]

    command_for_cursor = &redis_scan_command(pool_name, operation, key, &1, match, count, type)

    scan_and_paginate(pool_name, command_for_cursor, 0, opts)
  end

  defp scan_and_paginate(acc \\ [], pool_name, command_for_cursor, cursor, opts) do
    with {:ok, data} <- command(pool_name, command_for_cursor.(cursor), opts) do
      case data do
        ["0", elements] ->
          {:ok, acc ++ elements}

        [cursor, elements] ->
          scan_and_paginate(acc ++ elements, pool_name, command_for_cursor, cursor, opts)
      end
    end
  end

  defp redis_scan_command(pool_name, "SCAN", _key, cursor, match, count, nil) do
    ["SCAN", cursor, "MATCH", "#{pool_name}:#{match}", "COUNT", count]
  end

  defp redis_scan_command(pool_name, "SCAN", _key, cursor, match, count, type) do
    ["SCAN", cursor, "MATCH", "#{pool_name}:#{match}", "COUNT", count, "TYPE", type]
  end

  defp redis_scan_command(pool_name, operation, key, cursor, match, count, nil) do
    [operation, "#{pool_name}:#{key}", cursor, "MATCH", match, "COUNT", count]
  end

  defp handle_response({:ok, "OK"}), do: :ok
  defp handle_response({:ok, _} = res), do: res

  defp handle_response({:error, %Redix.ConnectionError{reason: reason}}) do
    {:error, ErrorMessage.service_unavailable("redis connection errored because: #{reason}")}
  end

  defp handle_response({:error, %Redix.Error{message: "ERR Path" <> _rest = message}}) do
    {:error, ErrorMessage.not_found(message)}
  end

  defp handle_response(
         {:error, %Redix.Error{message: "ERR new objects must be created at the root" = message}}
       ) do
    {:error, ErrorMessage.bad_request(message)}
  end

  defp handle_response({:error, error}) do
    {
      :error,
      ErrorMessage.internal_server_error("Internal server error", %{error: inspect(error)})
    }
  end
end
