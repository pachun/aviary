defmodule AviaryWeb.LandingLive do
  @moduledoc """
  Sends the bare root URL to the user's first visible section. Empty
  library? Lands on /discover. Has content for Home? Goes there.
  Otherwise /library.

  Working out which sections are visible takes several seconds for
  someone who has been away, so it happens after an empty page has
  already been sent. Sign-in redirects here; answering at once is what
  takes the sign-in form off the screen the moment it succeeds.
  """
  use AviaryWeb, :live_view

  alias Aviary.Nav

  @path_that_is_always_visible "/discover"

  def mount(_params, _session, socket) do
    {:ok, find_landing_path_once_connected(socket), layout: false}
  end

  def handle_async(:landing_path, {:ok, landing_path}, socket) do
    {:noreply, redirect(socket, to: landing_path)}
  end

  def handle_async(:landing_path, {:exit, _reason}, socket) do
    {:noreply, redirect(socket, to: @path_that_is_always_visible)}
  end

  def render(assigns) do
    ~H"""
    <div class="bg-paper min-h-dvh"></div>
    """
  end

  defp find_landing_path_once_connected(socket) do
    if connected?(socket) do
      user = socket.assigns.current_user

      start_async(socket, :landing_path, fn ->
        report_a_failed_lookup_instead_of_dying_with_it()
        user |> Nav.visibility() |> Nav.landing_path()
      end)
    else
      socket
    end
  end

  defp report_a_failed_lookup_instead_of_dying_with_it do
    Process.flag(:trap_exit, true)
  end
end
