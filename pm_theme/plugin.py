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
