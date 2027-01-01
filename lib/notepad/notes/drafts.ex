defmodule Notepad.Notes.Drafts do
  @moduledoc """
  Drafts: what a user typed that no save took yet, kept so that a crash, a
  refused save or a change by someone else does not lose it.

  The editor sends a draft at most every two seconds while there is unsaved
  text. Each open editor has its own key, so its draft is replaced by the next
  one and never by another editor's. The draft is deleted as soon as the text
  is saved, or when the user gives it up. What is left is offered to the user
  the next time they open their notes.

  A draft belongs to the user who wrote it and to nobody else, Admins
  included: every function here takes that user and looks only at their own
  rows. Drafts are not in the list of notes, the search, exports, backups or
  the activity log. They are deleted after 30 days.
  """

  import Ecto.Query
  alias Notepad.{Authz, Notes, Repo}
  alias Notepad.Notes.{Content, Draft, Note}

  @keep_days 30
  @untitled "Untitled note"

  @doc "A key for a newly opened editor."
  @spec new_key() :: String.t()
  def new_key, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  @doc "True if `key` looks like one of `new_key/0`. It may come back from the browser."
  @spec key?(term()) :: boolean()
  def key?(key), do: is_binary(key) and key =~ ~r/\A[A-Za-z0-9_-]{24}\z/

  @doc """
  Keeps the text of one editor, in place of what it kept before. `note` is the
  note it was written on, as it was when it was opened or last saved.

  Text that is too large even for a note is refused with a message.
  """
  @spec save(Notepad.Accounts.User.t(), String.t(), Note.t(), map()) ::
          {:ok, Draft.t()} | {:error, :forbidden | String.t()}
  def save(actor, key, %Note{} = note, attrs) do
    # The note may be deleted by now: its text is then kept as a new note's.
    note_id = if note.id && Repo.exists?(from n in Note, where: n.id == ^note.id), do: note.id

    with :ok <- Authz.authorize(actor, :create_note),
         {:ok, content} <- attrs["content"] |> own_pictures(note_id) |> Content.clean(note_id) do
      Repo.insert(
        %Draft{
          user_id: actor.id,
          key: key,
          note_id: note_id,
          lock_version: note_id && note.lock_version,
          title: title(attrs["title"]),
          content: content
        },
        on_conflict: {:replace, [:note_id, :lock_version, :title, :content, :updated_at]},
        conflict_target: [:user_id, :key]
      )
    end
  end

  defp title(title) when is_binary(title),
    do: title |> String.replace("\0", "") |> String.trim() |> String.slice(0, Note.title_max())

  defp title(_), do: ""

  # Without the pictures that are not this note's own: one of them must not be
  # the reason that the text is lost.
  defp own_pictures(%{"type" => "image"} = node, note_id) do
    src = is_map(node["attrs"]) && node["attrs"]["src"]

    if note_id && is_binary(src) && String.starts_with?(src, "/notes/#{note_id}/assets/"),
      do: node
  end

  defp own_pictures(%{"content" => children} = node, note_id) when is_list(children) do
    %{
      node
      | "content" => children |> Enum.map(&own_pictures(&1, note_id)) |> Enum.reject(&is_nil/1)
    }
  end

  defp own_pictures(node, _note_id), do: node

  @doc "The user's drafts, the newest first, without the one with the key `except`."
  @spec list(Notepad.Accounts.User.t(), String.t() | nil) :: [Draft.t()]
  def list(actor, except \\ nil) do
    Repo.all(
      from d in own(actor),
        where: d.key != ^(except || ""),
        order_by: [desc: d.updated_at, desc: d.id],
        preload: [note: ^from(n in Note, select: struct(n, [:id, :title]))]
    )
  end

  @doc "Deletes the draft of one editor, if there is one."
  @spec delete_key(Notepad.Accounts.User.t(), String.t()) :: :ok
  def delete_key(actor, key) do
    Repo.delete_all(from d in own(actor), where: d.key == ^key)
    :ok
  end

  @doc "Deletes one of the user's drafts, if it is still there."
  @spec delete(Notepad.Accounts.User.t(), term()) :: :ok
  def delete(actor, id) do
    with {:ok, draft} <- fetch(actor, id), do: delete_key(actor, draft.key)
    :ok
  end

  @doc """
  Puts a draft back. It never overwrites anything: the text goes into its note
  only if nobody changed the note since and the user may still edit it;
  otherwise it becomes a new note, with copies of the pictures in it.

  The draft is then deleted. Text no note can take (it is too long) is given
  back as `{:unsaved, note, draft}`, to be opened in the editor, and its draft
  stays until it is saved.
  """
  @spec restore(Notepad.Accounts.User.t(), term()) ::
          {:ok, :same | :new, Note.t()}
          | {:unsaved, Note.t(), Draft.t()}
          | {:error, :not_found | :forbidden | String.t() | {:not_saved, atom()}}
  def restore(actor, id) do
    with {:ok, draft} <- fetch(actor, id) do
      note = Repo.get(Note, draft.note_id || 0)

      result =
        if note && note.lock_version == draft.lock_version && Authz.can?(actor, :edit_note, note),
          do: put_back(actor, note, draft),
          else: make_new(actor, draft)

      with {:ok, _, _} <- result, do: delete_key(actor, draft.key)
      result
    end
  end

  defp put_back(actor, note, draft) do
    # An empty title means that the note keeps the one it has, as in the editor.
    attrs = if draft.title == "", do: %{}, else: %{"title" => draft.title}

    case Notes.autosave(
           actor,
           note.id,
           Map.put(attrs, "content", draft.content),
           note.lock_version
         ) do
      {:ok, note} -> {:ok, :same, note}
      {:error, %Ecto.Changeset{}} -> {:unsaved, note, draft}
      {:error, {:not_saved, _}} = error -> error
      # Changed, deleted or taken away in this moment.
      {:error, _} -> make_new(actor, draft)
    end
  end

  defp make_new(actor, draft) do
    title = if draft.title == "", do: @untitled, else: draft.title
    content = own_pictures(draft.content, draft.note_id)
    attrs = %{"title" => title, "content" => content}

    case Notes.create_from_draft(actor, draft.note_id, attrs) do
      {:ok, note} ->
        {:ok, :new, note}

      {:error, %Ecto.Changeset{}} ->
        {:unsaved, %Note{}, %{draft | content: own_pictures(content, nil)}}

      {:error, _} = error ->
        error
    end
  end

  @doc "Deletes the drafts nobody came back for in #{@keep_days} days."
  @spec delete_old(DateTime.t()) :: :ok
  def delete_old(now \\ DateTime.utc_now()) do
    old = from d in Draft, where: d.updated_at < ^DateTime.add(now, -@keep_days, :day)
    # Looked for first: nearly always there is nothing to write.
    if Repo.exists?(old), do: Repo.delete_all(old)
    :ok
  end

  defp own(%{id: user_id}), do: from(d in Draft, where: d.user_id == ^user_id)

  defp fetch(actor, id) do
    with {int, ""} <- Integer.parse(to_string(id)),
         %Draft{} = draft <- Repo.one(from d in own(actor), where: d.id == ^int) do
      {:ok, draft}
    else
      _ -> {:error, :not_found}
    end
  end
end
