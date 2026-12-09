defmodule Aviary.Repo.Migrations.CreateSectionAccess do
  use Ecto.Migration

  import Ecto.Query

  @tables_that_record_who_has_used_aviary [
    {"library_entries", :jellyfin_user_id},
    {"user_backfills", :jellyfin_user_id},
    {"user_preferences", :jellyfin_user_id},
    {"recent_searches", :jellyfin_user_id},
    {"daily_wire_progress", :user_id}
  ]
  @everyone "*"
  @sqlite_true 1
  @sqlite_false 0

  def up do
    create table(:section_access) do
      add :jellyfin_user_id, :string, null: false
      add :nhl, :boolean, null: false, default: false
      add :daily_wire, :boolean, null: false, default: false

      timestamps()
    end

    create unique_index(:section_access, [:jellyfin_user_id])

    flush()
    keep_what_existing_accounts_already_had()
  end

  def down do
    drop table(:section_access)
  end

  defp keep_what_existing_accounts_already_had do
    allowed_daily_wire = accounts_the_daily_wire_login_allowed()
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

    existing_accounts =
      Enum.uniq(accounts_that_have_used_aviary() ++ (allowed_daily_wire -- [@everyone]))

    rows =
      Enum.map(existing_accounts, fn account_id ->
        %{
          jellyfin_user_id: account_id,
          nhl: @sqlite_true,
          daily_wire:
            if(@everyone in allowed_daily_wire or account_id in allowed_daily_wire,
              do: @sqlite_true,
              else: @sqlite_false
            ),
          inserted_at: now,
          updated_at: now
        }
      end)

    repo().insert_all("section_access", rows)
  end

  defp accounts_that_have_used_aviary do
    Enum.flat_map(@tables_that_record_who_has_used_aviary, fn {table, column} ->
      repo().all(from(row in table, distinct: true, select: field(row, ^column)))
    end)
  end

  defp accounts_the_daily_wire_login_allowed do
    with path when is_binary(path) <- Application.get_env(:aviary, :daily_wire_token_file),
         {:ok, contents} <- File.read(path),
         {:ok, %{"allowed_user_ids" => account_ids}} when is_list(account_ids) <-
           Jason.decode(contents) do
      account_ids
    else
      _ -> []
    end
  end
end
