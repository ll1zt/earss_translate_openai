defmodule EarssTranslateOpenai do
  @moduledoc """
  Earss translation plugin backed by an OpenAI-compatible chat completions API.

  Implements `Earss.Source.Translator` and registers with the host's
  `Earss.Translate.Registry` at startup (silently skipped when the host app is
  absent, e.g. `mix test`).

  ## Modules

    * `EarssTranslateOpenai.Translator` — the `Earss.Source.Translator` implementation
    * `EarssTranslateOpenai.Config` — env-var configuration (`EARSS_TRANSLATE_OPENAI_*`)
    * `EarssTranslateOpenai.Prompt` — pure prompt building / response parsing
    * `EarssTranslateOpenai.Client` — chat-completions HTTP with bounded retries

  ## Privacy

  Entry text is sent to the configured API provider for translation. Operators
  must choose a provider they trust; see `README.md`.
  """

  @doc "Short description for host admin UIs."
  def description, do: "OpenAI-compatible chat completions translator"
end
