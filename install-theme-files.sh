#!/usr/bin/env bash
# Run ON HUSTLER. Installs the theme files only (no restart, no compose change).
# Writes /opt/searxng/searxng/pm_theme/* (plugin.py, pm-theme.css [HoodWRX crown embedded], pm-theme.js)
set -euo pipefail
D=/opt/searxng/searxng/pm_theme
sudo mkdir -p "$D"
sudo touch "$D/__init__.py"
sudo tee "$D/plugin.py" >/dev/null <<'PM_EOF'
# SPDX-License-Identifier: AGPL-3.0-or-later
"""PatchMon-style theme + per-request VPN toggle for SearXNG.

Loaded from the config dir (``PYTHONPATH=/etc/searxng``), so no image rebuild and
no fork of the ``simple`` theme is needed.

1. **Theme**: ``init()`` gets the Flask app, serves ``pm-theme.css`` / ``pm-theme.js``
   from this folder and injects ``<link>`` / ``<script>`` into every HTML page.
2. **VPN toggle**: at start-up we clone selected engines as ``"<name> vpn"``
   (``network: vpn`` -> ``outgoing.networks.vpn.proxies`` -> gluetun).  The theme
   toggle sets the cookie ``pm_vpn=1``; ``pre_search()`` then swaps every engine
   for its twin for *that request only*.  Stateless, safe with several workers.
"""

import copy
import logging
import pathlib
import re

from flask import Response, request as flask_request
from flask_babel import gettext

from searx import settings
from searx.plugins import Plugin, PluginInfo
from searx.search.models import EngineRef

log = logging.getLogger("searx.pm_theme")

# HoodWRX branding: crown image lives in pm-theme.css (base64), markup is swapped in here.
BRAND = (
    '<span class="pm-brand"><span class="pm-crown" role="img" aria-label="HoodWRX crown"></span>'
    '<span class="pm-word">Hood<b>WRX</b></span></span>'
)
_RE_H1 = re.compile(r"<h1>\s*SearXNG\s*</h1>")
_RE_LOGO = re.compile(r'(<a id="search_logo"[^>]*>).*?(</a>)', re.S)

HERE = pathlib.Path(__file__).parent

# ---------------------------------------------------------------- configuration
COOKIE = "pm_vpn"
SUFFIX = " vpn"
VPN_NETWORK = "vpn"  # must exist under outgoing.networks in settings.yml
EXTRA_TIMEOUT = 3.0  # seconds added to twins (proxy hop)
STRICT = True  # VPN on: drop engines that have no twin instead of leaking direct

# Which engines get a VPN twin:
#   every engine that is enabled in settings.yml at start-up (auto), plus ALWAYS_TWIN
#   (so torrent engines keep working when you enable them later without a restart-time edit),
#   minus SKIP_TWIN (Tor-only engines etc.).  Set TWIN_ONLY to a list to be explicit instead.
TWIN_ONLY = None
ALWAYS_TWIN = ["1337x", "nyaa", "kickass", "piratebay", "solidtorrents", "bt4g",
               "brave", "startpage", "google", "bing", "qwant", "mojeek"]
SKIP_TWIN = ["ahmia", "torch", "tor_check"]
# ----------------------------------------------------------------------------


def _add_twins() -> None:
    """Append "<name> vpn" copies to settings['engines'] (before engines load)."""
    engines = settings["engines"]
    by_name = {e["name"]: e for e in engines}
    shortcuts = {e.get("shortcut") for e in engines}
    base_timeout = float(settings["outgoing"].get("request_timeout", 3.0))
    added = 0
    if TWIN_ONLY is not None:
        wanted = list(TWIN_ONLY)
    else:
        wanted = [e["name"] for e in engines if not e.get("disabled") and not e.get("inactive")]
        wanted += [n for n in ALWAYS_TWIN if n not in wanted]
    for name in wanted:
        if name in SKIP_TWIN:
            continue
        src = by_name.get(name)
        twin_name = name + SUFFIX
        if src is None or src.get("inactive") or twin_name in by_name:
            if src is None:
                log.debug("pm_theme: engine %r not found, no VPN twin", name)
            continue
        twin = copy.deepcopy(src)
        twin["name"] = twin_name
        twin["network"] = VPN_NETWORK
        twin["disabled"] = True  # never picked by default, only by swap
        twin["timeout"] = float(src.get("timeout", base_timeout)) + EXTRA_TIMEOUT
        short = "v" + str(src.get("shortcut", name[:3]))
        while short in shortcuts:
            short += "v"
        twin["shortcut"] = short
        shortcuts.add(short)
        engines.append(twin)
        added += 1
    log.info("pm_theme: added %d VPN engine twins", added)


