defmodule AviaryWeb.Router do
  use AviaryWeb, :router

  import AviaryWeb.UserAuth,
    only: [
      fetch_current_user: 2,
      protect_from_forgery_restarting_outdated_sign_ins: 2,
      redirect_if_user_is_authenticated: 2,
      require_authenticated_user: 2
    ]

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {AviaryWeb.Layouts, :root}
    plug :protect_from_forgery_restarting_outdated_sign_ins
    plug :put_secure_browser_headers
    plug :fetch_current_user
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  pipeline :api_authed do
    plug :accepts, ["json"]
    plug AviaryWeb.APIAuth
  end

  ## Public PWA manifest — fetched by the browser before sign-in, so
  ## it can't sit behind a session/auth pipeline. Served dynamically
  ## (BrandController) so the PWA name tracks the brand config.
  scope "/", AviaryWeb do
    get "/manifest.webmanifest", BrandController, :manifest
  end

  ## Public — pages the server's owner publishes for anyone to read.
  scope "/", AviaryWeb do
    pipe_through :browser

    get "/privacy", PublishedPageController, :privacy
    get "/support", PublishedPageController, :support
  end

  ## Public — login form / submit / logout

  scope "/", AviaryWeb do
    pipe_through [:browser, :redirect_if_user_is_authenticated]

    get "/login", SessionController, :new
    post "/login", SessionController, :create
  end

  ## Sonarr webhook receiver. Unauthenticated session-wise; the
  ## shared secret in `x-aviary-secret` header is the auth. Sonarr
  ## POSTs here when its health state changes (qBit reachability,
  ## etc.) and aviary kicks `Aviary.Reconcile` to retry any grabs
  ## that failed during the unhealthy window.
  scope "/api", AviaryWeb do
    pipe_through :api

    post "/sonarr/webhook", SonarrWebhookController, :receive
  end

  ## JSON API for native clients (tvOS). Token-based: POST /sessions to
  ## exchange Jellyfin credentials for a token, then send it as
  ## `Authorization: Bearer <token>` on authenticated calls. Lives
  ## alongside the LiveView app and shares the same context modules.
  scope "/api/v1", AviaryWeb.API do
    pipe_through :api

    get "/info", InfoController, :show
    post "/sessions", SessionController, :create

    # Subtitle rendition proxy. Self-authenticating via the token baked
    # into the URL (as Jellyfin's own media URLs are), so it doesn't
    # depend on AVPlayer forwarding the Authorization header to HLS
    # sub-requests. See PlaybackController for the unavailable-caption
    # fallback that keeps a broken subtitle from freezing playback.
    get "/items/:id/subtitles/:index/playlist.m3u8", PlaybackController, :subtitle_playlist
    get "/items/:id/subtitles/:index/stream.vtt", PlaybackController, :subtitle_segment
    get "/nhl/games/:id/feeds/:feed/playlist.m3u8", NhlController, :playlist
    get "/nhl/games/:id/feeds/:feed/segment", NhlController, :segment
  end

  scope "/api/v1", AviaryWeb.API do
    pipe_through :api_authed

    get "/me", SessionController, :show
    get "/nav", NavController, :show
    get "/home/continue-watching", HomeController, :continue_watching
    post "/home/continue-watching/dismiss", HomeController, :dismiss
    get "/home/upcoming", HomeController, :upcoming
    get "/home/recommended", HomeController, :recommended
    get "/library/shows", LibraryController, :shows
    get "/library/movies", LibraryController, :movies
    post "/library", LibraryController, :add
    delete "/library/:tmdb_id", LibraryController, :remove
    get "/household", HouseholdController, :index
    post "/recommend", HouseholdController, :recommend
    get "/discover", DiscoverController, :index
    get "/discover/movies", DiscoverController, :movies
    get "/search", SearchController, :index
    get "/search/recent", SearchController, :recent
    post "/search/recent", SearchController, :record_recent
    get "/status/show/:tmdb_id", StatusController, :show
    get "/status/movie/:tmdb_id", StatusController, :movie
    get "/storage", StorageController, :show
    get "/preferences", PreferencesController, :show
    put "/preferences", PreferencesController, :update
    get "/shows/:id", ShowController, :show
    get "/shows/:id/more-like-this", ShowController, :more_like_this
    post "/shows/:id/watch-point", ShowController, :set_watch_point
    get "/movies/:id", MovieController, :show
    get "/movies/:id/more-like-this", MovieController, :more_like_this
    get "/trailer", TrailerController, :show
    get "/credits", CreditsController, :show
    get "/live/events", LiveController, :events
    get "/live/events/:id/feeds/:feed", LiveController, :feed
    get "/series/shows/:show/episodes", SeriesController, :episodes
    get "/series/episodes/:id/playback", SeriesController, :playback
    post "/series/episodes/:id/progress", SeriesController, :progress
    get "/nhl/standings", NhlController, :standings
    get "/nhl/teams", NhlController, :teams
    get "/nhl/teams/:id", NhlController, :team
    get "/nhl/logos/:team", NhlController, :logo
    get "/items/:id/playback", PlaybackController, :show
    get "/items/:id/hls.m3u8", PlaybackController, :manifest
    get "/items/:id/progress", PlaybackController, :resume_point
    post "/items/:id/progress", PlaybackController, :progress
  end

  ## Image proxy for native clients — reuses the LiveView app's
  ## ImageController (it authorizes the upstream Jellyfin fetch off
  ## conn.assigns.current_user, which the bearer-token plug supplies
  ## just as the browser session does).
  scope "/api/v1", AviaryWeb do
    pipe_through :api_authed

    get "/image/tmdb/:size/*path", ImageController, :tmdb
    get "/image/:item_id", ImageController, :show
  end

  scope "/", AviaryWeb do
    pipe_through :browser

    delete "/logout", SessionController, :delete
  end

  ## Authenticated routes — everything else

  scope "/", AviaryWeb do
    pipe_through [:browser, :require_authenticated_user]

    live_session :landing, on_mount: [{AviaryWeb.UserAuth, :mount_current_user}] do
      live "/", LandingLive, :index
    end

    live_session :authenticated,
      on_mount: [{AviaryWeb.UserAuth, :require_authenticated}] do
      live "/home", HomeLive, :index
      live "/discover", DiscoverLive, :index
      live "/discover/movies", DiscoverMoviesLive, :index
      live "/search", SearchLive, :index
      live "/library", LibraryLive, :index
      live "/live", NhlLive, :index
      live "/series", DailyWireLive, :index
      live "/settings", SettingsLive, :index
      live "/shows/:id", ShowsDetailLive, :show
      live "/movies/:id", MoviesDetailLive, :show
    end

    get "/image/tmdb/:size/*path", ImageController, :tmdb
    get "/user-image/:user_id", ImageController, :user
    get "/image/:item_id", ImageController, :show
  end

  if Application.compile_env(:aviary, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: AviaryWeb.Telemetry
    end
  end
end
