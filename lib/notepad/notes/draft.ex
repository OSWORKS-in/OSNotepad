defmodule Notepad.Notes.Draft do
  @moduledoc """
  Text a user typed that is not saved in a note yet (`Notepad.Notes.Drafts`).
  Only that user sees it. `lock_version` is the version of the note the text
  was written on, or nil for a new note.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "note_drafts" do
    field :key, :string
    field :title, :string, default: ""
    field :content, :map
    field :lock_version, :integer
    belongs_to :user, Notepad.Accounts.User
    belongs_to :note, Notepad.Notes.Note
    timestamps(type: :utc_datetime_usec)
  end
end
