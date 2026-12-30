defmodule NotepadWeb.NotesReconnectTest do
  # After a lost connection the page names the editor it still shows. The
  # server must not draw it again: it may hold text that is not saved yet.
  use NotepadWeb.ConnCase

  import Phoenix.LiveViewTest
  alias Notepad.Notes
  alias Notepad.Notes.Content

  setup :signed_in_user

  setup %{user: user}, do: %{note: note_fixture(user, title: "Mine", body: "first")}

  defp reconnect(conn, path, key, note) do
    conn
    |> put_connect_params(%{"editor" => %{"key" => key, "note" => to_string(note)}})
    |> live(path)
  end

  test "a note made in this window keeps its editor, and it can save", ctx do
    %{conn: conn, user: user, note: note} = ctx
    {:ok, view, _html} = reconnect(conn, ~p"/notes/#{note.id}", "new", note.id)

    view
    |> element("#rt-new[data-note-id='#{note.id}']")
    |> render_hook("autosave", %{
      "key" => "new",
      "title" => "Mine",
      "content" => Content.from_text("typed while away")
    })

    assert {:ok, %{body: "typed while away"}} = Notes.get_note(user, note.id)
  end

  test "a new note that is not saved yet keeps its editor", %{conn: conn} do
    {:ok, view, _html} = reconnect(conn, ~p"/notes/new", "new-r3", "")
    assert has_element?(view, "#rt-new-r3")
  end

  test "the next new note still gets an editor of its own", %{conn: conn} do
    {:ok, view, _html} = reconnect(conn, ~p"/notes/new", "new-r3", "")

    view
    |> element("#rt-new-r3")
    |> render_hook("autosave", %{
      "key" => "new-r3",
      "title" => "A",
      "content" => Content.from_text("a")
    })

    render_patch(view, ~p"/notes/new")
    refute has_element?(view, "#rt-new-r3")
    assert has_element?(view, "[data-rt-root][data-key='new-r4']")
  end

  test "a restored version is drawn afresh, also after a reconnect", ctx do
    %{conn: conn, note: note} = ctx
    {:ok, view, _html} = reconnect(conn, ~p"/notes/#{note.id}", "#{note.id}-r1", note.id)
    assert has_element?(view, "#rt-#{note.id}-r1")

    render_hook(view, "load_theirs", %{})
    assert has_element?(view, "#rt-#{note.id}-r2")
  end

  test "an editor of another note, or a key that is not ours, is not kept", ctx do
    %{conn: conn, note: note} = ctx

    for {key, of} <- [
          {"new", note.id + 1},
          {"new", ""},
          {"x y", note.id},
          {"new\n", note.id},
          {"new-r", note.id},
          {"<b>", note.id},
          {"", note.id}
        ] do
      {:ok, view, _html} = reconnect(conn, ~p"/notes/#{note.id}", key, of)
      assert has_element?(view, "#rt-#{note.id}"), "kept #{inspect(key)}"
    end
  end

  test "odd values from the page are ignored", %{conn: conn, note: note} do
    for editor <- ["new", %{"key" => ["new"], "note" => "1"}, %{"key" => "new"}] do
      {:ok, view, _html} =
        conn |> put_connect_params(%{"editor" => editor}) |> live(~p"/notes/#{note.id}")

      assert has_element?(view, "#rt-#{note.id}")
    end
  end
end
