defmodule NotepadWeb.UpdatesLive do
  @moduledoc """
  Looks for a new version and installs it (`Notepad.Updates`), for Admins and users.

  The menu entry "Check for updates" opens this page with `?check=now`, which looks at
  once. The address then changes, so that loading the page again does not look again.
  """
  use NotepadWeb, :live_view

  alias Notepad.Updates

  @command "sudo osnotepad update"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_user={@current_user}
      reminder={@registration_reminder}
      verified={@recovery_verified}
      active={:updates}
      title="Updates"
    >
      <p class="page-intro">
        OSNotepad looks for a new version only when you press the button. Your notes, users
        and settings stay as they are.
      </p>

      <.card id="updates" icon="hero-arrow-path" title={"OSNotepad #{@running}"}>
        <:desc>The version on this computer</:desc>

        <div id="update-status" role="status" data-status={@update.status}>
          <p :if={@update.problem} id="update-problem" class="callout callout-warn mb-4">
            <.icon name="hero-exclamation-triangle" class="callout-icon" />
            <span>{problem_text(@update.problem)}</span>
          </p>

          <%= case @update.status do %>
            <% :idle -> %>
            <% :checking -> %>
              <p class="flex items-center gap-2 text-ink-2">
                <.icon name="hero-arrow-path" class="spin size-4" /> Looking for a new version…
              </p>
            <% :newest -> %>
              <p id="update-newest" class="callout callout-success">
                <.icon name="hero-check-circle" class="callout-icon" />
                <span>You have the newest version.</span>
              </p>
            <% :available -> %>
              <.new_version update={@update} />
              <p class="mt-4 text-ink-3">
                After the download, this computer asks for its administrator password. OSNotepad
                then saves your note, closes, and opens again as the new version after about a
                minute. You sign in again.
              </p>
            <% :downloading -> %>
              <.new_version update={@update} />
              <div
                id="update-progress"
                class="progress mt-4"
                role="progressbar"
                aria-label="Download"
                aria-valuemin="0"
                aria-valuemax="100"
                aria-valuenow={@update.percent}
              >
                <span style={"width: #{@update.percent}%"}></span>
              </div>
              <p class="mt-2 text-ink-3">
                <span class="tabular">{progress_text(@update)}</span>
                You can go on working in your notes.
              </p>
            <% :asking -> %>
              <p id="update-asking" class="callout callout-info">
                <.icon name="hero-key" class="callout-icon" />
                <span>
                  This computer now asks for its administrator password, in a window of its own.
                  It is not your OSNotepad password. If you don't know it, ask the person who looks
                  after this computer.
                </span>
              </p>
            <% :closing -> %>
              <p id="update-closing" class="flex items-center gap-2 text-ink-2">
                <.icon name="hero-arrow-path" class="spin size-4" />
                OSNotepad closes now, and opens again as OSNotepad {@update.version}.
              </p>
            <% :manual -> %>
              <div id="update-manual" class="callout callout-info">
                <.icon name="hero-command-line" class="callout-icon" />
                <div>
                  <p class="callout-title">An administrator has to finish this</p>
                  <p class="mt-1">
                    OSNotepad {@update.version} is downloaded, but this computer has no window that
                    asks for its administrator password. Type this in a terminal:
                  </p>
                  <p class="mt-2"><code class="font-mono select-all">{@command}</code></p>
                  <p class="mt-2">Then close OSNotepad and open it again.</p>
                </div>
              </div>
          <% end %>
        </div>

        <div :if={@update.status not in [:asking, :closing]} class="mt-5 flex flex-wrap gap-2">
          <.button
            :if={@update.status == :available}
            id="update-install"
            variant="primary"
            icon="hero-arrow-down-tray"
            phx-click="install"
          >
            Update now
          </.button>
          <.button :if={@update.status == :downloading} id="update-cancel" phx-click="cancel">
            Cancel
          </.button>
          <.button
            :if={@update.status in [:idle, :checking, :newest, :manual]}
            id="update-check"
            variant={if @update.status == :idle, do: "primary"}
            icon="hero-arrow-path"
            phx-click="check"
            disabled={@update.status == :checking}
          >
            Check for updates
          </.button>
        </div>
      </.card>
    </Layouts.app>
    """
  end

  attr :update, :map, required: true

  defp new_version(assigns) do
    ~H"""
    <h3 id="update-available" class="font-medium text-ink">
      OSNotepad {@update.version} is available
    </h3>
    <ul
      :if={@update.notes != []}
      id="update-notes"
      class="mt-2 list-disc space-y-1 pl-5 text-ink-2"
    >
      <li :for={note <- @update.notes}>{note}</li>
    </ul>
    """
  end

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Updates.subscribe()

    {:ok,
     assign(socket,
       page_title: "Updates",
       running: Updates.running_version(),
       command: @command,
       update: Updates.state()
     )}
  end

  @impl true
  def handle_params(%{"check" => _}, _uri, socket) do
    if connected?(socket) do
      Updates.check(socket.assigns.current_user)
      {:noreply, push_patch(socket, to: ~p"/updates", replace: true)}
    else
      {:noreply, socket}
    end
  end

  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl true
  def handle_event("check", _params, socket), do: ask(socket, &Updates.check/1)
  def handle_event("install", _params, socket), do: ask(socket, &Updates.install/1)
  def handle_event("cancel", _params, socket), do: ask(socket, &Updates.cancel/1)

  @impl true
  def handle_info({:updates, state}, socket), do: {:noreply, assign(socket, update: state)}

  # The answer comes as `{:updates, state}`.
  defp ask(socket, request) do
    request.(socket.assigns.current_user)
    {:noreply, socket}
  end

  defp progress_text(%{percent: 100}), do: "Checking the file and making a backup…"

  defp progress_text(%{percent: percent, size: size}),
    do: "#{percent} % of #{max(1, round(size / 1_000_000))} MB."

  defp problem_text(:offline), do: "No connection to the internet. Check it, and try again."

  defp problem_text(:service),
    do: "The place with the updates did not answer as it should. Try again later."

  defp problem_text(:not_set_up), do: "Updating is not set up in this copy of OSNotepad."
  defp problem_text(:no_file), do: "There is no new version for this kind of computer."

  defp problem_text(problem) when problem in [:invalid, :damaged],
    do:
      "The file did not pass the safety check, so it was not used. Nothing was changed. Try again later."

  defp problem_text(:disk),
    do: "The update could not be saved. Is this computer's disk full? Nothing was changed."

  defp problem_text(:backup),
    do:
      "Today's backup could not be made, so nothing was updated. Ask your Admin to make one first."

  defp problem_text(:refused),
    do: "This computer did not get its administrator password, so nothing was changed."

  defp problem_text(:open_elsewhere),
    do:
      "Another person also has OSNotepad open on this computer. Ask them to close it, and try again. Nothing was changed."

  defp problem_text(:cancelled), do: "OSNotepad stayed open, so nothing was changed."

  defp problem_text(:no_window),
    do: "Only the OSNotepad window can install an update. Nothing was changed."

  defp problem_text(_failed), do: "The update did not work. Nothing was changed. Try again later."
end
