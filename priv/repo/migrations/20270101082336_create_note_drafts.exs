defmodule Notepad.Repo.Migrations.CreateNoteDrafts do
  @moduledoc "Typed text that is not saved yet: each user's own, not shared."
  use Ecto.Migration

  def change do
    create table(:note_drafts) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      # Which open editor the text is from, so one never replaces another's.
      add :key, :string, null: false
      # Empty for a new note, or once the note is deleted.
      add :note_id, references(:notes, on_delete: :nilify_all)
      add :lock_version, :integer
      add :title, :string, null: false, default: ""
      add :content, :map
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:note_drafts, [:user_id, :key])
    create index(:note_drafts, [:note_id])
    create index(:note_drafts, [:updated_at])
  end
end
