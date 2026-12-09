defmodule AviaryWeb.NhlLive do
  @moduledoc """
  Tonight's NHL games, grouped by start time, each with its feeds. The
  games come from the schedule `Aviary.Nhl.Schedule` keeps on hand, so
  the page never waits on the stream site; picking a feed opens the
  player over the page.

  Two more views sit beside the games: the standings by division, and a
  page for each team. Both are fetched when first opened, off the page's
  own process, so a slow source never holds up the games.
  """
  use AviaryWeb, :live_view

  alias AviaryWeb.Components.NhlTables
  alias AviaryWeb.Components.VideoPlayer

  @views [{"games", "Games"}, {"standings", "Standings"}, {"teams", "Teams"}]

  def mount(_params, _session, socket) do
    if Aviary.Live.allowed?(socket.assigns.current_user) do
      {:ok,
       socket
       |> assign(
         page_title: Aviary.Live.label(),
         watching_game: nil,
         sports: Aviary.Live.sports?()
       )
       |> assign(view: "games", divisions: :loading, teams: :loading, team: nil)
       |> assign_games()}
    else
      {:ok,
       socket
       |> put_flash(:error, "#{Aviary.Live.label()} is not available for this account.")
       |> push_navigate(to: ~p"/home")}
    end
  end

  @only_with_the_nhl_schedule ["choose_view", "show_teams", "show_team"]

  def handle_event(event, _params, %{assigns: %{sports: false}} = socket)
      when event in @only_with_the_nhl_schedule,
      do: {:noreply, socket}

  def handle_event("choose_view", %{"view" => "standings"}, socket) do
    {:noreply,
     socket
     |> assign(view: "standings")
     |> start_async(:standings, &Aviary.Nhl.Standings.divisions/0)}
  end

  def handle_event("choose_view", %{"view" => "teams"}, socket) do
    {:noreply,
     socket
     |> assign(view: "teams")
     |> start_async(:teams, &Aviary.Nhl.Standings.teams/0)}
  end

  def handle_event("choose_view", _params, socket), do: {:noreply, assign(socket, view: "games")}

  def handle_event("show_teams", _params, socket), do: {:noreply, assign(socket, team: nil)}

  def handle_event("show_team", %{"team" => team_id}, socket) do
    {:noreply,
     socket
     |> assign(team: {:loading, team_id})
     |> start_async(:team, fn -> Aviary.Nhl.Team.fetch(team_id) end)}
  end

  def handle_event("watch_game", %{"game" => game_id, "feed" => feed_id}, socket) do
    watching_game =
      with %{feeds: feeds} = game <- Enum.find(socket.assigns.games, &(&1.id == game_id)),
           %{} = feed <- Enum.find(feeds, &(&1.id == feed_id)),
           {:ok, source} <- Aviary.Live.feed(game.id, feed.id) do
        playlist =
          case source do
            {:direct, url} ->
              url

            :through_aviary ->
              live_playlist_path(game.id, feed.id, socket.assigns.current_user.token)
          end

        %{
          id: "live-#{game.id}-#{feed.id}",
          resume_seconds: 0,
          title: "#{game.title} (#{feed.label})",
          src: playlist,
          native_src: playlist
        }
      else
        _ -> nil
      end

    {:noreply, assign(socket, :watching_game, watching_game)}
  end

  def handle_event("close_player", _, socket) do
    {:noreply, assign(socket, :watching_game, nil)}
  end

  def handle_event("page_visible", _, socket), do: {:noreply, assign_games(socket)}

  # The player hook reports progress and subtitle toggles for library
  # titles. A live game has neither to remember, so both are accepted and
  # ignored rather than crashing the page mid-game.
  def handle_event("report_progress", _, socket), do: {:noreply, socket}
  def handle_event("resync_position", _, socket), do: {:noreply, socket}
  def handle_event("subtitles_changed", _, socket), do: {:noreply, socket}

  def handle_async(:standings, {:ok, {:ok, divisions}}, socket),
    do: {:noreply, assign(socket, divisions: divisions)}

  def handle_async(:standings, _result, socket),
    do: {:noreply, assign(socket, divisions: :unavailable)}

  def handle_async(:teams, {:ok, {:ok, teams}}, socket),
    do: {:noreply, assign(socket, teams: teams)}

  def handle_async(:teams, _result, socket), do: {:noreply, assign(socket, teams: :unavailable)}

  def handle_async(:team, {:ok, {:ok, team}}, socket),
    do: {:noreply, assign(socket, team: {:shown, team})}

  def handle_async(:team, _result, socket), do: {:noreply, assign(socket, team: :unavailable)}

  defp assign_games(socket) do
    games = Aviary.Live.events()

    assign(socket, games: games, start_times: start_times(games))
  end

  defp start_times(games) do
    games
    |> Enum.group_by(&{&1.starts_at, &1.time})
    |> Enum.sort_by(fn {{starts_at, _time}, _games} -> starts_at end, &earlier_first/2)
    |> Enum.map(fn {{starts_at, time}, games} ->
      %{label: if(starts_at, do: clock(starts_at), else: time || "Time TBD"), games: games}
    end)
  end

  defp earlier_first(nil, _), do: false
  defp earlier_first(_, nil), do: true
  defp earlier_first(a, b), do: DateTime.compare(a, b) != :gt

  defp clock(starts_at) do
    {_date, {hour, minute, _second}} =
      starts_at
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()

    {clock_hour, half} = twelve_hour(hour)
    "#{clock_hour}:#{String.pad_leading(Integer.to_string(minute), 2, "0")} #{half}"
  end

  @noon 12

  defp twelve_hour(0), do: {12, "AM"}
  defp twelve_hour(@noon), do: {12, "PM"}
  defp twelve_hour(hour) when hour < @noon, do: {hour, "AM"}
  defp twelve_hour(hour), do: {hour - @noon, "PM"}

  defp live_playlist_path(game_id, feed_id, token) do
    "/api/v1/nhl/games/#{game_id}/feeds/#{feed_id}/playlist.m3u8?" <>
      URI.encode_query(token: token)
  end

  defp views, do: @views

  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      current_section="nhl"
      current_user={@current_user}
      nav_visibility={@nav_visibility}
    >
      <div :if={@sports} class="flex gap-6 pt-2 mb-8">
        <button
          :for={{view, label} <- views()}
          type="button"
          phx-click="choose_view"
          phx-value-view={view}
          aria-pressed={@view == view}
          class={[
            "font-display text-xl cursor-pointer hover:text-oxblood focus-visible:outline-2 focus-visible:outline-oxblood",
            @view == view && "text-oxblood",
            @view != view && "text-muted"
          ]}
        >
          {label}
        </button>
      </div>

      <NhlTables.standings :if={@view == "standings"} divisions={@divisions} />

      <NhlTables.teams :if={@view == "teams"} teams={@teams} team={@team} />

      <div :if={@view == "games"} id="nhl" phx-hook="RefreshWhenVisible" class="space-y-12">
        <p :if={@games == []} class="font-sans text-muted">Nothing on today.</p>

        <section :for={start_time <- @start_times}>
          <h2 class="font-sans text-[0.78rem] tracking-[0.18em] uppercase text-muted mb-4">
            {start_time.label}
          </h2>
          <ul class="border-t border-rule">
            <li
              :for={game <- start_time.games}
              class="grid grid-cols-[1fr_auto] items-baseline gap-4 py-3 px-2 border-b border-rule"
            >
              <span
                class="font-display text-ink text-lg leading-tight truncate"
                style="font-variation-settings: 'opsz' 14;"
              >
                {game.title}
              </span>
              <span class="flex gap-3 font-sans uppercase tracking-[0.18em] text-[0.7rem] whitespace-nowrap">
                <button
                  :for={feed <- game.feeds}
                  type="button"
                  phx-click="watch_game"
                  phx-value-game={game.id}
                  phx-value-feed={feed.id}
                  class="text-oxblood hover:underline cursor-pointer"
                >
                  {feed.label}
                </button>
                <span :if={game.feeds == []} class="text-muted">No feeds yet</span>
              </span>
            </li>
          </ul>
        </section>
      </div>

      <VideoPlayer.overlay
        :if={@watching_game}
        item={@watching_game}
        src={@watching_game.src}
        native_src={@watching_game.native_src}
        referrer_policy="no-referrer"
        current_user={@current_user}
        title={@watching_game.title}
      />
    </Layouts.app>
    """
  end
end