class SXNGPlugin(Plugin):
    """Theme assets + VPN toggle."""

    id = "pm_theme"

    def __init__(self, plg_cfg):
        super().__init__(plg_cfg)
        self.info = PluginInfo(
            id=self.id,
            name=gettext("PatchMon theme + VPN toggle"),
            description=gettext(
                "Dark PatchMon-style look; the VPN switch routes searches through the 'vpn' network."
            ),
            preference_section="general",
        )
        _add_twins()  # engines are loaded after plugins -> twins get registered

    # ---------------------------------------------------------------- theme
    def init(self, app) -> bool:
        def asset(name, mimetype):
            def view():
                data = (HERE / name).read_bytes()
                resp = Response(data, mimetype=mimetype)
                resp.headers["Cache-Control"] = "no-cache"
                return resp

            view.__name__ = "pm_asset_" + name.replace(".", "_").replace("-", "_")
            return view

        app.add_url_rule("/pm-theme/pm-theme.css", view_func=asset("pm-theme.css", "text/css"))
        app.add_url_rule("/pm-theme/pm-theme.js", view_func=asset("pm-theme.js", "text/javascript"))

        def stamp(name):
            try:
                return int((HERE / name).stat().st_mtime)
            except OSError:
                return 0

        @app.after_request
        def inject(resp):
            if resp.mimetype != "text/html" or resp.direct_passthrough or resp.status_code >= 500:
                return resp
            body = resp.get_data(as_text=True)
            if "</head>" not in body or "pm-theme.css" in body:
                return resp
            tags = (
                f'<link rel="stylesheet" href="/pm-theme/pm-theme.css?v={stamp("pm-theme.css")}">'
                f'<script defer src="/pm-theme/pm-theme.js?v={stamp("pm-theme.js")}"></script>'
            )
            body = body.replace("</head>", tags + "</head>", 1)
            body = _RE_H1.sub("<h1>" + BRAND + "</h1>", body, count=1)
            body = _RE_LOGO.sub(lambda m: m.group(1) + BRAND + m.group(2), body, count=1)
            resp.set_data(body)
            return resp

        return True

    # ------------------------------------------------------------------ vpn
    def pre_search(self, request, search) -> bool:
        flag = request.args.get("vpn") or request.cookies.get(COOKIE)
        if flag != "1":
            return True
        from searx.engines import engines  # pylint: disable=import-outside-toplevel

        swapped = []
        for ref in search.search_query.engineref_list:
            if ref.name.endswith(SUFFIX):
                swapped.append(ref)
            elif ref.name + SUFFIX in engines:
                swapped.append(EngineRef(ref.name + SUFFIX, ref.category))
            elif not STRICT:
                swapped.append(ref)
            else:
                log.debug("pm_theme: dropped %s (no VPN twin, strict mode)", ref.name)
        search.search_query.engineref_list = swapped
        return True
PM_EOF
sudo tee "$D/pm-theme.css" >/dev/null <<'PM_EOF'
/* PatchMon-inspired theme for SearXNG "simple" theme.
 * Loaded AFTER sxng-ltr.min.css. Works by overriding the theme's own CSS
 * variables (definitions.less) + a thin layer of layout rules, so it survives
 * SearXNG upgrades unless upstream renames variables/ids.
 * Palette: slate/navy surfaces, PatchMon green accent (#8bc34a / #9ccc65). */

