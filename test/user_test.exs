defmodule Amur.UserTest do
  use ExUnit.Case, async: true

  doctest Amur.User

  test "full_name/1 joins present parts and skips blanks" do
    assert Amur.User.full_name(["Ada", "Lovelace"]) == "Ada Lovelace"
    assert Amur.User.full_name(["", "Lovelace"]) == "Lovelace"
    assert Amur.User.full_name([nil, nil]) == nil
  end
end
