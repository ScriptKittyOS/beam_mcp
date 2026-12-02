# SPDX-FileCopyrightText: 2026 Sudo Apt Holdings LLC
# SPDX-License-Identifier: Apache-2.0

defmodule BeamMCP.CursorTest do
  @moduledoc """
  The pagination codec every paginated list of this package shares.

  A cursor is opaque to a client, stable for a position, typed by the list it belongs to, and
  keyed on the item's canonical key rather than an offset -- so a list that changes between
  two pages never skips an item that was there before and is there still. Written red before
  `BeamMCP.Cursor` existed.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias BeamMCP.Cursor

  describe "encode/2 and decode/2" do
    test "round-trips a key under its kind" do
      cursor = Cursor.encode(:resources, "file:///b")
      assert is_binary(cursor)
      assert {:ok, "file:///b"} = Cursor.decode(:resources, cursor)
    end

    test "is stable: the same position is the same bytes" do
      assert Cursor.encode(:resources, "x") == Cursor.encode(:resources, "x")
    end

    test "is opaque by contract: the key is not present as literal bytes, though nothing is signed" do
      cursor = Cursor.encode(:resources, "file:///secret-name")
      refute String.contains?(cursor, "secret-name")
    end

    test "carries only URL-safe characters, so a transport never has to escape it" do
      cursor = Cursor.encode(:resources, "a b/c?d=e&f+g")
      assert cursor =~ ~r/^[A-Za-z0-9_-]+$/
    end

    test "a cursor from another list is refused by kind" do
      cursor = Cursor.encode(:tools, "t")
      assert {:error, {:kind, "tools"}} = Cursor.decode(:resources, cursor)
    end

    test "a cursor that is not base64, not JSON, not version 1 or not the shape is malformed" do
      assert {:error, :malformed} = Cursor.decode(:resources, "not base64!")

      assert {:error, :malformed} =
               Cursor.decode(:resources, Base.url_encode64("nope", padding: false))

      v2 =
        Base.url_encode64(Jason.encode!(%{"v" => 2, "k" => "resources", "a" => "x"}),
          padding: false
        )

      assert {:error, :malformed} = Cursor.decode(:resources, v2)

      no_key = Base.url_encode64(Jason.encode!(%{"v" => 1, "k" => "resources"}), padding: false)
      assert {:error, :malformed} = Cursor.decode(:resources, no_key)

      assert {:error, :malformed} = Cursor.decode(:resources, "")
      assert {:error, :malformed} = Cursor.decode(:resources, 42)
    end

    # "The same position is the same bytes" has to hold for what is read as well as for what
    # is written, or a hop that compares cursors as strings and this server disagree on whether
    # two requests ask for the same page. Until 1.0.2 each of these was read as the position
    # after "x".
    test "a position has one spelling: every other way to write it is malformed" do
      canonical = Cursor.encode(:resources, "x")
      assert {:ok, "x"} = Cursor.decode(:resources, canonical)
      b64 = &Base.url_encode64(&1, padding: false)
      {:ok, json} = Base.url_decode64(canonical, padding: false)

      others = %{
        "padded Base64" => Base.url_encode64(json),
        "a member the codec does not write" =>
          b64.(Jason.encode!(%{"v" => 1, "k" => "resources", "a" => "x", "z" => 0})),
        "space inside the JSON" => b64.(~s({"a": "x", "k": "resources", "v": 1})),
        "the members in another order" => b64.(~s({"v":1,"k":"resources","a":"x"})),
        "the key written as an escape" => b64.(~s({"a":"\\u0078","k":"resources","v":1})),
        "the version written as 1.0" => b64.(~s({"a":"x","k":"resources","v":1.0})),
        "a line end after the JSON" => b64.(json <> "\n"),
        "unused bits set in the last Base64 character" => other_last_character(canonical)
      }

      assert Enum.all?(others, fn {_what, cursor} -> cursor != canonical end)

      read =
        for {what, cursor} <- others, Cursor.decode(:resources, cursor) != {:error, :malformed} do
          what
        end

      assert read == []
    end

    property "decode admits exactly the bytes encode writes" do
      check all(
              key <- StreamData.string(:printable, max_length: 24),
              padded <- StreamData.boolean(),
              gap <- StreamData.member_of(["", " ", "\n"]),
              extra <- StreamData.member_of(["", ~s(,"z":0)]),
              version <- StreamData.member_of(["1", "1.0", "1e0"])
            ) do
        text = ~s({"a":#{gap}#{Jason.encode!(key)},"k":"resources","v":#{version}#{extra}})
        cursor = Base.url_encode64(text, padding: padded)

        if cursor == Cursor.encode(:resources, key) do
          assert {:ok, ^key} = Cursor.decode(:resources, cursor)
        else
          assert {:error, :malformed} = Cursor.decode(:resources, cursor)
        end
      end
    end
  end

  # The same bytes, their last character changed to one that differs only in bits a decoder
  # drops (when the length leaves such bits); otherwise the cursor with one "=" too many.
  defp other_last_character(cursor) do
    alphabet = ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    {head, <<last>>} = String.split_at(cursor, -1)
    index = Enum.find_index(alphabet, &(&1 == last))

    case rem(byte_size(cursor), 4) do
      2 -> head <> <<Enum.at(alphabet, Bitwise.bxor(index, 1))>>
      3 -> head <> <<Enum.at(alphabet, Bitwise.bxor(index, 1))>>
      _ -> cursor <> "="
    end
  end

  describe "page/5" do
    # Items keyed by their own value; the list is given sorted, as every caller sorts it.
    test "the first page from no cursor, and nextCursor present iff something remains" do
      items = ~w(a b c d e)
      assert {~w(a b), next} = Cursor.page(:resources, items, & &1, nil, 2)
      assert {:ok, "b"} = Cursor.decode(:resources, next)
      assert {~w(c d), next2} = Cursor.page(:resources, items, & &1, {:ok, "b"}, 2)
      assert {:ok, "d"} = Cursor.decode(:resources, next2)
      assert {~w(e), nil} = Cursor.page(:resources, items, & &1, {:ok, "d"}, 2)
    end

    test "an exact fit ends without a cursor" do
      assert {~w(a b), nil} = Cursor.page(:resources, ~w(a b), & &1, nil, 2)
    end

    test "an empty list is an empty page without a cursor" do
      assert {[], nil} = Cursor.page(:resources, [], & &1, nil, 2)
    end

    test "a position whose key is no longer present still means after that key" do
      # "b" was deleted between pages: the next page starts at the first key greater than "b".
      assert {~w(c d), _} = Cursor.page(:resources, ~w(a c d e), & &1, {:ok, "b"}, 2)
    end

    test "the page is keyed on the given key function, not the item" do
      items = [%{uri: "u1", n: 1}, %{uri: "u2", n: 2}, %{uri: "u3", n: 3}]
      assert {[%{n: 2}, %{n: 3}], nil} = Cursor.page(:resources, items, & &1.uri, {:ok, "u1"}, 5)
    end
  end

  # These properties walk pages through encode/decode as the server does, so the kind and
  # the codec are exercised together.
  defp walk(items, size, kind) do
    Stream.unfold({:start, nil}, fn
      :done ->
        nil

      {_, cursor} ->
        position = if cursor, do: Cursor.decode(kind, cursor), else: nil
        {page, next} = Cursor.page(:resources, items, & &1, position, size)
        {page, if(next, do: {:next, next}, else: :done)}
    end)
    |> Enum.to_list()
  end

  property "walking every page yields exactly the sorted list, no duplicate, no gap" do
    check all(
            keys <- uniq_list_of(string(:printable, min_length: 1), max_length: 40),
            size <- integer(1..7)
          ) do
      sorted = Enum.sort(keys)
      pages = walk(sorted, size, :resources)
      assert List.flatten(pages) == sorted
      assert Enum.all?(Enum.drop(pages, -1), &(length(&1) == size))
    end
  end

  property "an item inserted between two pages never drops an item that was there before" do
    check all(
            keys <-
              uniq_list_of(string(:printable, min_length: 1), min_length: 2, max_length: 30),
            extra <- string(:printable, min_length: 1),
            size <- integer(1..5)
          ) do
      sorted = Enum.sort(keys)
      {first, next} = Cursor.page(:resources, sorted, & &1, nil, size)
      grown = Enum.sort(Enum.uniq([extra | sorted]))

      rest =
        if next do
          walk_from = fn cursor ->
            Stream.unfold({:start, cursor}, fn
              :done ->
                nil

              {_, c} ->
                {page, n} =
                  Cursor.page(:resources, grown, & &1, Cursor.decode(:resources, c), size)

                {page, if(n, do: {:next, n}, else: :done)}
            end)
            |> Enum.to_list()
            |> List.flatten()
          end

          walk_from.(next)
        else
          []
        end

      # Every original key is in the first page or in the pages after the insertion.
      assert MapSet.subset?(MapSet.new(sorted), MapSet.new(first ++ rest))
    end
  end
end
