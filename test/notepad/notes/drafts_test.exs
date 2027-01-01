defmodule Notepad.Notes.DraftsTest do
  use Notepad.DataCase

  alias Notepad.Audit.Entry
  alias Notepad.{Backup, Notes}
  alias Notepad.Notes.{Content, Draft, Drafts, Note}

  # The smallest file the app takes for a PNG.
  @png <<0x89, "PNG\r\n", 0x1A, "\n", "rest">>

  setup do
    user = user_fixture()
    %{user: user, note: note_fixture(user, title: "Mine", body: "first"), key: Drafts.new_key()}
  end

  defp text(text, title \\ ""), do: %{"title" => title, "content" => Content.from_text(text)}

  defp keep(user, note, attrs, key \\ Drafts.new_key()) do
    {:ok, _} = Drafts.save(user, key, note, attrs)
    Enum.find(Drafts.list(user), &(&1.key == key))
  end

  defp log_count, do: Repo.aggregate(Entry, :count)

  test "an editor has one draft, which its next text replaces", ctx do
    %{user: user, note: note, key: key} = ctx
    keep(user, note, text("one"), key)
    keep(user, note, text("two", "New title"), key)
    keep(user, %Note{}, text("another editor"))

    assert [_, _] = Drafts.list(user)

    assert [%{title: "New title", note_id: id, lock_version: 1} = draft] =
             Enum.filter(Drafts.list(user), &(&1.key == key))

    assert id == note.id
    assert Content.derive_body(draft.content) == "two"
    assert [%{note_id: nil}] = Drafts.list(user, key)
  end

  test "only the writer sees, restores and deletes a draft", %{user: user, note: note, key: key} do
    draft = keep(user, note, text("secret"), key)

    for other <- [user_fixture(), admin_fixture()] do
      assert Drafts.list(other) == []
      assert Drafts.restore(other, draft.id) == {:error, :not_found}
      Drafts.delete(other, draft.id)
      Drafts.delete_key(other, key)
      # The same key is another row for another user.
      keep(other, %Note{}, text("theirs"), key)
    end

    assert [%{id: id}] = Drafts.list(user)
    assert id == draft.id
  end

  test "a draft is not in the list of notes, the search or the activity log", ctx do
    before = log_count()
    keep(ctx.user, ctx.note, text("zebra", "zebra"))

    assert {:ok, %{entries: []}} = Notes.list_notes(ctx.user, %{"q" => "zebra"})
    assert log_count() == before
  end

  test "goes back into its own note when nobody changed it", %{user: user, note: note} do
    draft = keep(user, note, text("first and more"))
    assert {:ok, :same, %{id: id}} = Drafts.restore(user, draft.id)
    assert id == note.id

    # The empty title kept the note's own.
    assert {:ok, %{title: "Mine", body: "first and more"}} = Notes.get_note(user, note.id)
    assert Drafts.list(user) == []
    assert Drafts.restore(user, draft.id) == {:error, :not_found}
  end

  test "becomes a new note when the note was changed since", %{user: user, note: note} do
    draft = keep(user, note, text("my text", "Mine"))
    {:ok, _} = Notes.autosave(admin_fixture(), note.id, text("their text", "Mine"), 1)

    assert {:ok, :new, new} = Drafts.restore(user, draft.id)
    assert new.id != note.id
    assert new.owner_id == user.id
    assert {:ok, %{title: "Mine", body: "my text"}} = Notes.get_note(user, new.id)
    assert {:ok, %{body: "their text"}} = Notes.get_note(user, note.id)
  end

  test "its pictures are copied into the new note", %{user: user, note: note} do
    {:ok, asset} = Notes.add_asset(user, note.id, %{filename: "a.png", data: @png})
    image = %{"type" => "image", "attrs" => %{"src" => "/notes/#{note.id}/assets/#{asset.id}"}}
    content = %{"type" => "doc", "content" => [image]}
    draft = keep(user, note, %{"title" => "Mine", "content" => content})
    {:ok, _} = Notes.autosave(admin_fixture(), note.id, text("their text", "Mine"), 1)

    assert {:ok, :new, new} = Drafts.restore(user, draft.id)
    assert {:ok, [copy]} = Notes.list_assets(user, new.id)
    assert copy.id != asset.id

    assert %{"content" => [%{"type" => "image", "attrs" => %{"src" => src}} | _]} = new.content
    assert src == "/notes/#{new.id}/assets/#{copy.id}"
  end

  test "a new note's draft becomes that note, called Untitled note without a title", ctx do
    draft = keep(ctx.user, %Note{}, text("only text"))

    assert {:ok, :new, %{title: "Untitled note", body: "only text"}} =
             Drafts.restore(ctx.user, draft.id)
  end

  test "text in a note someone else deleted is kept, without its pictures", ctx do
    %{user: user, note: note, key: key} = ctx
    {:ok, asset} = Notes.add_asset(user, note.id, %{filename: "a.png", data: @png})
    image = %{"type" => "image", "attrs" => %{"src" => "/notes/#{note.id}/assets/#{asset.id}"}}
    content = update_in(Content.from_text("words")["content"], &(&1 ++ [image]))
    keep(user, note, %{"title" => "", "content" => content}, key)
    {:ok, _} = Notes.delete_note(admin_fixture(), note.id)

    assert [%{note_id: nil, id: id}] = Drafts.list(user)
    # The editor was still open and sends once more.
    keep(user, note, %{"title" => "", "content" => content}, key)
    assert [%{note_id: nil, id: ^id}] = Drafts.list(user)

    assert {:ok, :new, %{body: body, content: saved}} = Drafts.restore(user, id)
    assert String.trim(body) == "words"
    refute inspect(saved) =~ "image"
  end

  test "deleting your own note deletes what you typed in it", %{user: user, note: note} do
    keep(user, note, text("gone with it"))
    keep(user, %Note{}, text("not part of it"))
    {:ok, _} = Notes.delete_note(user, note.id)
    assert [%{note_id: nil}] = Drafts.list(user)
  end

  test "text too long for a note is given back unsaved, and its draft stays", ctx do
    %{user: user, note: note} = ctx
    long = String.duplicate("a", Note.body_max() + 1)

    own = keep(user, note, text(long))
    assert {:unsaved, %{id: id}, %{content: content}} = Drafts.restore(user, own.id)
    assert id == note.id
    assert Content.derive_body(content) == long

    new = keep(user, %Note{}, text(long))
    assert {:unsaved, %Note{id: nil}, _} = Drafts.restore(user, new.id)
    assert [_, _] = Drafts.list(user)
  end

  test "what no note could ever hold is refused with a reason", %{user: user, key: key} do
    huge = text(String.duplicate("a", Content.max_bytes()))
    assert {:error, "The note is too long" <> _} = Drafts.save(user, key, %Note{}, huge)
    assert {:error, _} = Drafts.save(user, key, %Note{}, %{"content" => "no document"})
    assert Drafts.list(user) == []

    keep(user, %Note{}, text("x", String.duplicate("t", 250) <> "\0"), key)
    assert [%{title: title}] = Drafts.list(user)
    assert String.length(title) == 200
  end

  test "are deleted after 30 days", %{user: user, note: note} do
    keep(user, note, text("old"))
    now = DateTime.utc_now()
    Drafts.delete_old(DateTime.add(now, 29, :day))
    assert [_] = Drafts.list(user)
    Drafts.delete_old(DateTime.add(now, 31, :day))
    assert Drafts.list(user) == []
  end

  test "are not in a backup, and a restore deletes them" do
    admin = admin_fixture()
    keep(admin, %Note{}, text("only a draft 4711"))
    dir = tmp_folder("drafts")

    {:ok, %{path: path}} = Backup.create(admin, dir)
    refute path |> File.read!() |> :zlib.gunzip() =~ "4711"

    {:ok, _} = Backup.restore(admin, path, dir)
    assert Repo.aggregate(Draft, :count) == 0
  end

  test "keys are checked, as they come back from the browser" do
    assert Drafts.key?(Drafts.new_key())
    for bad <- [nil, "", "short", Drafts.new_key() <> "\n", %{}], do: refute(Drafts.key?(bad))
  end
end
