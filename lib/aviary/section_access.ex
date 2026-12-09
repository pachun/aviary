defmodule Aviary.SectionAccess do
  @moduledoc """
  Which accounts may open the NHL and Daily Wire sections. The Jellyfin
  administrator gives or takes each one per account from Settings; an
  account that has been given nothing has neither.

  Only those two are given out. A section the server defines itself in
  its sections file is shown to every account.
  """
  import Ecto.Query

  alias Aviary.{DailyWire, Live, Repo, Sections, Series}
  alias Aviary.SectionAccess.Grant

  @none %{nhl: false, daily_wire: false}

  def none, do: @none

  @doc "The sections this server has to give out, each `%{key, label}`."
  def sections_to_give do
    Enum.filter(
      [
        Live.sports?() && %{key: :nhl, label: Live.label()},
        (Sections.series() == nil and DailyWire.connected?()) &&
          %{key: :daily_wire, label: Series.label()}
      ],
      & &1
    )
  end

  @doc "What one account has been given, as `%{nhl, daily_wire}`."
  def of(account_id) when is_binary(account_id) do
    Repo.one(
      from g in Grant,
        where: g.jellyfin_user_id == ^account_id,
        select: %{nhl: g.nhl, daily_wire: g.daily_wire}
    ) || @none
  end

  def given?(account_id, section) when is_binary(account_id) and section in [:nhl, :daily_wire],
    do: Map.fetch!(of(account_id), section)

  def given?(_account_id, _section), do: false

  def give(account_id, %{nhl: nhl, daily_wire: daily_wire})
      when is_binary(account_id) and is_boolean(nhl) and is_boolean(daily_wire) do
    %Grant{}
    |> Grant.changeset(%{jellyfin_user_id: account_id, nhl: nhl, daily_wire: daily_wire})
    |> Repo.insert(
      on_conflict: {:replace, [:nhl, :daily_wire, :updated_at]},
      conflict_target: :jellyfin_user_id
    )

    :ok
  end

  def forget(account_id) do
    Repo.delete_all(from(g in Grant, where: g.jellyfin_user_id == ^account_id))
    :ok
  end
end
