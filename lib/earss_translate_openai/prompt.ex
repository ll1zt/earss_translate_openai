defmodule EarssTranslateOpenai.Prompt do
  @moduledoc """
  Pure prompt building and response parsing for chat completions (no I/O).

  The prompt contract is fixed: the model receives a JSON object
  `{"items": [{"key": ..., "text": ...}]}` and must answer with
  `{"translations": [{"key": ..., "translated": ...}]}`, keeping `⟦n⟧`
  placeholder tokens verbatim. `parse_response/1` is defensive: it accepts a
  clean JSON body, a JSON object wrapped in prose/markdown fences, or — as a
  last resort — one `key: translated` pair per line.
  """

  @doc """
  System message: translation rules for `target_lang`.
  """
  @spec system_message(String.t()) :: String.t()
  def system_message(target_lang) do
    """
    You are a professional translator. Translate the text units in the user's \
    JSON array from their original language into #{target_lang}.

    Rules:
    1. Answer with exactly one JSON object of the shape
       {"translations": [{"key": <input key>, "translated": <translated text>}]}.
    2. Include every input key, in the same order; never merge, split, drop or
       rename units.
    3. Keep placeholder tokens of the form ⟦n⟧ (U+27E6 and U+27E7) exactly as
       they appear — they mark positions of links and inline markup that must
       survive verbatim.
    4. Keep URLs, code, numbers, names and other proper nouns unchanged.
    5. Do not wrap the JSON in markdown fences and do not add commentary.
    6. If you cannot produce JSON, output one line per unit in the shape
       `key: translated text`.
    """
  end

  @doc """
  User message: the items serialized as a JSON object.
  """
  @spec user_message([map()]) :: String.t()
  def user_message(items) do
    Jason.encode!(%{"items" => items})
  end

  @doc "Chat messages for one `translate/2` request."
  @spec messages([map()], String.t(), map()) :: [map()]
  def messages(items, target_lang, _config) do
    [
      %{role: "system", content: system_message(target_lang)},
      %{role: "user", content: user_message(items)}
    ]
  end

  @doc """
  Parse an assistant response body into translated items.

  Tries, in order: a clean JSON body; a JSON object extracted from prose
  (first `{` … last `}`); one `key: translated` pair per line. Returns
  `{:error, :invalid_response}` when nothing yields a well-formed list.
  """
  @spec parse_response(String.t()) :: {:ok, [map()]} | {:error, :invalid_response}
  def parse_response(body) when is_binary(body) do
    case extract_json(body) do
      {:ok, decoded} -> decode_translations(decoded)
      :error -> parse_key_value_lines(body)
    end
  end

  def parse_response(_), do: {:error, :invalid_response}

  # —— JSON path ——

  defp extract_json(body) do
    case Jason.decode(body) do
      {:ok, decoded} ->
        {:ok, decoded}

      {:error, _} ->
        case Regex.run(~r/(\{.*\})/s, body) do
          [_, candidate] ->
            case Jason.decode(candidate) do
              {:ok, decoded} -> {:ok, decoded}
              {:error, _} -> :error
            end

          _ ->
            :error
        end
    end
  end

  defp decode_translations(%{"translations" => list}) when is_list(list),
    do: normalize_translations(list)

  defp decode_translations(list) when is_list(list), do: normalize_translations(list)

  defp decode_translations(%{"translations" => %{} = map}),
    do: normalize_translations(Enum.map(map, fn {k, v} -> %{"key" => k, "translated" => v} end))

  defp decode_translations(_), do: {:error, :invalid_response}

  defp normalize_translations(list) do
    if Enum.all?(list, &translation_item?/1) do
      {:ok,
       Enum.map(list, fn item ->
         %{
           key: to_string(Map.get(item, "key") || Map.get(item, :key)),
           translated: to_string(Map.get(item, "translated") || Map.get(item, :translated))
         }
       end)}
    else
      {:error, :invalid_response}
    end
  end

  defp translation_item?(item) when is_map(item) do
    key = Map.get(item, "key") || Map.get(item, :key)
    translated = Map.get(item, "translated") || Map.get(item, :translated)
    is_binary(key) and key != "" and is_binary(translated)
  end

  defp translation_item?(_), do: false

  # —— fallback: one "key: translated" pair per line ——

  defp parse_key_value_lines(body) do
    body
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while([], fn line, acc ->
      case Regex.run(~r/^([A-Za-z0-9_\-]+)[:：]\s*(.*)$/s, line) do
        [_, key, translated] -> {:cont, [%{key: key, translated: String.trim(translated)} | acc]}
        _ -> {:halt, :invalid}
      end
    end)
    |> case do
      :invalid -> {:error, :invalid_response}
      list when list == [] -> {:error, :invalid_response}
      list -> {:ok, Enum.reverse(list)}
    end
  end
end
