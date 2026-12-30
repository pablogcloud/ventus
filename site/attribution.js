/* Ventus attribution — no cookies, no third party, no personal data.
 *
 * The problem this solves: checkout happens on buy.stripe.com, so by the time
 * a buyer returns to the receipt page the referrer is Stripe, not the ad. Every
 * sale would attribute to "Stripe / referral" and the campaign that paid for
 * it would be invisible.
 *
 * So: remember where this visit came from, and hand that to Stripe at click
 * time as client_reference_id. Stripe then records the campaign against the
 * payment itself, which makes Stripe — not an analytics script — the source of
 * truth for "which ad produced this sale".
 *
 * Stored in sessionStorage, not a cookie: it dies with the tab, is never sent
 * anywhere except as that one field on a checkout the user is deliberately
 * starting, and cannot follow anyone across sites.
 */
(function () {
  "use strict";

  var KEY = "ventus_src";
  // Stripe allows [A-Za-z0-9_-], 200 chars. Anything else is dropped.
  var SAFE = /[^A-Za-z0-9_-]/g;

  function clean(v, max) {
    return String(v || "").replace(SAFE, "").slice(0, max || 40);
  }

  function capture() {
    try {
      if (sessionStorage.getItem(KEY)) return; // first touch wins

      var q = new URLSearchParams(location.search);
      var src = clean(q.get("utm_source"));
      var med = clean(q.get("utm_medium"));
      var cmp = clean(q.get("utm_campaign"));

      if (!src && document.referrer) {
        try {
          var h = new URL(document.referrer).hostname;
          if (h && h !== location.hostname) {
            src = clean(h.replace(/^www\./, "").replace(/\./g, "-"));
            med = med || "referral";
          }
        } catch (e) { /* malformed referrer: ignore */ }
      }
      if (!src) { src = "direct"; }

      var parts = ["s-" + src];
      if (med) parts.push("m-" + med);
      if (cmp) parts.push("c-" + cmp);
      sessionStorage.setItem(KEY, parts.join("__").slice(0, 190));
    } catch (e) { /* private mode / storage disabled: attribution is optional */ }
  }

  // Delegated, so it survives the page's runtime re-rendering its DOM.
  function onClick(e) {
    var a = e.target && e.target.closest && e.target.closest('a[href*="buy.stripe.com"]');
    if (!a) return;
    try {
      var ref = sessionStorage.getItem(KEY);
      if (!ref) return;
      var u = new URL(a.href);
      if (u.searchParams.get("client_reference_id")) return;
      u.searchParams.set("client_reference_id", ref);
      a.href = u.toString();
    } catch (e2) { /* never block the sale over analytics */ }
  }

  capture();
  document.addEventListener("click", onClick, true);
})();
