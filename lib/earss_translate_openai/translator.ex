defmodule EarssTranslateOpenai.Translator do
  @moduledoc """
  `Earss.Source.Translator` implementation backed by an OpenAI-compatible
  chat completions API (OpenAI, DeepSeek, Ollama, vLLM, ...).

  Configured via `EARSS_TRANSLATE_OPENAI_*` environment variables; individual
  `translate/2` opts override them per call (see `EarssTranslateOpenai.Config`).

  Batching: items are greedily packed so no request exceeds
  `:max_items` or `:max_chars`; batches are sent sequentially (order is
  preserved, and a bounded API budget is not blown by concurrency).
  """

  @behaviour Earss.Source.Translator

  alias EarssTranslateOpenai.{Client, Config, Prompt}

  @impl true
  def id, do: "openai"

  @impl true
  def adapter_api, do: Earss.Source.Translator.api_version()

  @impl true
  def provider_info, do: Config.provider_info()

  @impl true
  def translate(items, opts) do
    with {:ok, target_lang} <- fetch_target_lang(opts),
         {:ok, batches} <- batch_items(items, Config.from_opts(opts)) do
      translate_batches(batches, target_lang, opts)
    end
  end

  defp fetch_target_lang(opts) do
    case Keyword.fetch(opts, :target_lang) do
      {:ok, lang} when is_binary(lang) and lang != "" -> {:ok, lang}
      _ -> {:error, :missing_target_lang}
    end
  end

  # —— batching (max_items + max_chars) ——

  defp batch_items([], _config), do: {:error, :empty_input}

  defp batch_items(items, config) do
    if Enum.any?(items, &(not is_map_key(&1, :key) or not is_map_key(&1, :text))) do
      {:error, :invalid_item}
    else
      {:ok,
       items
       |> Enum.reduce([], fn item, batches ->
         cond do
           batches == [] ->
             [[item]]

           length(hd(batches)) >= config.max_items ->
             [[item] | batches]

           chars(hd(batches)) + chars([item]) > config.max_chars ->
             [[item] | batches]

           true ->
             [ [item | hd(batches)] | tl(batches) ]
         end
       end)
       |> Enum.map(&Enum.reverse/1)
       |> Enum.reverse()}
    end
  end

  defp chars(items), do: Enum.reduce(items, 0, &(&2 + String.length(&1.text)))

  # —— sequential batch translation ——

  defp translate_batches(batches, target_lang, opts) do
    Enum.reduce_while(batches, {:ok, []}, fn batch, {:ok, acc} ->
      case translate_batch(batch, target_lang, opts) do
        {:ok, results} -> {:cont, {:ok, acc ++ results}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp translate_batch(items, target_lang, opts) do
    config = Config.from_opts(opts)

    with {:ok, content} <- Client.chat_completions(Prompt.messages(items, target_lang, config), config),
         {:ok, parsed} <- Prompt.parse_response(content),
         {:ok, results} <- match_keys(items, parsed) do
      {:ok, results}
    end
  end

  # Only accept a response whose key set exactly matches the input key set
  # (in input order). Missing/duplicated/renamed keys → error (host falls back
  # to the original text rather than storing a corrupt translation).
  defp match_keys(items, parsed) do
    expected_keys = Enum.map(items, & &1.key)
    found = Enum.reduce(parsed, %{}, fn %{key: key, translated: translated}, acc ->
      Map.update(acc, key, translated, fn _ -> :duplicate end)
    end)

    all_keys_present? =
      Enum.all?(expected_keys, fn key ->
        case Map.get(found, key) do
          value when is_binary(value) -> true
          _ -> false
        end
      end)

    no_duplicates? = map_size(found) == length(expected_keys)

    if all_keys_present? and no_duplicates? do
      {:ok, Enum.map(items, fn item -> %{key: item.key, translated: Map.fetch!(found, item.key)} end)}
    else
      {:error, :key_mismatch}
    end
  end
end
