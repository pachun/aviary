defmodule Aviary.Catalog do
  @moduledoc """
  The catalog read model — list_shows/1, list_movies/1, and
  get_movie/2 are the only things the UI talks to. Every function takes
  the current user's auth context (an `%{id, token, ...}` map from
  Aviary.Auth) so reads are scoped to that user — UserData (resume
  position, played state) is per-user.
  """

  def list_shows(auth) do
    library_tmdb_ids =
      MapSet.new(Aviary.Library.list_tmdb_ids(auth.id))

    Aviary.Jellyfin.list_shows(auth)
    |> Enum.map(&to_show/1)
    |> Enum.filter(fn s ->
      # Filter out shows the user has removed from their library. We
      # gate on library_entries here so the Library page actually
      # reflects each user's per-household-member curation, not the
      # server-wide Jellyfin catalog. A show needs both a TMDB id
      # (so it can have an entry) AND that entry to pass.
      s.tmdb_id && MapSet.member?(library_tmdb_ids, to_string(s.tmdb_id))
    end)
    |> Enum.sort_by(&sort_key/1)
  end

  def list_movies(auth) do
    library_tmdb_ids =
      MapSet.new(Aviary.Library.list_tmdb_ids(auth.id))

    Aviary.Jellyfin.list_movies(auth)
    |> Enum.map(&to_movie/1)
    |> Enum.filter(fn m ->
      # Same library_entries gate as list_shows. The Library page
      # shows each household member's curated set, not the
      # server-wide Jellyfin catalog. A movie needs a TMDB id AND a
      # library entry from this user to pass.
      m.tmdb_id && MapSet.member?(library_tmdb_ids, to_string(m.tmdb_id))
    end)
    |> Enum.sort_by(&sort_key/1)
  end

  @doc """
  Fetch a single movie. Same id-shape dispatch as `get_show/2`:
  Jellyfin GUID → library detail (full progress + Play affordance);
  anything else is treated as a TMDB id and loaded via Jellyseerr
  (read-only Discover-style detail). Both branches return the SAME
  shape so `MoviesDetailLive` doesn't need to branch on the source
  beyond the `:source` gate on the action button.
  """
  def get_movie(id, auth) do
    case resolve_movie(id, auth) do
      {:library, jellyfin_id} -> get_library_movie(jellyfin_id, auth)
      {:discover, tmdb_id} -> get_discover_movie(tmdb_id)
    end
  end

  defp resolve_movie(id, auth) do
    cond do
      jellyfin_id?(id) -> {:library, id}
      jellyfin_id = jellyfin_movie_id(id, auth) -> {:library, jellyfin_id}
      true -> {:discover, id}
    end
  end

  @doc "The Jellyfin id of the movie with this TMDB id, or nil when Jellyfin doesn't list it."
  def jellyfin_movie_id(tmdb_id, auth) do
    Aviary.Jellyfin.list_movies(auth)
    |> Enum.find(&(get_in(&1, ["ProviderIds", "Tmdb"]) == tmdb_id))
    |> case do
      %{"Id" => id} -> id
      _ -> nil
    end
  end

  defp get_library_movie(id, auth) do
    case Aviary.Jellyfin.get_item(id, auth) do
      {:ok, item} ->
        movie =
          item
          |> to_movie_detail()
          |> Map.put(:source, :library)
          |> Map.put(:tmdb_id, tmdb_id(item))
          |> Map.put(:poster_url, "/image/#{item["Id"]}")
          |> Map.put(
            :rating,
            Aviary.RottenTomatoes.fetch(
              item["Name"],
              :movie,
              item["ProductionYear"],
              imdb_id(item)
            )
          )

        {:ok, movie}

      :error ->
        :error
    end
  end

  # Build a movie shape from Jellyseerr for movies not in the library
  # yet — Search hits this. Same fields as get_library_movie returns
  # so MoviesDetailLive renders one layout for both. resume_seconds
  # is always nil (nothing to resume from); Play is gated on :source
  # at the template layer.
  defp get_discover_movie(tmdb_id) do
    with {:ok, body} <- Aviary.Jellyseerr.get_movie(tmdb_id) do
      movie = %{
        id: to_string(tmdb_id),
        source: :discover,
        tmdb_id: to_string(tmdb_id),
        title: body["title"],
        year: tmdb_movie_year(body["releaseDate"]),
        runtime_minutes: body["runtime"],
        official_rating: us_age_rating(body),
        genre: tmdb_first_genre(body),
        synopsis: body["overview"],
        trailer_url: tmdb_trailer_url(body),
        resume_seconds: nil,
        poster_url: tmdb_poster_url(body["posterPath"]),
        rating:
          Aviary.RottenTomatoes.fetch(
            body["title"],
            :movie,
            tmdb_movie_year(body["releaseDate"]),
            jellyseerr_imdb(body)
          )
      }

      {:ok, movie}
    else
      _ -> :error
    end
  end

  defp tmdb_movie_year(date_str) when is_binary(date_str) and date_str != "" do
    date_str |> String.slice(0, 4) |> String.to_integer()
  end

  defp tmdb_movie_year(_), do: nil

  @doc """
  Fetch a single show with episodes, next-up, and RT scores.

  Dispatches on id format: Jellyfin GUIDs (32 hex chars) load from the
  user's library — full functionality, episode list, progress tracking.
  Anything else is treated as a TMDB id and loaded from Jellyseerr —
  read-only metadata for a show not yet in the library. Both branches
  return the SAME shape so `ShowsDetailLive` doesn't need to branch
  on the source; the only flag the template checks is `:source`,
  which gates the episode list + button behavior.
  """
  def get_show(id, auth) do
    # Resolve TMDB ids to Jellyfin ids when the show is already in
    # the user's library — without this, a show downloaded via the
    # Discover-tab Watch flow would render forever as a discover
    # show, with every episode wearing a `tmdb-` id and every click
    # re-routing to Sonarr instead of playing the downloaded files.
    case resolve(id, auth) do
      {:library, jellyfin_id} -> get_library_show(jellyfin_id, auth)
      {:discover, tmdb_id} -> get_discover_show(tmdb_id)
    end
  end

  defp resolve(id, auth) do
    cond do
      jellyfin_id?(id) ->
        {:library, id}

      jellyfin_id = jellyfin_series_id(id, auth) ->
        {:library, jellyfin_id}

      true ->
        {:discover, id}
    end
  end

  @doc "The Jellyfin series id for a TMDB id, or nil when Jellyfin doesn't list the series yet."
  def jellyfin_series_id(tmdb_id, auth) do
    Aviary.Jellyfin.list_shows(auth)
    |> Enum.find(&(get_in(&1, ["ProviderIds", "Tmdb"]) == tmdb_id))
    |> case do
      %{"Id" => id} -> id
      _ -> nil
    end
  end

  defp jellyfin_id?(id) when is_binary(id), do: String.match?(id, ~r/^[a-f0-9]{32}$/i)
  defp jellyfin_id?(_), do: false

  defp get_library_show(id, auth) do
    case Aviary.Jellyfin.get_item(id, auth) do
      {:ok, item} ->
        case Aviary.Jellyfin.list_episodes(id, auth) do
          [] -> get_show_while_jellyfin_indexes(item, auth)
          episodes -> {:ok, library_show(item, episodes, auth)}
        end

      :error ->
        :error
    end
  end

  # For the first ~20s after a new series lands, Jellyfin's automatic
  # series grouping re-keys the series once TVDB metadata arrives, and
  # `/Shows/{id}/Episodes` + `/Shows/NextUp` return nothing until the
  # episodes are re-saved under the new key. Rendering that as a library
  # show made perch declare the user "caught up" on a show with zero
  # episodes; serve the discover shape instead so clients keep showing
  # download status until the episodes are really queryable.
  defp get_show_while_jellyfin_indexes(item, auth) do
    with tmdb when is_binary(tmdb) <- tmdb_id(item),
         {:ok, show} <- get_discover_show(tmdb) do
      {:ok, show}
    else
      _ -> {:ok, library_show(item, [], auth)}
    end
  end

  defp library_show(item, episodes, auth) do
    id = item["Id"]
    jellyfin_by_season = group_episodes(episodes)

    # Augment with TMDB-known episodes the library doesn't yet have
    # (future air dates, unfetched gaps). Without this the episode
    # list ended abruptly at the last downloaded episode and the
    # user couldn't see what was coming. After augment, library
    # shows render the same full timeline as discover shows; the
    # only difference is which entries carry Jellyfin ids vs.
    # `tmdb-` ids — and that's the same routing the action chips
    # already understand.
    episodes_by_season = augment_with_tmdb(jellyfin_by_season, tmdb_id(item))

    # Prefer the in-progress episode (one with a saved resume
    # position) over Jellyfin's NextUp response. NextUp's logic
    # can disagree with what the home page surfaces when there
    # are mid-watch episodes in earlier seasons — the user
    # expects "Continue Watching" on the detail page to point at
    # the same episode the home marquee does.
    next_up =
      first_in_progress(episodes_by_season) ||
        case Aviary.Jellyfin.next_up(id, auth) do
          {:ok, ep} -> to_episode(ep)
          :none -> nil
        end

    # Derive the next-episode schedule from episodes_by_season we
    # just assembled. TMDB's nextEpisodeToAir convenience pointer
    # lags its own per-episode airDate data by hours after each
    # drop — long enough that the calendar would surface an
    # episode the user already has in their library. The local
    # derivation is authoritative: skip anything already
    # downloaded, take the first remaining unaired or today-airing
    # episode.
    schedule = derive_schedule(episodes_by_season, Aviary.LocalTime.today())

    item
    |> to_show_detail()
    |> Map.put(:source, :library)
    |> Map.put(:tmdb_id, tmdb_id(item))
    |> Map.put(:poster_url, "/image/#{item["Id"]}")
    |> Map.put(:episodes_by_season, episodes_by_season)
    |> Map.put(:next_up, next_up)
    |> Map.put(
      :season_count,
      episodes_by_season |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> length()
    )
    |> Map.put(
      :rating,
      Aviary.RottenTomatoes.fetch(item["Name"], :tv, nil, imdb_id(item))
    )
    |> Map.put(:schedule, schedule)
  end

  @doc """
  The one "what should I watch next for this series" calculation — the
  SAME `first_in_progress` derivation the detail page's next-up uses:
  the most recently played episode, advanced past when it's basically
  done, otherwise the in-progress episode it happens to be. Returns the
  target episode map, or nil when there's nothing to continue (caught
  up / no activity).

  Home's Continue Watching calls this per series so its answer can
  never disagree with the detail page. There is no separate "resume"
  source ranked against "next up" — resume is simply the case where the
  one target episode carries a saved position.
  """
  def continue_target(series_id, auth) do
    episodes_by_season =
      series_id
      |> Aviary.Jellyfin.list_episodes(auth)
      |> group_episodes()

    case first_in_progress(episodes_by_season) do
      %{caught_up: true} -> nil
      nil -> jellyfin_next_up_episode(series_id, auth)
      episode -> episode
    end
  end

  defp jellyfin_next_up_episode(series_id, auth) do
    case Aviary.Jellyfin.next_up(series_id, auth) do
      {:ok, episode} -> to_episode(episode)
      _ -> nil
    end
  end

  # Build the same show shape from a Jellyseerr TMDB lookup — for shows
  # surfaced via Discover that aren't in the user's library yet. Fields
  # that don't apply (episodes_by_season, next_up, trailer_url) come
  # through as empty defaults so the template's existing rendering
  # logic keeps working without per-source branching beyond the
  # `:source` gate on episode list + button.
  defp get_discover_show(tmdb_id) do
    with {:ok, body} <- Aviary.Jellyseerr.get_tv(tmdb_id) do
      # Excludes season 0 (specials/extras). Show users full episodes
      # only — specials are noise on the detail page.
      seasons = (body["seasons"] || []) |> Enum.filter(&((&1["seasonNumber"] || 0) > 0))
      episodes_by_season = fetch_discover_episodes(tmdb_id, seasons)

      show = %{
        id: to_string(tmdb_id),
        tmdb_id: to_string(tmdb_id),
        source: :discover,
        title: body["name"],
        year: tmdb_year_range(body),
        status: body["status"],
        official_rating: nil,
        genre: tmdb_first_genre(body),
        synopsis: body["overview"],
        trailer_url: tmdb_trailer_url(body),
        episodes_by_season: episodes_by_season,
        # First entry of TMDB's episodeRunTime array (an int-list of
        # average per-episode runtimes). Library shows get runtime_minutes
        # from Jellyfin; this is the discover-side equivalent. Required
        # so detail-page templates accessing show.runtime_minutes don't
        # crash with KeyError (was: missing entirely, see WatchProgress
        # estimate).
        runtime_minutes: tmdb_show_runtime(body),
        next_up: nil,
        season_count: length(seasons),
        rating: Aviary.RottenTomatoes.fetch(body["name"], :tv, nil, jellyseerr_imdb(body)),
        schedule: derive_schedule(episodes_by_season, Aviary.LocalTime.today()),
        poster_url: tmdb_poster_url(body["posterPath"])
      }

      {:ok, show}
    else
      _ -> :error
    end
  end

  defp augment_with_tmdb(jellyfin_by_season, nil), do: jellyfin_by_season

  defp augment_with_tmdb(jellyfin_by_season, tmdb_id) do
    have =
      MapSet.new(
        Enum.flat_map(jellyfin_by_season, fn {_, eps} ->
          Enum.map(eps, fn ep -> {ep.season, ep.episode} end)
        end)
      )

    case Aviary.Jellyseerr.get_tv(tmdb_id) do
      {:ok, body} ->
        seasons = (body["seasons"] || []) |> Enum.filter(&((&1["seasonNumber"] || 0) > 0))

        missing =
          tmdb_id
          |> fetch_discover_episodes(seasons)
          |> Enum.flat_map(fn {_season, eps} -> eps end)
          |> Enum.reject(fn ep -> MapSet.member?(have, {ep.season, ep.episode}) end)

        merge_episode_lists(jellyfin_by_season, missing)

      _ ->
        jellyfin_by_season
    end
  end

  defp merge_episode_lists(jellyfin_by_season, additional) do
    (Enum.flat_map(jellyfin_by_season, fn {_, eps} -> eps end) ++ additional)
    |> Enum.group_by(& &1.season)
    |> Enum.sort_by(fn {s, _} -> s end)
    |> Enum.map(fn {s, eps} -> {s, Enum.sort_by(eps, &(&1.episode || 0))} end)
  end

  # Fetches all seasons in parallel and builds the same shape library
  # shows use for episodes_by_season — so the template renders both
  # sources through one path.
  defp fetch_discover_episodes(tmdb_id, seasons) do
    today = Aviary.LocalTime.today()

    seasons
    |> Task.async_stream(
      fn s ->
        {s["seasonNumber"], Aviary.Jellyseerr.get_tv_season(tmdb_id, s["seasonNumber"])}
      end,
      max_concurrency: 8,
      timeout: 10_000,
      on_timeout: :kill_task
    )
    |> Enum.map(fn
      {:ok, {season_num, {:ok, season_data}}} ->
        episodes =
          (season_data["episodes"] || [])
          |> Enum.map(&tmdb_to_episode(&1, today))
          |> Enum.sort_by(&(&1.episode || 0))

        {season_num, episodes}

      _ ->
        nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(fn {n, _} -> n end)
  end

  # Walks episodes_by_season for the next still-to-come episode the
  # library doesn't already have. tmdb-prefixed ids are the "not in
  # Jellyfin yet" sentinel — anything with a real Jellyfin id is
  # already downloaded and shouldn't be "next." episode==1 ⇒ new
  # season (mirrors Upcoming's heuristic).
  defp derive_schedule(episodes_by_season, today) do
    next =
      episodes_by_season
      |> Enum.flat_map(fn {_, eps} -> eps end)
      |> Enum.filter(fn ep ->
        ep.air_date && Date.compare(ep.air_date, today) != :lt &&
          String.starts_with?(to_string(ep.id), "tmdb-")
      end)
      |> Enum.sort_by(& &1.air_date, Date)
      |> List.first()

    case next do
      nil ->
        :none

      ep ->
        %{
          air_date: ep.air_date,
          season: ep.season,
          episode: ep.episode,
          kind: if(ep.episode == 1, do: :new_season, else: :continuation)
        }
    end
  end

  defp tmdb_to_episode(ep, today) do
    air_date = parse_iso_date(ep["airDate"])

    %{
      id: "tmdb-#{ep["id"]}",
      title: ep["name"],
      synopsis: ep["overview"],
      season: ep["seasonNumber"],
      episode: ep["episodeNumber"],
      still_url: tmdb_still_url(ep["stillPath"]),
      runtime_minutes: nil,
      resume_seconds: nil,
      last_played_at: nil,
      added_at: nil,
      played_percentage: 0.0,
      air_date: air_date,
      # "Aired" means the broadcast has happened, not just "the air
      # date is today or earlier." TMDB only gives us date (no time),
      # so we approximate by requiring the air date to be strictly
      # before today — an episode airing tonight is "not yet aired"
      # all day. Trade-off: a few hours of conservative UX after
      # actual broadcast, but no false "SEARCHING…" chip on episodes
      # that haven't broadcast yet, and no clickable watch-mark on
      # things the user couldn't possibly have watched.
      aired: air_date != nil and Date.compare(air_date, today) == :lt
    }
  end

  defp parse_iso_date(s) when is_binary(s) and s != "" do
    case Date.from_iso8601(s) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_iso_date(_), do: nil

  defp tmdb_trailer_url(%{"relatedVideos" => videos}) when is_list(videos) do
    case Enum.find(videos, &(&1["type"] == "Trailer" and &1["site"] == "YouTube")) do
      %{"url" => url} when is_binary(url) -> Aviary.Trailer.link(url)
      _ -> nil
    end
  end

  defp tmdb_trailer_url(_), do: nil

  defp tmdb_year_range(body) do
    start = year_from_date(body["firstAirDate"])

    finish =
      case body["status"] do
        "Ended" ->
          case body["lastEpisodeToAir"] do
            %{"airDate" => air_date} -> year_from_date(air_date)
            _ -> nil
          end

        _ ->
          nil
      end

    {start, finish}
  end

  defp year_from_date(date_str) when is_binary(date_str) and date_str != "" do
    date_str |> String.slice(0, 4) |> String.to_integer()
  end

  defp year_from_date(_), do: nil

  defp us_age_rating(body) do
    body
    |> get_in(["releases", "results"])
    |> List.wrap()
    |> Enum.filter(&(&1["iso_3166_1"] == "US"))
    |> Enum.flat_map(&List.wrap(&1["release_dates"]))
    |> Enum.map(& &1["certification"])
    |> Enum.find(&(is_binary(&1) and &1 != ""))
  end

  defp tmdb_first_genre(%{"genres" => [%{"name" => name} | _]}) when is_binary(name), do: name
  defp tmdb_first_genre(_), do: nil

  # TMDB / Jellyseerr's `episodeRunTime` is an int list of typical
  # per-episode runtimes (in minutes). First entry is plenty for our
  # "until in your library" estimate. Falls back to 45 min (a sane
  # middle-ground between 22-min sitcoms and 60-min dramas) when the
  # array is empty / missing — TMDB's episodeRunTime is user-submitted
  # and often blank for newer or less-popular shows; hiding the
  # estimate entirely felt buggier than showing a close-enough one.
  defp tmdb_show_runtime(%{"episodeRunTime" => [n | _]}) when is_integer(n) and n > 0, do: n
  defp tmdb_show_runtime(_), do: 45

  # TMDB episode still (16:9). w300 is the largest fixed still size TMDB
  # publishes; upscales cleanly on an episode card.
  defp tmdb_still_url(nil), do: nil
  defp tmdb_still_url(""), do: nil
  defp tmdb_still_url("/" <> path), do: "/image/tmdb/w300/" <> path
  defp tmdb_still_url(path) when is_binary(path), do: "/image/tmdb/w300/" <> path

  defp tmdb_poster_url(nil), do: nil
  defp tmdb_poster_url(""), do: nil
  # Routes through aviary's disk-cached proxy (see
  # AviaryWeb.ImageController.tmdb/2 + Aviary.TmdbImageCache) — same-
  # origin, long-lived cache, and avoids the per-visit DNS+TLS to
  # image.tmdb.org. TMDB paths come back with a leading slash; the
  # route param wants the filename without it.
  defp tmdb_poster_url("/" <> path), do: "/image/tmdb/w500/" <> path
  defp tmdb_poster_url(path) when is_binary(path), do: "/image/tmdb/w500/" <> path

  defp to_show(item) do
    %{
      type: :show,
      id: item["Id"],
      title: item["Name"],
      year: show_year(item),
      tmdb_id: get_in(item, ["ProviderIds", "Tmdb"])
    }
  end

  defp to_movie(item) do
    %{
      type: :movie,
      id: item["Id"],
      title: item["Name"],
      year: item["ProductionYear"],
      tmdb_id: get_in(item, ["ProviderIds", "Tmdb"])
    }
  end

  defp to_movie_detail(item) do
    %{
      id: item["Id"],
      title: item["Name"],
      year: item["ProductionYear"],
      runtime_minutes: runtime_minutes(item["RunTimeTicks"]),
      official_rating: item["OfficialRating"],
      genre: first_genre(item["Genres"]),
      synopsis: item["Overview"],
      trailer_url: first_trailer_url(item["RemoteTrailers"]),
      resume_seconds: resume_seconds(item["UserData"])
    }
  end

  defp runtime_minutes(nil), do: nil
  defp runtime_minutes(ticks) when is_integer(ticks), do: div(ticks, 600_000_000)
  defp runtime_minutes(_), do: nil

  defp first_trailer_url(trailers) when is_list(trailers) do
    case trailers do
      [%{"Url" => url} | _] -> Aviary.Trailer.link(url)
      _ -> nil
    end
  end

  defp first_trailer_url(_), do: nil

  defp first_genre([genre | _]) when is_binary(genre), do: genre
  defp first_genre(_), do: nil

  defp tmdb_id(%{"ProviderIds" => %{"Tmdb" => id}}) when is_binary(id) and id != "", do: id
  defp tmdb_id(_), do: nil

  # IMDb id for RT resolution via Wikidata. Library items carry it in
  # Jellyfin's ProviderIds; discover items get it from Jellyseerr's
  # (Overseerr) details, either top-level or under externalIds.
  defp imdb_id(%{"ProviderIds" => %{"Imdb" => id}}) when is_binary(id) and id != "", do: id
  defp imdb_id(_), do: nil

  defp jellyseerr_imdb(body) do
    case body["imdbId"] || get_in(body, ["externalIds", "imdbId"]) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  # Resume from saved position when there is one. We use PlayedPercentage
  # to skip items that are basically finished (>= 95% in) — Jellyfin
  # sometimes leaves a position behind on completion, and seeking the
  # user to the last few seconds of credits isn't useful.
  #
  # We deliberately don't gate on the `Played` flag: that flag latches
  # from any past completion and stays true on subsequent rewatches, so
  # gating on it loses the resume position the moment the user starts a
  # rewatch.
  defp resume_seconds(%{"PlayedPercentage" => pct}) when is_number(pct) and pct >= 95,
    do: nil

  defp resume_seconds(%{"PlaybackPositionTicks" => ticks}) when is_integer(ticks) and ticks > 0,
    do: ticks / 10_000_000

  defp resume_seconds(_), do: nil

  @doc """
  Where this item resumes from right now, read straight from Jellyfin
  rather than from any cached or in-memory copy of the item. Players
  ask this at the moment playback starts so a position saved from
  another device since the detail page loaded is the one they honor.
  """
  def resume_point(item_id, auth) do
    case Aviary.Jellyfin.get_item(item_id, auth) do
      {:ok, item} -> resume_seconds(item["UserData"])
      :error -> nil
    end
  end

  defp to_show_detail(item) do
    %{
      id: item["Id"],
      title: item["Name"],
      year: show_year(item),
      status: item["Status"],
      official_rating: item["OfficialRating"],
      genre: first_genre(item["Genres"]),
      synopsis: item["Overview"],
      trailer_url: first_trailer_url(item["RemoteTrailers"]),
      # Jellyfin's series-level RunTimeTicks isn't always populated
      # (it's a per-episode field at heart) — nil is acceptable, the
      # WatchProgress label just omits gracefully. Required as a
      # KEY so detail templates accessing show.runtime_minutes don't
      # crash with KeyError (same fix as get_discover_show).
      runtime_minutes: runtime_minutes(item["RunTimeTicks"])
    }
  end

  defp to_episode(item) do
    %{
      id: item["Id"],
      title: item["Name"],
      synopsis: item["Overview"],
      season: item["ParentIndexNumber"],
      episode: item["IndexNumber"],
      runtime_minutes: runtime_minutes(item["RunTimeTicks"]),
      resume_seconds: resume_seconds(item["UserData"]),
      last_played_at: parse_date(get_in(item, ["UserData", "LastPlayedDate"])),
      added_at: parse_date(item["DateCreated"]),
      played_percentage: played_percentage(item["UserData"]),
      # If it's in the library, it aired by definition. Air date may
      # still be nil for items missing PremiereDate metadata; that's
      # fine — the row just won't show a date.
      air_date: parse_iso_date_prefix(item["PremiereDate"]),
      aired: true
    }
  end

  defp parse_iso_date_prefix(s) when is_binary(s) and s != "" do
    case Date.from_iso8601(String.slice(s, 0, 10)) do
      {:ok, date} -> date
      _ -> nil
    end
  end

  defp parse_iso_date_prefix(_), do: nil

  # Jellyfin clears PlayedPercentage on fully-completed items but keeps
  # Played=true. Treat that as 100% rather than 0% so the "basically
  # done, advance" logic catches it. Order matters: explicit pct wins
  # when present (covers the rewatch-in-progress case where Played has
  # latched from a prior completion but pct is now genuinely partial).
  @doc """
  Fraction (0–100) of an episode/movie the user has watched, read from
  a Jellyfin `UserData` map. Public because the home Continue Watching
  feed draws its resume bar from the same number the detail page's
  next-up logic branches on — one definition, no drift.
  """
  def played_percentage(%{"PlayedPercentage" => p}) when is_number(p), do: p
  def played_percentage(%{"Played" => true}), do: 100.0
  def played_percentage(_), do: 0.0

  # When the most-recently-watched episode is past this percentage we
  # treat it as "basically done" and advance the continue/play button
  # to the next episode in sequence. Tuned to catch the typical
  # credits-came-on close (credits usually start in the last 10% of
  # an episode).
  @done_threshold 90.0

  @doc """
  True when a Jellyfin `UserData` map represents an episode that's
  basically finished — past `@done_threshold` of its runtime. This is
  the single "should we advance past this episode?" test: the detail
  page's next-up derivation and the home Continue Watching filter both
  go through it, so they can never disagree about whether an episode
  still counts as in-progress. Prefer this over the raw `Played` flag,
  which latches `true` on a completed episode even after a rewatch has
  left it genuinely mid-way.
  """
  def basically_done?(user_data), do: played_percentage(user_data) >= @done_threshold

  @epoch ~U[1970-01-01 00:00:00Z]

  # Picks the show's continue/play target. Three cases:
  #
  #   1. Most-recently-watched episode is basically done (>= 90%):
  #      advance to the NEXT episode in sequence so the button reads
  #      "Continue S1 E6" rather than stranding the user at S1 E5's
  #      credits. Falls through to nil (→ Jellyfin NextUp, then "Play
  #      first episode") if there's nothing after it in the library.
  #
  #   2. Most-recently-watched episode is mid-watch with a saved
  #      position: return it as the resume target.
  #
  #   3. Nothing in progress: nil, caller falls through.
  defp first_in_progress(episodes_by_season) do
    flat = Enum.flat_map(episodes_by_season, fn {_season, eps} -> eps end)
    recent = most_recently_played(flat)

    cond do
      recent && recent.played_percentage >= @done_threshold ->
        # When E+1 exists in the library, advance to it. When it
        # doesn't, mark `caught_up` on the recent episode so the
        # detail page renders a disabled "Caught up" button instead
        # of a misleading "Continue S X E Y" that just replays the
        # finished episode from start.
        case next_episode_after(flat, recent.id) do
          nil -> Map.put(recent, :caught_up, true)
          next -> next
        end

      recent && recent.resume_seconds ->
        recent

      true ->
        nil
    end
  end

  defp most_recently_played(eps) do
    eps
    |> Enum.filter(& &1.last_played_at)
    |> Enum.sort_by(&(&1.last_played_at || @epoch), {:desc, DateTime})
    |> List.first()
  end

  defp next_episode_after(flat_episodes, id) do
    flat_episodes
    |> Enum.drop_while(&(&1.id != id))
    |> case do
      [_current, next | _] -> next
      _ -> nil
    end
  end

  defp parse_date(nil), do: nil
  defp parse_date(""), do: nil

  defp parse_date(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_date(_), do: nil

  # Groups raw Jellyfin episode items by season number, sorts seasons
  # and episodes within each season. Returns a list of {season, [eps]}
  # tuples — ready for the template to iterate without further sorting.
  defp group_episodes(episodes) do
    episodes
    |> Enum.map(&to_episode/1)
    |> Enum.reject(&is_nil(&1.season))
    |> Enum.group_by(& &1.season)
    |> Enum.sort_by(fn {season, _} -> season end)
    |> Enum.map(fn {season, eps} ->
      {season, Enum.sort_by(eps, &(&1.episode || 0))}
    end)
  end

  defp show_year(item) do
    start = item["ProductionYear"]

    case item["Status"] do
      "Continuing" ->
        {start, nil}

      "Ended" ->
        finish =
          case item["EndDate"] do
            nil -> nil
            date -> date |> String.slice(0, 4) |> String.to_integer()
          end

        {start, finish}

      _ ->
        {start, nil}
    end
  end

  defp sort_key(%{title: title}) do
    title
    |> String.replace_prefix("The ", "")
    |> String.replace_prefix("A ", "")
    |> String.replace_prefix("An ", "")
    |> String.downcase()
  end
end