html:root,
html:root.theme-auto,
html:root.theme-light,
html:root.theme-dark,
html:root.theme-black {
  color-scheme: dark;
  /* PatchMon palette */
  --pm-bg: #0f1629;
  --pm-bg-2: #131c33;
  --pm-panel: #1a2235;
  --pm-panel-2: #212b42;
  --pm-border: #2a3550;
  --pm-border-soft: #232d46;
  --pm-text: #e6ebf5;
  --pm-muted: #8b97b1;
  --pm-green: #8bc34a;
  --pm-green-2: #9ccc65;
  --pm-green-dim: rgb(139 195 74 / 14%);
  --pm-link: #8fb8ff;
  --pm-radius: 14px;

  --color-base-font: var(--pm-text);
  --color-base-font-rgb: 230, 235, 245;
  --color-base-background: var(--pm-bg);
  --color-base-background-mobile: var(--pm-bg);
  --color-url-font: var(--pm-green-2);
  --color-url-visited-font: #b39ddb;
  --color-header-background: var(--pm-bg);
  --color-header-border: transparent;
  --color-footer-background: transparent;
  --color-footer-border: var(--pm-border-soft);
  --color-sidebar-border: var(--pm-border);
  --color-sidebar-font: var(--pm-text);
  --color-sidebar-background: var(--pm-panel);
  --color-backtotop-font: var(--pm-text);
  --color-backtotop-border: var(--pm-border);
  --color-backtotop-background: var(--pm-panel);
  --color-btn-background: var(--pm-green);
  --color-btn-font: #0f1629;
  --color-show-btn-background: var(--pm-panel-2);
  --color-show-btn-font: var(--pm-text);
  --color-search-border: var(--pm-border);
  --color-search-shadow: 0 8px 30px rgb(0 0 0 / 35%);
  --color-search-background: var(--pm-panel);
  --color-search-font: var(--pm-text);
  --color-search-background-hover: var(--pm-green-2);
  --color-error: #ff6b6b;
  --color-error-background: #3a1c24;
  --color-warning: #ffd166;
  --color-warning-background: #3a3118;
  --color-success: var(--pm-green);
  --color-success-background: #1d2f1a;
  --color-categories-item-selected-font: var(--pm-green);
  --color-categories-item-border-selected: var(--pm-green);
  --color-autocomplete-font: var(--pm-text);
  --color-autocomplete-border: var(--pm-border);
  --color-autocomplete-shadow: 0 12px 32px rgb(0 0 0 / 45%);
  --color-autocomplete-background: var(--pm-panel);
  --color-autocomplete-background-hover: var(--pm-panel-2);
  --color-answer-font: var(--pm-text);
  --color-answer-background: var(--pm-panel);
  --color-result-keyvalue-col-table: var(--pm-bg-2);
  --color-result-keyvalue-odd: var(--pm-bg-2);
  --color-result-keyvalue-even: var(--pm-panel);
  --color-result-background: var(--pm-panel);
  --color-result-border: var(--pm-border-soft);
  --color-result-url-font: var(--pm-muted);
  --color-result-vim-selected: rgb(139 195 74 / 10%);
  --color-result-vim-arrow: var(--pm-green);
  --color-result-description-highlight-font: #fff;
  --color-result-link-font: var(--pm-link);
  --color-result-link-font-highlight: var(--pm-green-2);
  --color-result-link-visited-font: #b39ddb;
  --color-result-publishdate-font: var(--pm-muted);
  --color-result-engines-font: var(--pm-muted);
  --color-result-search-url-border: var(--pm-border);
  --color-result-search-url-font: var(--pm-text);
  --color-result-detail-background: var(--pm-panel);
  --color-result-detail-link: var(--pm-green-2);
  --color-result-image-span-font: var(--pm-text);
  --color-result-image-span-font-selected: #0f1629;
  --color-result-image-background: var(--pm-panel);
  --color-settings-tr-hover: var(--pm-panel-2);
  --color-settings-engine-description-font: var(--pm-muted);
  --color-settings-table-group-background: var(--pm-bg-2);
  --color-toolkit-badge-font: var(--pm-text);
  --color-toolkit-badge-background: var(--pm-panel-2);
  --color-toolkit-kbd-font: #0f1629;
  --color-toolkit-kbd-background: var(--pm-text);
  --color-toolkit-dialog-border: var(--pm-border);
  --color-toolkit-dialog-background: var(--pm-panel);
  --color-toolkit-tabs-label-border: var(--pm-bg);
  --color-toolkit-tabs-section-border: var(--pm-border);
  --color-toolkit-select-background: var(--pm-panel-2);
  --color-toolkit-select-border: var(--pm-border);
  --color-toolkit-select-background-hover: #2a3550;
  --color-toolkit-input-text-font: var(--pm-text);
  --color-toolkit-checkbox-onoff-off-background: var(--pm-panel-2);
  --color-toolkit-checkbox-onoff-on-background: var(--pm-panel-2);
  --color-toolkit-checkbox-onoff-on-mark-background: var(--pm-green);
  --color-toolkit-checkbox-onoff-on-mark-color: #0f1629;
  --color-toolkit-checkbox-onoff-off-mark-background: #5b6784;
  --color-toolkit-checkbox-onoff-off-mark-color: #0f1629;
  --color-toolkit-checkbox-label-background: var(--pm-panel-2);
  --color-toolkit-checkbox-label-border: var(--pm-border);
  --color-toolkit-checkbox-input-border: var(--pm-green);
  --color-toolkit-engine-tooltip-border: var(--pm-border);
  --color-toolkit-engine-tooltip-background: var(--pm-panel);
  --color-doc-code: var(--pm-text);
  --color-doc-code-background: var(--pm-panel-2);
  --color-favicon-background-color: var(--pm-panel-2);
  --color-favicon-border-color: var(--pm-border);
}

