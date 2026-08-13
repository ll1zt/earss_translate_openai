defmodule EarssTranslateOpenai.Config do
  @moduledoc """
  Runtime configuration for the OpenAI-compatible translator.

  Values come from `EARSS_TRANSLATE_OPENAI_*` environment variables; per-call
  `enrich/2` opts override them (tests inject a Bypass URL this way).

  | Env var | Default |
  |---------|---------|
  | `EARSS_TRANSLATE_OPENAI_BASE_URL` | `https://api.openai.com/v1` |
  | `EARSS_TRANSLATE_OPENAI_API_KEY` | (none) |
  | `EARSS_TRANSLATE_OPENAI_MODEL` | `gpt-4o-mini` |
  | `EARSS_TRANSLATE_OPENAI_TIMEOUT_MS` | `60000` |
  | `EARSS_TRANSLATE_OPENAI_CONNECT_TIMEOUT_MS` | `10000` |
  | `EARSS_TRANSLATE_OPENAI_MAX_CHARS_PER_REQUEST` | `200000` |
  | `EARSS_TRANSLATE_OPENAI_MAX_ITEMS_PER_REQUEST` | `50` |
  | `EARSS_TRANSLATE_OPENAI_JSON_MODE` | `true` |
  """

  @base_url_default "https://api.openai.com/v1"
  @model_default "gpt-4o-mini"
  @timeout_ms_default 60_000
  @connect_timeout_ms_default 10_000
  @max_chars_default 200_000
  @max_items_default 50

  @doc """
  Resolve an effective config map from `enrich/2` opts + env + defaults.

  Opts may set `:base_url`, `:api_key`, `:model`, `:timeout_ms`, `:max_chars`,
  `:max_items` (all `nil`-able — a `nil`/missing opt falls through to env).
  """
  @spec from_opts(keyword()) :: map()
  def from_opts(opts) do
    %{
      base_url:
        Keyword.get(opts, :base_url) || env("EARSS_TRANSLATE_OPENAI_BASE_URL", @base_url_default),
      api_key: Keyword.get(opts, :api_key) || env("EARSS_TRANSLATE_OPENAI_API_KEY", nil),
      model: Keyword.get(opts, :model) || env("EARSS_TRANSLATE_OPENAI_MODEL", @model_default),
      timeout_ms:
        Keyword.get(opts, :timeout_ms) ||
          env_int("EARSS_TRANSLATE_OPENAI_TIMEOUT_MS", @timeout_ms_default),
      connect_timeout_ms:
        Keyword.get(opts, :connect_timeout_ms) ||
          env_int("EARSS_TRANSLATE_OPENAI_CONNECT_TIMEOUT_MS", @connect_timeout_ms_default),
      max_chars:
        Keyword.get(opts, :max_chars) ||
          env_int("EARSS_TRANSLATE_OPENAI_MAX_CHARS_PER_REQUEST", @max_chars_default),
      max_items:
        Keyword.get(opts, :max_items) ||
          env_int("EARSS_TRANSLATE_OPENAI_MAX_ITEMS_PER_REQUEST", @max_items_default),
      json_mode: env_bool("EARSS_TRANSLATE_OPENAI_JSON_MODE", true)
    }
  end

  @doc """
  Ordered model chain for one `enrich/2` call (priority order, tried in
  sequence — a failing model falls through to the next).

  Returns `[{model, base_url}]` where `base_url` may be `nil` (use the global
  `EARSS_TRANSLATE_OPENAI_BASE_URL`). Resolution:

    * an explicit `:model` opt → single `[{model, base_url_opt_or_nil}]`
    * `EARSS_TRANSLATE_OPENAI_MODELS` (comma-separated, priority order;
      each entry may carry `model@base_url` to override the global endpoint)
    * legacy `EARSS_TRANSLATE_OPENAI_MODEL` → single model
  """
  @spec models(keyword()) :: [{String.t(), String.t() | nil}]
  def models(opts) do
    base =
      Keyword.get(opts, :base_url) || env("EARSS_TRANSLATE_OPENAI_BASE_URL", @base_url_default)

    case Keyword.get(opts, :models) do
      list when is_list(list) and list != [] ->
        Enum.map(list, fn
          {m, u} when is_binary(m) and is_binary(u) -> {m, u}
          m when is_binary(m) -> {m, base}
        end)

      _ ->
        case Keyword.get(opts, :model) do
          m when is_binary(m) and m != "" ->
            [{m, Keyword.get(opts, :base_url)}]

          _ ->
            case env("EARSS_TRANSLATE_OPENAI_MODELS", nil) do
              nil ->
                [{env("EARSS_TRANSLATE_OPENAI_MODEL", @model_default), base}]

              raw ->
                raw
                |> String.split(",", trim: true)
                |> Enum.map(&String.trim/1)
                |> Enum.reject(&(&1 == ""))
                |> Enum.map(fn item ->
                  case String.split(item, "@", parts: 2) do
                    [m, u] -> {String.trim(m), String.trim(u)}
                    [m] -> {String.trim(m), base}
                  end
                end)
            end
        end
    end
  end

  @doc "Provider metadata for host admin UIs (env-derived)."
  @spec provider_info() :: map()
  def provider_info do
    %{
      name: "OpenAI-compatible",
      base_url: env("EARSS_TRANSLATE_OPENAI_BASE_URL", @base_url_default),
      model: env("EARSS_TRANSLATE_OPENAI_MODEL", @model_default)
    }
  end

  # —— env helpers ——

  defp env(name, default) do
    case System.get_env(name) do
      nil -> default
      "" -> default
      value -> value
    end
  end

  defp env_int(name, default) do
    case Integer.parse(env(name, "")) do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end

  defp env_bool(name, default) do
    case env(name, "") do
      "true" -> true
      "1" -> true
      "false" -> false
      "0" -> false
      _ -> default
    end
  end
end
