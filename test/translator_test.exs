defmodule EarssTranslateOpenai.TranslatorTest do
  use ExUnit.Case, async: true

  import Plug.Conn

  alias EarssTranslateOpenai.Translator

  @items [
    %{key: "t", text: "Hello world"},
    %{key: "b0", text: "First paragraph with a ⟦0⟧ link."}
  ]

  defp url(bypass), do: "http://localhost:#{bypass.port}/v1"

  defp ok_opts(bypass) do
    [base_url: url(bypass), api_key: "test-key", timeout_ms: 5_000, max_items: 50, max_chars: 100_000]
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
    test "implements the translator contract" do
      assert Translator.id() == "openai"
      assert Translator.adapter_api() == Earss.Source.Translator.api_version()
      assert %{name: _, base_url: _, model: _} = Translator.provider_info()
    end
  end

  describe "translate/2" do
    test "posts chat completions with auth, model and json mode; returns translations in order" do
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

        user_items = Jason.decode!(user["content"])["items"]
        assert length(user_items) == 2

        json_resp(
          conn,
          Jason.encode!(%{
            "translations" => [
              %{"key" => "t", "translated" => "你好世界"},
              %{"key" => "b0", "translated" => "带 ⟦0⟧ 链接的第一段。"}
            ]
          })
        )
      end)

      assert {:ok,
              [
                %{key: "t", translated: "你好世界"},
                %{key: "b0", translated: "带 ⟦0⟧ 链接的第一段。"}
              ]} = Translator.translate(@items, Keyword.put(ok_opts(bypass), :target_lang, "zh"))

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
              %{"key" => "b0", "translated" => "y"}
            ]
          })
        )
      end)

      opts = ok_opts(bypass) |> Keyword.delete(:api_key) |> Keyword.put(:target_lang, "zh")
      assert {:ok, _} = Translator.translate(@items, opts)
      assert_received :no_auth_header
    end

    test "splits oversized batches across requests" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        {:ok, body, conn} = read_body(conn)
        items = Jason.decode!(body)["messages"] |> List.last() |> Map.get("content") |> Jason.decode!()
        send(parent, {:batch, items["items"]})

        resp =
          Enum.map(items["items"], fn item ->
            %{"key" => item["key"], "translated" => "译-" <> item["key"]}
          end)

        json_resp(conn, Jason.encode!(%{"translations" => resp}))
      end)

      items = [
        %{key: "t", text: "one"},
        %{key: "b0", text: "two"},
        %{key: "b1", text: "three"}
      ]

      opts = ok_opts(bypass) |> Keyword.put(:max_items, 2) |> Keyword.put(:target_lang, "zh")
      assert {:ok, results} = Translator.translate(items, opts)
      assert Enum.map(results, & &1.key) == ["t", "b0", "b1"]

      assert_received {:batch, first}
      assert_received {:batch, second}
      assert length(first) == 2
      assert length(second) == 1
    end

    test "errors when the response drops a key" do
      bypass = Bypass.open()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        json_resp(conn, Jason.encode!(%{"translations" => [%{"key" => "t", "translated" => "只有 t"}]}))
      end)

      opts = ok_opts(bypass) |> Keyword.put(:target_lang, "zh")
      assert {:error, :key_mismatch} = Translator.translate(@items, opts)
    end

    test "retries 5xx with backoff then returns the error" do
      bypass = Bypass.open()
      parent = self()

      Bypass.expect(bypass, "POST", "/v1/chat/completions", fn conn ->
        send(parent, :hit)
        send_resp(conn, 500, "boom")
      end)

      opts = ok_opts(bypass) |> Keyword.put(:target_lang, "zh")
      assert {:error, {:http, 500}} = Translator.translate(@items, opts)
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
      assert {:error, {:http, 400, _}} = Translator.translate(@items, opts)
    end

    test "returns transport errors (connection refused)" do
      # No Bypass: pointing at a closed port yields a transport error fast.
      opts = [base_url: "http://127.0.0.1:1/v1", api_key: "k", timeout_ms: 100, target_lang: "zh"]
      assert {:error, {:transport, _}} = Translator.translate(@items, opts)
    end

    test "rejects missing target_lang" do
      assert {:error, :missing_target_lang} = Translator.translate(@items, [])
    end

    test "rejects empty input" do
      assert {:error, :empty_input} = Translator.translate([], [target_lang: "zh"])
    end

    test "rejects items without key/text" do
      assert {:error, :invalid_item} = Translator.translate([%{key: "t"}], [target_lang: "zh"])
    end
  end
end