/* ---------- page ---------- */
html, body {
  background:
    radial-gradient(1200px 500px at 50% -10%, rgb(139 195 74 / 7%), transparent 60%),
    var(--pm-bg);
  color: var(--pm-text);
  font-family: Inter, ui-sans-serif, system-ui, -apple-system, "Segoe UI", Roboto, sans-serif;
}
::selection { background: rgb(139 195 74 / 35%); }
a { transition: color .15s; }

/* ---------- top bar: no side nav, just a slim row of pills ---------- */
#links_on_top {
  top: 1.1rem;
  gap: .5rem;
}
#links_on_top a {
  margin: 0;
  padding: .4rem .8rem;
  border: 1px solid var(--pm-border);
  background: var(--pm-panel);
  border-radius: 999px;
  font-size: .85rem;
  color: var(--pm-muted);
  transition: border-color .15s, color .15s, background .15s;
}
#links_on_top a:hover { color: var(--pm-green) !important; border-color: var(--pm-green); }
#links_on_top a:hover * { color: var(--pm-green) !important; }

/* ---------- index page: logo + big centred search card ---------- */
#main_index { margin-top: 20vh; }
.index .title {
  background: none;
  margin: 0 auto 2.2rem;
  min-height: 0;
}
:root { --pm-gold: #f0bb33; --pm-gold-2: #ffd45e; }

/* HoodWRX crown (transparent PNG, embedded) + wordmark. Markup is injected by plugin.py:
 *   <span class="pm-brand"><span class="pm-crown"></span><span class="pm-word">Hood<b>WRX</b></span></span> */
.pm-crown {
  display: inline-block; flex: none;
  aspect-ratio: 252 / 181;
  background: url("data:image/png;base64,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") center / contain no-repeat;
  filter: drop-shadow(0 0 18px rgb(240 187 51 / 28%));
}
.pm-brand { display: inline-flex; align-items: center; gap: .8rem; text-decoration: none; }
.pm-word {
  font-family: "Inter", "Segoe UI", system-ui, -apple-system, "Helvetica Neue", Arial, sans-serif;
  font-weight: 700; letter-spacing: -.02em; color: #fff; line-height: 1;
}
.pm-word b { font-weight: 800; color: var(--pm-gold); }

.index h1 {
  visibility: visible;
  margin: 0;
  display: inline-flex;
  align-items: center;
  color: #fff;
}
.index h1 .pm-brand { gap: 1.1rem; }
.index h1 .pm-crown { height: 4.4rem; }
.index h1 .pm-word { font-size: 3rem; }

/* search card */
#search_header { background: transparent; border: 0; }
.search_box {
  background: var(--pm-panel);
  border: 1px solid var(--pm-border);
  border-radius: var(--pm-radius);
  overflow: hidden;
  max-width: 44rem;
  box-shadow: var(--color-search-shadow);
  transition: border-color .15s, box-shadow .15s;
}
.search_box:focus-within {
  border-color: var(--pm-green);
  box-shadow: 0 0 0 3px rgb(139 195 74 / 18%), var(--color-search-shadow);
}
#q { background: transparent; color: var(--pm-text); font-size: 1.05rem; padding: .95rem 1.1rem; }
#q::placeholder { color: var(--pm-muted); }
#send_search {
  background: var(--pm-green); color: #0f1629; border: 0;
  margin: .3rem; border-radius: 10px; padding: 0 1rem;
  transition: background .15s;
}
#send_search:hover { background: var(--pm-green-2); }
#clear_search { background: transparent; color: var(--pm-muted); }
.autocomplete { border-radius: var(--pm-radius); overflow: hidden; border: 1px solid var(--pm-border); }

