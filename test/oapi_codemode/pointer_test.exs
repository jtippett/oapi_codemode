defmodule OapiCodemode.PointerTest do
  use ExUnit.Case, async: true

  alias OapiCodemode.Pointer

  @doc_with_array %{
    "paths" => %{
      "/a" => %{
        "parameters" => [
          %{"name" => "page", "in" => "query"},
          %{"name" => "size", "in" => "query"}
        ]
      }
    }
  }

  describe "resolve/2 (maps only)" do
    test "walks map keys and unescapes ~1 and ~0" do
      doc = %{"paths" => %{"/a~b" => %{"get" => %{"ok" => true}}}}

      assert {:ok, %{"ok" => true}} = Pointer.resolve(doc, "#/paths/~1a~0b/get")
    end

    test "a missing key, an external ref and a non-map node are :error" do
      assert :error = Pointer.resolve(%{"a" => %{}}, "#/a/nope")
      assert :error = Pointer.resolve(%{"a" => %{}}, "other.yaml#/a")
      assert :error = Pointer.resolve(%{"a" => "scalar"}, "#/a/b")
    end

    test "an array index does not resolve by default" do
      # Parity with 0.4.0: `Deref` and every other existing caller use this
      # arity, and a pointer into an array must stay `:error` for them.
      assert :error = Pointer.resolve(@doc_with_array, "#/paths/~1a/parameters/0")
      assert :error = Pointer.resolve(@doc_with_array, "#/paths/~1a/parameters/0/name")
    end
  end

  describe "resolve/3 with arrays: true" do
    test "resolves a numeric array index, and keeps walking past it" do
      assert {:ok, %{"name" => "page", "in" => "query"}} =
               Pointer.resolve(@doc_with_array, "#/paths/~1a/parameters/0", arrays: true)

      assert {:ok, "size"} =
               Pointer.resolve(@doc_with_array, "#/paths/~1a/parameters/1/name", arrays: true)
    end

    test "out-of-range, non-numeric and non-canonical indexes are :error" do
      for token <- ["2", "-1", "-", "01", "1.0", "name"] do
        assert :error =
                 Pointer.resolve(@doc_with_array, "#/paths/~1a/parameters/#{token}", arrays: true)
      end
    end

    test "map walking is unchanged when the option is on" do
      assert {:ok, list} =
               Pointer.resolve(@doc_with_array, "#/paths/~1a/parameters", arrays: true)

      assert length(list) == 2
      assert :error = Pointer.resolve(@doc_with_array, "#/paths/~1nope", arrays: true)
    end
  end

  describe "escape/1" do
    test "escapes ~ before /" do
      assert Pointer.escape("a/b~c") == "a~1b~0c"
      assert Pointer.resolve(%{"a/b~c" => 1}, "#/" <> Pointer.escape("a/b~c")) == {:ok, 1}
    end
  end
end
