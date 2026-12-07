defmodule Amur.User do
  @moduledoc """
  Types for the normalized user passed to OAuth callbacks.

  Provider-specific fields may be included in addition to the common fields.
  """

  @typedoc """
  A user normalized by an `Amur.Provider`.

  `:provider` is always added by Amur before the success callback is invoked.
  The other common fields are optional because providers do not all expose the
  same information.
  """
  @type t :: %{
          required(:provider) => String.t(),
          optional(:uid) => String.t(),
          optional(:email) => String.t() | nil,
          optional(:name) => String.t() | nil,
          optional(:avatar) => String.t() | nil,
          optional(atom()) => term()
        }

  @doc """
  Joins name parts with a space, skipping `nil` and empty parts.

  Returns `nil` when no part is left, so a provider that omits the name yields
  `nil` rather than a blank string.

      iex> Amur.User.full_name(["Ada", nil])
      "Ada"

      iex> Amur.User.full_name([nil, ""])
      nil
  """
  @spec full_name([String.t() | nil]) :: String.t() | nil
  def full_name(parts) do
    case Enum.filter(parts, &(is_binary(&1) and &1 != "")) do
      [] -> nil
      parts -> Enum.join(parts, " ")
    end
  end
end
