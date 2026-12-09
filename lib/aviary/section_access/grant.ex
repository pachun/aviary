defmodule Aviary.SectionAccess.Grant do
  @moduledoc """
  The sections one account has been given, keyed by Jellyfin identity.
  """
  use Ecto.Schema
  import Ecto.Changeset

  schema "section_access" do
    field :jellyfin_user_id, :string
    field :nhl, :boolean, default: false
    field :daily_wire, :boolean, default: false

    timestamps()
  end

  def changeset(grant, attrs) do
    grant
    |> cast(attrs, [:jellyfin_user_id, :nhl, :daily_wire])
    |> validate_required([:jellyfin_user_id, :nhl, :daily_wire])
    |> unique_constraint(:jellyfin_user_id)
  end
end
