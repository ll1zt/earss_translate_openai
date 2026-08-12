defmodule EarssTranslateOpenai.TranslatorTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias EarssTranslateOpenai.Translator

  @payload %{
    ref: 1,
    title: "Hello world",
    content: "<p>First paragraph.</p><p>Second paragraph.</p>"
  }

  defp url(bypass), do: "http://localhost:#{bypass.port}/v1"

  defp ok_opts(bypass) do
    [
      base_url: url(bypass),
      api_key: "test-key",
      timeout_ms: 5_000,
      max_items: 50,
      max_chars: 100_000
    ]
  end

  defp json_resp(conn, content) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(
      200,
      Jason.encode!(%{"choices" => [%{"message" => %{"content" => content}}]})
    )
  end

  describe "id/adapter_api/provider_info" do
    test "implements the enricher contract" do
      assert Translator.id() == "openai"
      assert Translator.adapter_api() == Earss.Source.Enricher.api_version()
      assert %{name: _, base_url: _, model: _} = Translator.provider_info()
    end
  end

  describe "enrich/2" do
    test "falls back to the next model when the primary fails (quota/5xx)" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        {:ok, body, conn} = read_body(conn)
        payload = Jason.decode!(body)
        model = payload["model"]
        send(parent, {:model, model})

        if model == "quota-model" do
          send_resp(conn, 429, Jason.encode!(%{"error" => %{"message" => "quota"}}))
        else
          json_resp(
            conn,
            Jason.encode!(%{
              "translations" => [
                %{"key" => "t", "translated" => "你好世界"},
                %{"key" => "b0", "translated" => "第一段。"},
                %{"key" => "b1", "translated" => "第二段。"}
              ]
            })
          )
        end
      end)

      opts =
        ok_opts(bypass)
        |> Keyword.put(:models, ["quota-model", "backup-model"])
        |> Keyword.put(:target_lang, "zh")

      assert {:ok, [%{ref: 1, meta: %{model: "backup-model"}}]} =
               Translator.enrich([@payload], opts)

      assert_received {:model, "quota-model"}
      assert_received {:model, "backup-model"}
    end

    test "all models failing returns an error" do
      bypass = Bypass.open()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        send_resp(conn, 429, Jason.encode!(%{"error" => %{"message" => "quota"}}))
      end)

      opts =
        ok_opts(bypass)
        |> Keyword.put(:models, ["m1", "m2"])
        |> Keyword.put(:target_lang, "zh")

      assert {:error, {:http, 429}} = Translator.enrich([@payload], opts)
    end

    test "posts chat completions; returns ref-echoed enriched fields" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        send(parent, {:request, conn.method, conn.request_path})

        assert get_req_header(conn, "authorization") == ["Bearer test-key"]

        {:ok, body, conn} = read_body(conn)
        payload = Jason.decode!(body)
        assert payload["model"] == "gpt-4o-mini"
        assert payload["temperature"] == 0
        assert payload["response_format"] == %{"type" => "json_object"}

        [sys, user] = payload["messages"]
        assert sys["role"] == "system"
        assert sys["content"] =~ "into zh"
        assert sys["content"] =~ "⟦n⟧"

        items = Jason.decode!(user["content"])["items"]
        # title + two content blocks
        assert Enum.map(items, & &1["key"]) == ["t", "b0", "b1"]

        json_resp(
          conn,
          Jason.encode!(%{
            "translations" => [
              %{"key" => "t", "translated" => "你好世界"},
              %{"key" => "b0", "translated" => "第一段。"},
              %{"key" => "b1", "translated" => "第二段。"}
            ]
          })
        )
      end)

      assert {:ok,
              [
                %{
                  ref: 1,
                  title: "你好世界",
                  content: "<p>第一段。</p><p>第二段。</p>",
                  meta: %{model: "gpt-4o-mini"}
                }
              ]} = Translator.enrich([@payload], Keyword.put(ok_opts(bypass), :target_lang, "zh"))

      assert_received {:request, "POST", "/v1/chat/completions"}
    end

    test "skips authorization header when no api key is configured" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        send(parent, :no_auth_header)
        assert get_req_header(conn, "authorization") == []

        json_resp(
          conn,
          Jason.encode!(%{
            "translations" => [
              %{"key" => "t", "translated" => "x"},
              %{"key" => "b0", "translated" => "y"},
              %{"key" => "b1", "translated" => "z"}
            ]
          })
        )
      end)

      opts = ok_opts(bypass) |> Keyword.delete(:api_key) |> Keyword.put(:target_lang, "zh")
      assert {:ok, _} = Translator.enrich([@payload], opts)
      assert_received :no_auth_header
    end

    test "splits oversized batches across requests" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        {:ok, body, conn} = read_body(conn)

        items =
          body
          |> Jason.decode!()
          |> Map.get("messages")
          |> List.last()
          |> Map.get("content")
          |> Jason.decode!()
          |> Map.get("items")

        send(parent, {:batch, Enum.map(items, & &1["key"])})

        resp =
          Enum.map(items, fn item ->
            %{"key" => item["key"], "translated" => "译-" <> item["key"]}
          end)

        json_resp(conn, Jason.encode!(%{"translations" => resp}))
      end)

      opts = ok_opts(bypass) |> Keyword.put(:max_items, 2) |> Keyword.put(:target_lang, "zh")
      assert {:ok, [%{ref: 1, title: _, content: _}]} = Translator.enrich([@payload], opts)

      # title + b0 in one batch, b1 alone
      assert_received {:batch, first}
      assert_received {:batch, second}
      assert first == ["t", "b0"]
      assert second == ["b1"]
    end

    test "errors when the response drops a key" do
      bypass = Bypass.open()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        json_resp(
          conn,
          Jason.encode!(%{"translations" => [%{"key" => "t", "translated" => "只有 t"}]})
        )
      end)

      opts = ok_opts(bypass) |> Keyword.put(:target_lang, "zh")
      assert {:error, :key_mismatch} = Translator.enrich([@payload], opts)
    end

    test "retries 5xx with backoff then returns the error" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        send(parent, :hit)
        send_resp(conn, 500, "boom")
      end)

      opts = ok_opts(bypass) |> Keyword.put(:target_lang, "zh")
      assert {:error, {:http, 500}} = Translator.enrich([@payload], opts)
      assert_received :hit
      assert_received :hit
      assert_received :hit
    end

    test "surfaces non-retryable HTTP errors immediately" do
      bypass = Bypass.open()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        send_resp(conn, 400, Jason.encode!(%{"error" => %{"message" => "bad request"}}))
      end)

      opts = ok_opts(bypass) |> Keyword.put(:target_lang, "zh")
      assert {:error, {:http, 400, _}} = Translator.enrich([@payload], opts)
    end

    test "returns transport errors (connection refused)" do
      # No Bypass: pointing at a closed port yields a transport error fast.
      opts = [base_url: "http://127.0.0.1:1/v1", api_key: "k", timeout_ms: 100, target_lang: "zh"]
      assert {:error, {:transport, _}} = Translator.enrich([@payload], opts)
    end

    test "rejects missing target_lang" do
      assert {:error, :missing_target_lang} = Translator.enrich([@payload], [])
    end

    test "accepts an empty batch" do
      assert {:ok, []} = Translator.enrich([], target_lang: "zh")
    end
  end

  describe "skip?/2" do
    test "uses the local heuristic for the target lang" do
      assert Translator.skip?(%{title: "这是一段中文内容。"}, target_lang: "zh")
      refute Translator.skip?(%{title: "Hello"}, target_lang: "zh")
      refute Translator.skip?(%{title: "Hello"}, target_lang: nil)
    end
  end

  describe "split_blocks/1" do
    test "splits html back into block-level units" do
      html = "<p>一</p><p>二</p><pre>code</pre>"
      assert {:ok, ["<p>一</p>", "<p>二</p>", "<pre>code</pre>"]} = Translator.split_blocks(html)
    end
  end
end
