defmodule EarssTranslateOpenai.PromptTest do
  use ExUnit.Case, async: true

  alias EarssTranslateOpenai.Prompt

  describe "system_message/1" do
    test "names the target language and placeholder rule" do
      msg = Prompt.system_message("zh")
      assert msg =~ "into zh"
      assert msg =~ "⟦n⟧"
      assert msg =~ "JSON object"
    end
  end

  describe "user_message/1" do
    test "serializes items as a JSON object" do
      body = Prompt.user_message([%{key: "t", text: "Hello"}])
      assert Jason.decode!(body) == %{"items" => [%{"key" => "t", "text" => "Hello"}]}
    end
  end

  describe "messages/3" do
    test "returns system + user messages" do
      [sys, user] = Prompt.messages([%{key: "t", text: "x"}], "zh", %{})
      assert sys.role == "system"
      assert user.role == "user"
    end
  end

  describe "parse_response/1" do
    test "accepts a clean JSON body" do
      body = Jason.encode!(%{"translations" => [%{"key" => "t", "translated" => "你好"}]})
      assert {:ok, [%{key: "t", translated: "你好"}]} = Prompt.parse_response(body)
    end

    test "accepts a translations map keyed by input key" do
      body = Jason.encode!(%{"translations" => %{"t" => "你好"}})
      assert {:ok, [%{key: "t", translated: "你好"}]} = Prompt.parse_response(body)
    end

    test "extracts JSON wrapped in markdown fences / prose" do
      body = """
      Here you go:

      ```json
      {"translations": [{"key": "b0", "translated": "你好"}]}
      ```
      """

      assert {:ok, [%{key: "b0", translated: "你好"}]} = Prompt.parse_response(body)
    end

    test "falls back to one key: value pair per line" do
      body = "t: 你好\nb0: 世界"

      assert {:ok, [%{key: "t", translated: "你好"}, %{key: "b0", translated: "世界"}]} =
               Prompt.parse_response(body)
    end

    test "rejects bodies with no usable structure" do
      assert {:error, :invalid_response} = Prompt.parse_response("sorry, I cannot do that")
      assert {:error, :invalid_response} = Prompt.parse_response("")
      assert {:error, :invalid_response} = Prompt.parse_response(nil)
    end

    test "rejects items missing translated text" do
      body = Jason.encode!(%{"translations" => [%{"key" => "t"}]})
      assert {:error, :invalid_response} = Prompt.parse_response(body)
    end
  end
end
