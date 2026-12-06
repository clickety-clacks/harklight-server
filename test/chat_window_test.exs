defmodule AttentionServer.ChatWindowTest do
  use ExUnit.Case, async: true

  alias AttentionServer.ChatWindow

  test "Chat closes 10 minutes after the terminal time" do
    assert ChatWindow.closes_at(1_000) == 601_000
    assert ChatWindow.closes_at(nil) == nil
    refute ChatWindow.passed?(601_000, 600_999)
    assert ChatWindow.passed?(601_000, 601_000)
  end

  test "Item.chat gains closes_at_ms, and closed once passed or closed explicitly" do
    assert ChatWindow.put_chat(%{"started" => false}, nil, false, 5) == %{"started" => false}
    assert ChatWindow.put_chat(%{}, 601_000, false, 600_999) == %{"closes_at_ms" => 601_000}
    assert ChatWindow.put_chat(%{}, 601_000, false, 601_000) == %{"closes_at_ms" => 601_000, "closed" => true}
    assert ChatWindow.put_chat(%{}, 601_000, true, 1_000) == %{"closes_at_ms" => 601_000, "closed" => true}
  end

  test "entry windows round minutes up, never below 0, and only after the item closed" do
    assert ChatWindow.entry_window(0, 0, 0) == %{"closes_at_ms" => 600_000, "minutes_left" => 10}
    assert ChatWindow.entry_window(0, 1, 540_001) == %{"closes_at_ms" => 600_000, "minutes_left" => 1}
    assert ChatWindow.entry_window(0, 1, 599_999) == %{"closes_at_ms" => 600_000, "minutes_left" => 1}
    assert ChatWindow.entry_window(0, 1, 700_000) == %{"closes_at_ms" => 600_000, "minutes_left" => 0}
    assert ChatWindow.entry_window(10, 9, 10) == nil
    assert ChatWindow.entry_window(nil, 9, 10) == nil
  end
end
