# SearXNG HoodWRX theme (PatchMon look) + VPN toggle — build plan

Tested against searxng/searxng @ 21ec6283 (2026-12-01, = `latest`), run locally on the box
(venv, port 8899, mock proxy). Nothing touched on hustler.

## Files (all in /workspace/searxng-theme/deliverable/)
- pm_theme/plugin.py   plugin: serves + injects CSS/JS, VPN engine twins, pre_search swap
- pm_theme/pm-theme.css  PatchMon look (overrides simple theme's own CSS variables)
- pm_theme/pm-theme.js   VPN switch in the top bar (cookie pm_vpn)
- settings-additions.yml  appended to settings.yml
- docker-compose.override.theme-only.yml (step 1) / docker-compose.override.yml (step 2: + gluetun)
- gluetun.env.example
- install-theme-files.sh  self-contained: writes pm_theme/* on hustler via heredocs
- screenshots/

## Branding
HoodWRX crown (transparent PNG, base64 in pm-theme.css as `.pm-crown`) + wordmark `Hood`(white)`WRX`(gold #f0bb33).
`plugin.py` swaps the home-page `<h1>SearXNG</h1>` and the results-page corner logo for that markup. Green stays the
interactive accent (search button, focus ring, VPN toggle).

## Rollout on hustler 

### Step 0 - sanity (read-only)
On hustler:
    docker ps --format '{{.Names}}' | grep -i gluetun ; sudo grep -nE '^(ui|outgoing|plugins):' /opt/searxng/searxng/settings.yml ; echo done

### Step 1 - theme only (no VPN needed)
On hustler:
    bash install-theme-files.sh                      # writes /opt/searxng/searxng/pm_theme/*  (no restart)
    sudo cp /opt/searxng/searxng/settings.yml /opt/searxng/searxng/settings.yml.bak
    sudo tee -a /opt/searxng/searxng/settings.yml < settings-additions.yml >/dev/null
    sudo sed -i 's/^search:$/search:\n  autocomplete: ""/' /opt/searxng/searxng/settings.yml   # see leak note
    sudo cp docker-compose.override.theme-only.yml /opt/searxng/docker-compose.override.yml   # just PYTHONPATH=/etc/searxng
    sudo docker compose -f /opt/searxng/docker-compose.yml -f /opt/searxng/docker-compose.override.yml up -d
    sudo docker logs searxng 2>&1 | grep -i -E 'pm_theme|error' | head
Rollback: restore settings.yml.bak, delete the override file, `up -d` again.

### Step 2 - VPN (gluetun)
    cp gluetun.env.example /opt/searxng/gluetun.env ; fill in your own WireGuard key/address ON HUSTLER ; chmod 600
    sudo cp docker-compose.override.yml /opt/searxng/docker-compose.override.yml   # full version (adds gluetun)
    sudo docker compose -f /opt/searxng/docker-compose.yml -f /opt/searxng/docker-compose.override.yml up -d
    verify exit IP: sudo docker exec gluetun wget -qO- https://ipinfo.io/ip    (should NOT be your home IP)

## Why this theming approach
- No config hook for custom CSS exists: ui.theme_args only has simple_style (auto/light/dark/black); ui.static_path /
  ui.templates_path REPLACE the whole dirs (you'd copy + re-sync the full static/templates on every upgrade).
- Full custom theme = fork client/simple + `make node.build` (npm/less) -> heavy, breaks on upgrade.
- Chosen: plugin in the config dir. Plugin.init(app) receives the Flask app, so it serves /pm-theme/*.css|js and
  injects <link>/<script> via after_request. The CSS only overrides the simple theme's CSS custom properties
  (--color-*, definitions.less) + a few layout rules. Zero image changes, zero extra volume (config dir is already
  mounted; just PYTHONPATH=/etc/searxng). NPM/Authelia unaffected (same origin, same path tree).
- Fallback if plugin API ever breaks: NPM sub_filter injecting the same <link> before </head>.

## VPN toggle verdict
- Native per-request proxy switch: NO. Networks are built once at startup (searx.network.network.initialize ->
  NETWORKS dict, each Network has its proxy cycle fixed in __init__) and OnlineProcessor binds the network by
  ENGINE NAME (online.py: set_context_network_name(self.engine.name)). Engines run in worker threads, so a request
  cookie/plugin can't change the proxy of an existing engine. (Also SearXNG now uses curl_cffi, not httpx.)
  Mutating NETWORKS globally from a plugin would flip it for everyone and per granian worker (not shared) -> rejected.
- WORKS (implemented + tested): per-engine "VPN twins". On startup the plugin clones each engine as "<name> vpn"
  with network: vpn (outgoing.networks.vpn.proxies -> http://gluetun:8888). Toggle sets cookie pm_vpn=1;
  pre_search swaps each EngineRef to its twin for that request only. Stateless, multi-worker safe, no restart.
  Fail-closed: if gluetun is down, VPN-mode engines show "HTTP connection error"; strict mode drops engines without
  a twin (no silent direct leak). Verified locally: cookie on -> CONNECT hits to the proxy for duckduckgo/google
  cse/wikipedia/wikidata; cookie off -> zero proxy traffic.
- Alternatives: (a) two instances (direct + VPN) - simplest conceptually, but two containers/valkeys/NPM hosts and
  toggle = link to other hostname (cookies/prefs not shared). (b) permanent proxy on torrent engines only - one
  `network:` line each, nothing to toggle, but regular engines can't use VPN. Twins approach can be limited to (b)'s
  scope via TWIN_ONLY in plugin.py.
- Caveats: autocomplete (DDG by default) and image_proxy/favicons use the DEFAULT network = home IP regardless of
  toggle -> autocomplete is turned off in the plan; image_proxy fetches thumbnails directly. Twins show up in
  Preferences > Engines list. Wikipedia/wikidata/openstreetmap engines now refuse to load without
  general.contact_url (SEARXNG_CONTACT_URL) - unrelated to this work but you'll see it in logs.
- SearXNG only fetches search-result pages; it never downloads torrents, so the VPN protects the lookup traffic, not downloads.

## Sources
- https://docs.searxng.org/admin/settings/settings_ui.html  (ui.*, theme_args.simple_style)
- https://docs.searxng.org/admin/settings/settings_outgoing.html  (outgoing.proxies/networks)
- https://docs.searxng.org/admin/settings/settings_engines.html  (engine network:, proxies:)
- https://github.com/searxng/searxng/blob/21ec6283/searx/network/network.py  (NETWORKS built in initialize(); proxy cycle in __init__)
- https://github.com/searxng/searxng/blob/21ec6283/searx/search/processors/online.py  (network chosen by engine.name)
- https://github.com/searxng/searxng/blob/21ec6283/searx/plugins/__init__.py + plugins/_core.py  (Plugin.init(app), pre_search, plugin FQN in settings.yml)
- https://github.com/searxng/searxng/blob/21ec6283/client/simple/src/less/definitions.less  (CSS variables)
- https://github.com/qdm12/gluetun-wiki/blob/main/setup/options/http-proxy.md  (HTTPPROXY=on, :8888)
