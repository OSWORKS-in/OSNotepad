defmodule NotepadWeb.NotesDraftsTest do
  # Text that was typed and not saved: kept as a draft, offered again, restored.
  use NotepadWeb.ConnCase

  import Phoenix.LiveViewTest
  alias Notepad.Notes
  alias Notepad.Notes.{Content, Draft, Drafts, Note}

  setup :signed_in_user

  setup %{user: user}, do: %{note: note_fixture(user, title: "Mine", body: "first")}

  defp send_text(view, event, key, text, title \\ "Mine") do
    view
    |> element("[data-rt-root][data-key='#{key}']")
    |> render_hook(event, %{
      "key" => key,
      "title" => title,
      "content" => Content.from_text(text)
    })
  end

  defp left_behind(user, note, text) do
    {:ok, draft} =
      Drafts.save(user, Drafts.new_key(), note, %{
        "title" => "",
        "content" => Content.from_text(text)
      })

    draft
  end

  defp drafts, do: Notepad.Repo.all(Draft)

  test "typed text is kept until it is saved, and is not offered meanwhile", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/notes/#{ctx.note.id}")
    key = to_string(ctx.note.id)

    send_text(view, "draft", key, "first and")
    assert_reply(view, %{status: "kept"})
    assert [%{note_id: note_id}] = drafts()
    assert note_id == ctx.note.id
    refute has_element?(view, "#draft-banner")

    send_text(view, "autosave", key, "first and more")
    assert_reply(view, %{status: "saved"})
    assert drafts() == []
  end

  test "a new note's draft goes when the note is made", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/notes/new")
    send_text(view, "draft", "new", "text")
    assert [%{note_id: nil}] = drafts()
    send_text(view, "autosave", "new", "text")
    assert drafts() == []
  end

  test "taking the text back deletes the draft", %{conn: conn, note: note} do
    {:ok, view, _html} = live(conn, ~p"/notes/#{note.id}")
    send_text(view, "draft", to_string(note.id), "x")
    render_hook(view, "discard_draft", %{"key" => "another"})
    assert [_] = drafts()
    render_hook(view, "discard_draft", %{"key" => to_string(note.id)})
    assert drafts() == []
  end

  test "an editor that was replaced keeps nothing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    render_hook(view, "draft", %{"key" => "new", "title" => "a", "content" => nil})
    assert_reply(view, %{status: "stale"})
    assert drafts() == []
  end

  test "a save refused by someone else's change is kept; loading theirs drops it", ctx do
    %{conn: conn, note: note} = ctx
    {:ok, view, _html} = live(conn, ~p"/notes/#{note.id}")

    {:ok, _} =
      Notes.autosave(admin_fixture(), note.id, %{"content" => Content.from_text("theirs")}, 1)

    send_text(view, "autosave", to_string(note.id), "mine")
    assert_reply(view, %{status: "conflict"})
    assert [%{lock_version: 1, content: content}] = drafts()
    assert Content.derive_body(content) == "mine"

    view |> element("#load-theirs") |> render_click()
    assert drafts() == []
  end

  test "text in a note deleted meanwhile is offered at once", %{conn: conn, note: note} do
    {:ok, view, _html} = live(conn, ~p"/notes/#{note.id}")
    {:ok, _} = Notes.delete_note(admin_fixture(), note.id)
    send_text(view, "autosave", to_string(note.id), "still here")
    assert has_element?(view, "#draft-banner .draft-words", "still here")
  end

  test "text refused as too long is kept", %{conn: conn, note: note} do
    {:ok, view, _html} = live(conn, ~p"/notes/#{note.id}")
    long = String.duplicate("a", Note.body_max() + 1)
    send_text(view, "autosave", to_string(note.id), long)
    assert_reply(view, %{status: "invalid"})
    assert [_] = drafts()
  end

  test "after a crash the draft is offered, and goes back into its note", ctx do
    %{conn: conn, user: user, note: note} = ctx
    left_behind(user, note, "first and lost")

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#draft-title", "Mine")
    assert has_element?(view, "#draft-banner .draft-words", "first and lost")
    refute has_element?(view, "#draft-count")

    view |> element("#draft-restore") |> render_click()
    assert_patch(view, ~p"/notes/#{note.id}")
    assert has_element?(view, "[data-rt-content]", "first and lost")
    refute has_element?(view, "[data-rt-root][data-unsaved]")
    refute has_element?(view, "#draft-banner")
    assert {:ok, %{body: "first and lost"}} = Notes.get_note(user, note.id)
  end

  test "restoring into the note that is open draws it again, and it can save", ctx do
    %{conn: conn, user: user, note: note} = ctx
    left_behind(user, note, "first and lost")
    {:ok, view, _html} = live(conn, ~p"/notes/#{note.id}")
    view |> element("#draft-restore") |> render_click()

    key = "#{note.id}-r1"
    assert has_element?(view, "#rt-content-#{key}", "first and lost")
    send_text(view, "autosave", key, "and on")
    assert_reply(view, %{status: "saved"})
  end

  test "text for a changed note becomes a new note", %{conn: conn, user: user, note: note} do
    left_behind(user, note, "my text")

    {:ok, _} =
      Notes.autosave(admin_fixture(), note.id, %{"content" => Content.from_text("theirs")}, 1)

    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#draft-restore") |> render_click()
    assert has_element?(view, "#flash-info", "new note")
    assert has_element?(view, "[data-rt-content]", "my text")
    assert {:ok, %{body: "theirs"}} = Notes.get_note(user, note.id)
  end

  test "text too long to save opens unsaved, with the same draft", %{conn: conn, user: user} do
    draft = left_behind(user, %Note{}, String.duplicate("a", Note.body_max() + 1))
    {:ok, view, _html} = live(conn, ~p"/")
    view |> element("#draft-restore") |> render_click()
    assert_patch(view, ~p"/notes/new")

    root = "[data-rt-root][data-unsaved][data-draft-key='#{draft.key}']"
    assert has_element?(view, root)
    refute has_element?(view, "#draft-banner")

    send_text(view, "autosave", "new-r1", "shortened")
    assert_reply(view, %{status: "saved"})
    assert drafts() == []
  end

  test "deleting asks first, and the next draft is then offered", ctx do
    %{conn: conn, user: user, note: note} = ctx
    left_behind(user, note, "older")
    left_behind(user, %Note{}, "newer")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#draft-count", "1 of 2")
    assert has_element?(view, "#draft-title", "Untitled note")

    view |> element("#draft-delete") |> render_click()
    view |> element("#draft-keep") |> render_click()
    view |> element("#draft-delete") |> render_click()
    assert [_, _] = drafts()
    view |> element("#draft-delete-confirm") |> render_click()

    assert has_element?(view, "#draft-banner .draft-words", "older")
    refute has_element?(view, "#draft-delete-confirm")
    assert [%{note_id: note_id}] = drafts()
    assert note_id == note.id
  end

  test "someone else's draft can't be restored or deleted", %{conn: conn, note: note} do
    draft = left_behind(admin_fixture(), note, "private")
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#draft-banner")
    render_hook(view, "restore_draft", %{"id" => to_string(draft.id)})
    render_hook(view, "delete_draft", %{"id" => to_string(draft.id)})
    assert [_] = drafts()
  end

  test "after a lost connection the open editor goes on with its own draft", ctx do
    %{conn: conn, user: user, note: note} = ctx
    draft = left_behind(user, note, "typing")
    editor = %{"key" => "#{note.id}-r2", "note" => to_string(note.id), "draft" => draft.key}

    {:ok, view, _html} =
      conn |> put_connect_params(%{"editor" => editor}) |> live(~p"/notes/#{note.id}")

    refute has_element?(view, "#draft-banner")
    send_text(view, "autosave", "#{note.id}-r2", "typing on")
    assert drafts() == []
  end
end
