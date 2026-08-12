defmodule EarssTranslateOpenai.Translator do
  @moduledoc """
  `Earss.Source.Enricher` implementation backed by an OpenAI-compatible
  chat completions API (OpenAI, DeepSeek, Ollama, vLLM, ...).

  The plugin owns **all** content processing (contract rule): an entry's
  fields are split into translatable units (`EarssTranslateOpenai.HTML`),
  batched greedily so no request exceeds `:max_items` or `:max_chars`, sent
  sequentially (order preserved, bounded API budget), and reassembled back
  into `%{title:, summary:, content:}`. Entry content passed in by the host
  is opaque — no host code inspects or parses it.

  Configured via `EARSS_TRANSLATE_OPENAI_*` environment variables; individual
  `enrich/2` opts override them per call (see `EarssTranslateOpenai.Config`).
  """

  require Logger

  @behaviour Earss.Source.Enricher

  alias EarssTranslateOpenai.{Client, Config, Prompt}
  alias EarssTranslateOpenai.{HTML, Lang}

  @impl true
  def id, do: "openai"

  @impl true
  def adapter_api, do: Earss.Source.Enricher.api_version()

  @impl true
  def provider_info, do: Config.provider_info()

  # —— enrich: entry-level payloads ——

  @impl true
  def enrich(payloads, opts) do
    with {:ok, target_lang} <- fetch_target_lang(opts) do
      config = Config.from_opts(opts)
      enrich_all(payloads, target_lang, config, opts)
    end
  end

  defp fetch_target_lang(opts) do
    case Keyword.fetch(opts, :target_lang) do
      {:ok, lang} when is_binary(lang) and lang != "" -> {:ok, lang}
      _ -> {:error, :missing_target_lang}
    end
  end

  # Conservative: any entry failing inside a batch fails the whole batch (the
  # host retries it later); nothing partial is ever returned.
  defp enrich_all(payloads, target_lang, config, opts) do
    payloads
    |> Enum.reduce_while({:ok, []}, fn payload, {:ok, acc} ->
      case enrich_one(payload, target_lang, config, opts) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      err -> err
    end
  end

  defp enrich_one(payload, target_lang, config, opts) do
    plan = build_plan(payload)

    with {:ok, translations, model_used} <-
           translate_items(plan_items(plan), target_lang, config, opts),
         {:ok, fields} <- assemble(plan, translations) do
      {:ok,
       Map.merge(fields, %{
         ref: payload.ref,
         meta: %{model: model_used}
       })}
    end
  end

  @impl true
  def skip?(payload, opts) do
    case Keyword.get(opts, :target_lang) do
      target when is_binary(target) -> Lang.skip?(sample_text(payload), target)
      _ -> false
    end
  end

  @impl true
  def split_blocks(html) when is_binary(html) do
    case HTML.extract_blocks(html) do
      {:ok, blocks} -> {:ok, Enum.map(blocks, &render_block/1)}
      {:error, _} = err -> err
    end
  end

  # —— batching (max_items + max_chars) ——

  defp translate_items([], _target_lang, _config, _opts), do: {:ok, [], nil}

  defp translate_items(items, target_lang, config, opts) do
    with {:ok, batches} <- batch_items(items, config) do
      translate_batches(batches, target_lang, config, opts)
    end
  end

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
             [[item | hd(batches)] | tl(batches)]
         end
       end)
       |> Enum.map(&Enum.reverse/1)
       |> Enum.reverse()}
    end
  end

  defp chars(items), do: Enum.reduce(items, 0, &(&2 + String.length(&1.text)))

  defp translate_batches(batches, target_lang, config, opts) do
    Enum.reduce_while(batches, {:ok, [], nil}, fn batch, {:ok, acc, model_used} ->
      case translate_batch(batch, target_lang, config, opts) do
        {:ok, results, used} -> {:cont, {:ok, acc ++ results, used || model_used}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # Try the ordered model chain: each provider call is attempted on the next
  # model when the previous one fails (quota exhausted, 5xx, timeout, …). The
  # whole batch must succeed on one model for consistency (a batch split
  # across models could interleave styles); the model that served it is
  # reported back for `meta.model`.
  defp translate_batch(items, target_lang, config, opts) do
    try_models(items, target_lang, config, opts, Config.models(opts), nil)
  end

  # The last error is carried back: a single-model chain (or an exhausted
  # chain) surfaces the underlying provider error for diagnosis instead of a
  # bare :all_models_failed.
  defp try_models(_items, _target_lang, _config, _opts, [], last_error) do
    {:error, last_error || :no_models}
  end

  defp try_models(items, target_lang, config, opts, [{model, url} | rest], _last) do
    cfg = %{config | model: model, base_url: url || config.base_url}

    with {:ok, content} <-
           Client.chat_completions(Prompt.messages(items, target_lang, cfg), cfg),
         {:ok, parsed} <- Prompt.parse_response(content),
         {:ok, results} <- match_keys(items, parsed) do
      {:ok, results, model}
    else
      {:error, reason} ->
        Logger.warning(
          "earss_translate_openai model #{model} failed (#{inspect(reason)}); falling back"
        )

        try_models(items, target_lang, config, opts, rest, reason)
    end
  end

  # Only accept a response whose key set exactly matches the input key set
  # (in input order). Missing/duplicated/renamed keys → error (the host falls
  # back to the original text rather than storing a corrupt translation).
  defp match_keys(items, parsed) do
    expected_keys = Enum.map(items, & &1.key)

    found =
      Enum.reduce(parsed, %{}, fn %{key: key, translated: translated}, acc ->
        Map.update(acc, key, translated, fn _ -> :duplicate end)
      end)

    all_keys_present? =
      Enum.all?(expected_keys, fn key ->
        match?(value when is_binary(value), Map.get(found, key))
      end)

    no_duplicates? = map_size(found) == length(expected_keys)

    if all_keys_present? and no_duplicates? do
      {:ok,
       Enum.map(items, fn item -> %{key: item.key, translated: Map.fetch!(found, item.key)} end)}
    else
      {:error, :key_mismatch}
    end
  end

  # —— plan: split an entry into translatable units ——

  defp build_plan(payload) do
    %{
      title: text_plan("t", payload[:title]),
      summary: html_plan("s", payload[:summary]),
      content: html_plan("b", payload[:content])
    }
  end

  defp text_plan(key, nil), do: %{kind: :text, key: key, text: ""}
  defp text_plan(key, text), do: %{kind: :text, key: key, text: String.trim(text)}

  defp html_plan(key, nil), do: %{kind: :blocks, key: key, blocks: []}

  defp html_plan(key, html) do
    blocks =
      case HTML.extract_blocks(html) do
        {:ok, blocks} ->
          blocks

        {:error, _} ->
          [%{type: :text, text: HTML.to_plain_text(html), placeholders: %{}}]
      end

    blocks =
      blocks
      |> Enum.with_index()
      |> Enum.map(fn {block, i} -> Map.put(block, :key, "#{key}#{i}") end)

    %{kind: :blocks, key: key, blocks: blocks}
  end

  defp plan_items(plan) do
    plan
    |> collect_items([])
    |> Enum.reverse()
  end

  defp collect_items(plan, acc) do
    Enum.reduce(Map.values(plan), acc, fn
      %{kind: :text, key: key, text: text}, acc when is_binary(text) and text != "" ->
        [%{key: key, text: text} | acc]

      %{kind: :blocks, blocks: blocks}, acc ->
        Enum.reduce(blocks, acc, fn block, acc ->
          if block.type == :raw or block.text == "" do
            acc
          else
            [%{key: block.key, text: block.text} | acc]
          end
        end)

      _, acc ->
        acc
    end)
  end

  # —— assemble translations back into fields ——

  defp assemble(plan, translations) do
    by_key = Map.new(translations, &{&1.key, &1.translated})

    with {:ok, title} <- assemble_text(plan.title, by_key),
         {:ok, summary} <- assemble_field(plan.summary, by_key),
         {:ok, content} <- assemble_field(plan.content, by_key) do
      {:ok, %{title: title, summary: summary, content: content}}
    end
  end

  defp assemble_text(%{kind: :text, key: key, text: original}, by_key) do
    {:ok, Map.get(by_key, key) || if(original == "", do: nil, else: original)}
  end

  defp assemble_field(%{kind: :blocks, blocks: blocks}, by_key) do
    parts =
      Enum.map(blocks, fn block ->
        case Map.get(by_key, block.key) do
          nil ->
            original_html(block)

          translated ->
            case HTML.render_block(translated, block) do
              {:ok, html} -> html
              {:error, _} -> original_html(block)
            end
        end
      end)

    {:ok, Enum.join(parts)}
  end

  defp original_html(%{type: :raw, text: raw}), do: raw

  defp original_html(block) do
    case HTML.render_block(block.text, block) do
      {:ok, html} -> html
      {:error, _} -> block.text
    end
  end

  # —— helpers ——

  defp render_block(%{type: :raw, text: raw}), do: raw

  defp render_block(block) do
    case HTML.render_block(block.text, block) do
      {:ok, html} -> html
      {:error, _} -> block.text
    end
  end

  defp sample_text(payload) do
    [payload[:title], payload[:summary], payload[:content]]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
    |> String.slice(0, 500)
  end
end
