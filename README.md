# searxng-hoodwrx-theme

HoodWRX-branded dark theme (PatchMon-style navy + green accents, gold crown) for a Docker SearXNG,
plus an optional per-request **VPN toggle** that routes searches through a gluetun container.
No image rebuild or fork: it is a SearXNG plugin dropped into the config dir.

Preview: gold crown + `HoodWRX` wordmark on the home page, crown-only in the results corner, green VPN switch/search button.

## Contents
| path | what |
|---|---|
| `pm_theme/` | plugin (`plugin.py`), CSS with embedded crown (`pm-theme.css`), VPN switch (`pm-theme.js`) |
| `install-theme-files.sh` | self-contained: writes `pm_theme/*` to `/opt/searxng/searxng/pm_theme/` (needs sudo) |
| `settings-additions.yml` | appended to `settings.yml` (ui, outgoing.networks.vpn, plugin activation) |
| `docker-compose.override.theme-only.yml` | stage 1: only `PYTHONPATH=/etc/searxng` |
| `docker-compose.override.yml` | stage 2: same + gluetun (HTTP proxy `:8888`, compose-internal) |
| `gluetun.env.example` | placeholder template - fill in YOUR provider key on the server, never commit it |
| `PLAN.md` | design notes, how the VPN toggle works, rollback |

## Stage 1 - theme only
```bash
git clone https://github.com/jshcrtmcd/searxng-hoodwrx-theme.git /tmp/hoodwrx && cd /tmp/hoodwrx
bash install-theme-files.sh
sudo cp /opt/searxng/searxng/settings.yml /opt/searxng/searxng/settings.yml.bak
sudo tee -a /opt/searxng/searxng/settings.yml < settings-additions.yml >/dev/null
sudo cp docker-compose.override.theme-only.yml /opt/searxng/docker-compose.override.yml
cd /opt/searxng && sudo docker compose -f docker-compose.yml -f docker-compose.override.yml up -d
```
(Also set `search: autocomplete: ""` - see PLAN.md - because autocomplete bypasses the VPN toggle.)
Check first that your `settings.yml` has no existing top-level `ui:`, `outgoing:` or `plugins:` keys (duplicates break YAML).

## Stage 2 - VPN
Copy `gluetun.env.example` to `/opt/searxng/gluetun.env`, fill in your own WireGuard key/address, `chmod 600`,
then use `docker-compose.override.yml` instead of the theme-only one. Details in `PLAN.md`.

Tested against searxng/searxng `2026.12.1-21ec6283b`.
