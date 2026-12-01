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
