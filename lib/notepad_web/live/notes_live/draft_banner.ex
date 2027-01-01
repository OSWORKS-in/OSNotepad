defmodule NotepadWeb.NotesLive.DraftBanner do
  @moduledoc """
  The line under the top bar that offers text that was not saved, after a
  crash or a refused save (`Notepad.Notes.Drafts`). With several drafts it
  shows one at a time, the newest first.
  """
  use NotepadWeb, :html

  alias Notepad.LocalTime
  alias Notepad.Notes.Content

  attr :drafts, :list, required: true
  attr :confirm, :boolean, required: true, doc: "ask once more before deleting"

  def draft_banner(assigns) do
    assigns = assign(assigns, draft: hd(assigns.drafts), count: length(assigns.drafts))

    ~H"""
    <div id="draft-banner" class="reg-banner draft-banner" role="status">
      <.icon name="hero-document-text" class="size-4" />
      <p class="min-w-0 flex-1 truncate">
        <%= if @confirm do %>
          <strong>Delete this text?</strong> It can't be brought back.
        <% else %>
          <strong>We found text that was not saved.</strong>
          <span id="draft-title">“{title(@draft)}”</span>, {LocalTime.short(@draft.updated_at)}
          <span class="draft-words">{words(@draft)}</span>
        <% end %>
      </p>
      <span :if={@count > 1} id="draft-count" class="draft-count">1 of {@count}</span>
      <%= if @confirm do %>
        <.button id="draft-keep" size="sm" variant="ghost" phx-click="cancel_delete_draft">
          Cancel
        </.button>
        <.button
          id="draft-delete-confirm"
          size="sm"
          variant="danger"
          phx-click="delete_draft"
          phx-value-id={@draft.id}
        >
          Delete
        </.button>
      <% else %>
        <.button
          id="draft-restore"
          size="sm"
          variant="primary"
          phx-click="restore_draft"
          phx-value-id={@draft.id}
          phx-disable-with="Restoring…"
        >
          Restore
        </.button>
        <.button id="draft-delete" size="sm" variant="ghost" phx-click="ask_delete_draft">
          Delete
        </.button>
      <% end %>
    </div>
    """
  end

  # Without a typed title it is called what its note is, or will be, called.
  defp title(%{title: "", note: %{title: title}}), do: title
  defp title(%{title: ""}), do: "Untitled note"
  defp title(%{title: title}), do: title

  defp words(draft) do
    draft.content |> Content.derive_body() |> String.slice(0, 120) |> String.replace(~r/\s+/, " ")
  end
end
