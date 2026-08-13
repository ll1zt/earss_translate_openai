defmodule EarssTranslateOpenai.Client do
  @moduledoc """
  Thin Req wrapper for OpenAI-compatible `POST /chat/completions`.

  Retries (with exponential backoff) are limited to transient failures:
  HTTP 429/5xx and transport errors (timeout, connection reset). Other HTTP
  statuses and malformed payloads fail fast.
  """

  @max_attempts 3
  @base_backoff_ms 500

  @doc """
  Send `messages` and return the assistant's raw content string.

  ## Returns

    * `{:ok, content}` — assistant `message.content` from a 200 response
    * `{:error, {:http, status}}` / `{:error, {:http, status, brief}}` —
      non-retryable HTTP error
    * `{:error, :timeout | :empty_choices | :invalid_response | {:transport, reason}}`
  """
  @spec chat_completions([map()], map()) :: {:ok, String.t()} | {:error, term()}
  def chat_completions(messages, config) do
    url = String.trim_trailing(config.base_url, "/") <> "/chat/completions"
    body = request_body(messages, config)
    retry(fn -> post_once(url, body, config) end, @max_attempts)
  end

  defp request_body(messages, config) do
    base = %{
      model: config.model,
      messages: messages,
      temperature: 0,
      stream: false
    }

    if config.json_mode do
      Map.put(base, :response_format, %{"type" => "json_object"})
    else
      base
    end
  end

  defp post_once(url, body, config) do
    headers =
      case config.api_key do
        nil -> []
        key -> [{"authorization", "Bearer " <> key}]
      end

    # Bounded at every layer: connect (Mint) and receive. Without an
    # explicit connect timeout a stalled gateway could hold the host's
    # limiter slot for minutes (pool checkout is bounded by Finch's own
    # 5s default).
    case Req.post(url,
           json: body,
           headers: headers,
           receive_timeout: config.timeout_ms,
           connect_options: [timeout: config.connect_timeout_ms],
           retry: false
         ) do
      {:ok, %Req.Response{status: 200, body: raw}} ->
        case decode_body(raw) do
          {:ok, decoded} -> decode_content(decoded)
          {:error, _} -> {:error, :invalid_response}
        end

      {:ok, %Req.Response{status: status}} when status in [429, 500, 502, 503, 504] ->
        {:error, {:http, status}}

      {:ok, %Req.Response{status: status, body: raw}} ->
        {:error, {:http, status, brief(raw)}}

      {:error, %{__struct__: _} = reason} ->
        {:error, {:transport, reason}}

      {:error, reason} ->
        {:error, {:transport, reason}}
    end
  end

  defp decode_body(raw) when is_binary(raw) do
    case Jason.decode(raw) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp decode_body(%{} = decoded), do: {:ok, decoded}
  defp decode_body(_), do: {:error, :invalid_body}

  defp decode_content(%{"choices" => [%{"message" => %{"content" => content}} | _]})
       when is_binary(content),
       do: {:ok, content}

  defp decode_content(%{"choices" => []}), do: {:error, :empty_choices}
  defp decode_content(_), do: {:error, :invalid_response}

  defp brief(raw) when is_binary(raw) do
    raw |> String.slice(0, 200) |> String.replace(~r/\s+/, " ")
  end

  defp brief(%{"error" => %{"message" => msg}}) when is_binary(msg), do: msg
  defp brief(%{"error" => %{"message" => msg}}), do: to_string(msg)
  defp brief(%{"error" => msg}) when is_binary(msg), do: msg
  defp brief(%{} = map), do: inspect(map) |> String.slice(0, 200)

  defp brief(_), do: nil

  # —— bounded retry with exponential backoff ——

  defp retry(fun, attempts_left) do
    case fun.() do
      {:error, reason} = err ->
        if retryable?(reason) and attempts_left > 1 do
          Process.sleep(backoff_ms(attempts_left))
          retry(fun, attempts_left - 1)
        else
          err
        end

      other ->
        other
    end
  end

  defp retryable?({:http, status}), do: status in [429, 500, 502, 503, 504]
  defp retryable?({:transport, _}), do: true
  defp retryable?(_), do: false

  defp backoff_ms(attempts_left), do: @base_backoff_ms * pow2(@max_attempts - attempts_left)

  defp pow2(0), do: 1
  defp pow2(n), do: 2 * pow2(n - 1)
end
