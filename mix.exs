defmodule EarssTranslateOpenai.MixProject do
  use Mix.Project

  def project do
    [
      app: :earss_translate_openai,
      version: "0.1.0",
      elixir: "~> 1.15",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Earss translation plugin via OpenAI-compatible chat completions APIs"
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {EarssTranslateOpenai.Application, []}
    ]
  end

  defp deps do
    [
      # Contract package (C2). Prefer path next to a local earss checkout; or git:
      # {:earss_source, github: "ll1zt/earss", sparse: "packages/earss_source", tag: "..."}
      {:earss_source, path: "../earss/packages/earss_source"},
      {:req, "~> 0.5"},
      {:floki, "~> 0.36"},
      {:jason, "~> 1.4"},
      {:bypass, "~> 2.1", only: :test}
    ]
  end
end