/* category tabs as pills */
#categories_container { display: flex; flex-wrap: wrap; gap: .4rem; }
.category, .category_checkbox, button.category_button { margin: 0 !important; }
button.category_button,
.category_checkbox label {
  padding: .4rem .85rem !important;
  border: 1px solid transparent !important;
  border-radius: 999px;
  color: var(--pm-muted);
  background: transparent;
  transition: all .15s;
}
button.category_button:hover, .category_checkbox label:hover {
  color: var(--pm-text); background: var(--pm-panel);
}
button.category_button.selected,
.category_checkbox input:checked + label {
  color: var(--pm-green) !important;
  background: var(--pm-green-dim);
  border-color: rgb(139 195 74 / 40%) !important;
}

/* ---------- results as rounded cards ---------- */
#urls .result, #urls article.result {
  background: var(--pm-panel);
  border: 1px solid var(--pm-border-soft);
  border-radius: var(--pm-radius);
  padding: 1rem 1.2rem;
  margin: 0 0 .8rem;
  transition: border-color .15s, transform .15s;
}
#urls .result:hover { border-color: rgb(139 195 74 / 45%); }
.result h3 { margin: .15rem 0 .3rem; font-size: 1.12rem; }
.result h3 a { color: var(--pm-link); }
.result h3 a:hover { color: var(--pm-green-2); text-decoration: none; }
.result .url_header, .result .url_wrapper { color: var(--pm-muted); font-size: .8rem; }
.result .content { color: #b9c3d9; }
.highlight, .result .content .highlight { color: #fff; background: var(--pm-green-dim); border-radius: 3px; padding: 0 2px; }
.result .engines { color: var(--pm-muted); }
.result .engines span {
  background: var(--pm-panel-2); border-radius: 6px; padding: 1px 7px; margin-right: .3rem; font-size: .7rem;
}
.result .engines a { color: var(--pm-muted); }
.result .engines a:hover { color: var(--pm-green); }

/* sidebar widgets, answers, infobox, suggestions -> cards */
#sidebar > div, #infoboxes details, #answers, .answer, #suggestions, #engines_msg, #corrections, #apis,
.infobox, #sidebar details {
  background: var(--pm-panel);
  border: 1px solid var(--pm-border-soft);
  border-radius: var(--pm-radius);
}
#sidebar summary, .sidebar-collapsible > summary { color: var(--pm-text); font-weight: 600; }
#sidebar a { color: var(--pm-green-2); }
.bar-chart-bar { background: var(--pm-green) !important; }
.bar-chart-graph { background: var(--pm-border-soft); border-radius: 4px; }

/* pagination / buttons */
#pagination input[type=submit], .page_with_header input[type=submit], input[type=submit], button.btn,
#apis input[type=submit] {
  background: var(--pm-panel); color: var(--pm-text);
  border: 1px solid var(--pm-border); border-radius: 10px; transition: all .15s;
}
#pagination input[type=submit]:hover, input[type=submit]:hover { border-color: var(--pm-green); color: var(--pm-green); }
#backToTop a { border-radius: 50%; }

/* preferences page */
.page_with_header, #main_preferences { color: var(--pm-text); }
table.table_engines, table { border-color: var(--pm-border-soft); }
select, input[type=text], input[type=search], input[type=password] {
  background: var(--pm-panel-2); color: var(--pm-text);
  border: 1px solid var(--pm-border); border-radius: 8px;
}
select:focus, input:focus { outline: 2px solid var(--pm-green); outline-offset: 1px; }

/* footer */
footer { color: var(--pm-muted); background: transparent; border-top: 1px solid var(--pm-border-soft); }
footer a { color: var(--pm-muted); }
footer a:hover { color: var(--pm-green); }

