# earss_translate_openai

Earss translation plugin backed by an **OpenAI-compatible chat completions API**
(OpenAI, DeepSeek, Ollama, vLLM, ...).

Implements `Earss.Source.Translator` (contract package `earss_source`). When
loaded into an Earss host it registers with `Earss.Translate.Registry` at
startup; run standalone (`mix test`) it skips registration quietly.

## Privacy

⚠️ **Entry content is sent to the configured API provider for translation.**
Only enable translation for feeds you are comfortable sharing with the
provider, and pick a provider you trust. Earss stores only the returned
translations, never your API key.

## Configuration

Environment variables only (no app config):

| Variable | Default | Meaning |
|----------|---------|---------|
| `EARSS_TRANSLATE_OPENAI_BASE_URL` | `https://api.openai.com/v1` | API base URL (DeepSeek: `https://api.deepseek.com/v1`, Ollama: `http://localhost:11434/v1`) |
| `EARSS_TRANSLATE_OPENAI_API_KEY` | *(none)* | Bearer token; omitted when unset |
| `EARSS_TRANSLATE_OPENAI_MODEL` | `gpt-4o-mini` | Model id |
| `EARSS_TRANSLATE_OPENAI_TIMEOUT_MS` | `60000` | Per-request timeout |
| `EARSS_TRANSLATE_OPENAI_MAX_CHARS_PER_REQUEST` | `200000` | Batch char budget |
| `EARSS_TRANSLATE_OPENAI_MAX_ITEMS_PER_REQUEST` | `50` | Batch item budget |
| `EARSS_TRANSLATE_OPENAI_JSON_MODE` | `true` | Send `response_format: json_object`; disable for models without JSON mode (fallback: plain `key: text` lines) |

## Use with Earss

Add to your Earss install env (see `earss.env.example` in the Earss repo):

```bash
EARSS_TRANSLATE_PLUGINS=path:../earss_translate_openai
EARSS_TRANSLATE_OPENAI_API_KEY=sk-...
EARSS_TRANSLATE_OPENAI_MODEL=gpt-4o-mini
```

Then enable translation per feed / subscription / category from the Earss
admin console. See Earss `docs/translate.md`.

## Development

```bash
mix deps.get
mix test          # Bypass-backed, no real API calls
mix format --check-formatted
```

## License

Same as Earss (see repository root `LICENSE`).