/* ---------- VPN toggle (injected by pm-theme.js into #links_on_top) ---------- */
#pm-vpn {
  display: inline-flex; align-items: center; gap: .55rem;
  padding: .32rem .45rem .32rem .8rem;
  border: 1px solid var(--pm-border); border-radius: 999px;
  background: var(--pm-panel); color: var(--pm-muted);
  font: inherit; font-size: .85rem; cursor: pointer;
  transition: border-color .15s, color .15s, background .15s;
}
#pm-vpn .pm-vpn-label::after { content: "VPN off"; }
#pm-vpn i { display: inline-block; font-style: normal; }
#pm-vpn .pm-vpn-track {
  width: 2.2rem; height: 1.2rem; border-radius: 999px; background: #3a4666;
  position: relative; transition: background .2s;
}
#pm-vpn .pm-vpn-track::after {
  content: ""; position: absolute; top: 2px; left: 2px; width: calc(1.2rem - 4px); height: calc(1.2rem - 4px);
  border-radius: 50%; background: #cfd6e6; transition: transform .2s, background .2s;
}
html.pm-vpn-on #pm-vpn { color: var(--pm-green); border-color: rgb(139 195 74 / 55%); background: var(--pm-green-dim); }
html.pm-vpn-on #pm-vpn .pm-vpn-label::after { content: "VPN on"; }
html.pm-vpn-on #pm-vpn .pm-vpn-track { background: var(--pm-green); }
html.pm-vpn-on #pm-vpn .pm-vpn-track::after { transform: translateX(1rem); background: #0f1629; }
#pm-vpn:focus-visible { outline: 2px solid var(--pm-green); outline-offset: 2px; }
/* thin green bar on the very top while routed through the VPN */
html.pm-vpn-on body::before {
  content: ""; position: fixed; inset: 0 0 auto 0; height: 3px; background: var(--pm-green); z-index: 9999;
  box-shadow: 0 0 14px var(--pm-green);
}
@media (max-width: 50em) { #links_on_top span { display: none; } }

/* fixes */
.search_box input:focus, .search_box input:focus-visible { outline: none; }
#search_logo { display: inline-flex; align-items: center; }
#search_logo .pm-brand { gap: .55rem; }
/* results page: crown only in the corner (the search box sits right beside it); wordmark is on the home page */
#search_logo .pm-crown { height: 2.1rem; }
#search_logo .pm-word { display: none; }
#sidebar-end-collapsible { border: 0; }
#sidebar { border: 0; }
@media (max-width: 50em) {
  .index h1 .pm-crown { height: 3rem; }
  .index h1 .pm-word { font-size: 2.1rem; }
  #main_index { margin-top: 14vh; }
  #pm-vpn { padding-left: .6rem; }
}
PM_EOF
sudo tee "$D/pm-theme.js" >/dev/null <<'PM_EOF'
/* PatchMon theme helper: VPN toggle in the top bar.
 * State lives in the cookie `pm_vpn` (1 = on). plugin.py reads it on every search. */
(function () {
  "use strict";
  var COOKIE = "pm_vpn";
  var root = document.documentElement;

  function isOn() { return document.cookie.split("; ").indexOf(COOKIE + "=1") !== -1; }
  function setOn(on) {
    document.cookie = COOKIE + "=" + (on ? "1" : "0") + "; path=/; max-age=31536000; SameSite=Lax" +
      (location.protocol === "https:" ? "; Secure" : "");
    root.classList.toggle("pm-vpn-on", on);
    var b = document.getElementById("pm-vpn");
    if (b) b.setAttribute("aria-checked", String(on));
  }

  function init() {
    root.classList.toggle("pm-vpn-on", isOn());
    var nav = document.getElementById("links_on_top");
    if (!nav || document.getElementById("pm-vpn")) return;
    var btn = document.createElement("button");
    btn.id = "pm-vpn"; btn.type = "button"; btn.setAttribute("role", "switch");
    btn.setAttribute("aria-checked", String(isOn()));
    btn.title = "Send searches through the VPN (gluetun)";
    btn.innerHTML = '<i class="pm-vpn-label"></i><i class="pm-vpn-track"></i>';
    btn.addEventListener("click", function () {
      setOn(!isOn());
      var q = document.getElementById("q");
      var form = document.getElementById("search");
      if (document.body.classList.contains("results_endpoint") && q && q.value && form) {
        form.requestSubmit ? form.requestSubmit() : form.submit();   // re-run current search
      }
    });
    nav.insertBefore(btn, nav.firstChild);
  }

  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", init);
  else init();
})();
PM_EOF
sudo chmod 644 "$D"/*; ls -l "$D"
