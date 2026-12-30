// Counts visits to Quill's public page and clicks on its buttons with PostHog (#29), so we can see how many
// people come, where from, and how many go on to install. Same setup as Screensun's page; the app itself sends
// nothing.
//
// Privacy: no cookies and nothing in local or session storage (cookieless mode, so PostHog counts visitors with a
// daily hash on its servers and drops the IP address), no session recording, heatmaps or surveys, no person
// profiles. Browsers that send Do Not Track or Global Privacy Control are not counted at all.
// The key below is PostHog's public project key, meant to be in web pages. Events carry app=quill because the
// PostHog project is shared with other apps. Add ?internal=1 to a page's address to mark your own test visit, so the
// dashboard (which filters test accounts) leaves it out. A test visit is also sent from automated browsers, which
// PostHog otherwise skips as bots, so the counter can be checked end to end.
(function () {
  "use strict";
  const POSTHOG_KEY = "phc_pUcGHm8yioPyG2czFNvdzrdzjDLiNH7gNezFtiGmTp9b";
  const POSTHOG_HOST = "https://us.i.posthog.com";
  const REPO = "/gadots/quill";

  const internal = new URLSearchParams(location.search).get("internal") === "1";
  const optedOut = navigator.doNotTrack === "1" || window.doNotTrack === "1" || navigator.globalPrivacyControl === true;
  if (optedOut && !internal) return;

  // PostHog's own loader: queues calls until array.js arrives from its asset host.
  !function(t,e){var o,n,p,r;e.__SV||(window.posthog && window.posthog.__loaded)||(window.posthog=e,e._i=[],e.init=function(i,s,a){function g(t,e){var o=e.split(".");2==o.length&&(t=t[o[0]],e=o[1]),t[e]=function(){t.push([e].concat(Array.prototype.slice.call(arguments,0)))}}p||((p=t.createElement("script")).type="text/javascript",p.crossOrigin="anonymous",p.async=!0,p.src=s.api_host.replace(".i.posthog.com","-assets.i.posthog.com")+"/static/array.js",p.onerror=function(){p=null},(r=t.getElementsByTagName("script")[0]).parentNode.insertBefore(p,r));var u=e;for(void 0!==a?u=e[a]=[]:a="posthog",u.people=u.people||[],Object.defineProperty(u,"toString",{configurable:!0,enumerable:!0,writable:!0,value:function(t){var e="posthog";return"posthog"!==a&&(e+="."+a),t||(e+=" (stub)"),e}}),Object.defineProperty(u.people,"toString",{configurable:!0,enumerable:!0,writable:!0,value:function(){return u.toString(1)+".people (stub)"}}),o="init capture register register_once register_for_session unregister unregister_for_session getFeatureFlag getFeatureFlagResult isFeatureEnabled reloadFeatureFlags updateEarlyAccessFeatureEnrollment getEarlyAccessFeatures on onFeatureFlags onSessionId getSurveys getActiveMatchingSurveys renderSurvey canRenderSurvey getNextSurveyStep identify setPersonProperties group resetGroups setPersonPropertiesForFlags resetPersonPropertiesForFlags setGroupPropertiesForFlags resetGroupPropertiesForFlags reset get_distinct_id getGroups get_session_id get_session_replay_url alias set_config startSessionRecording stopSessionRecording sessionRecordingStarted captureException loadToolbar get_property getSessionProperty createPersonProfile opt_in_capturing opt_out_capturing has_opted_in_capturing has_opted_out_capturing clear_opt_in_out_capturing debug".split(" "),n=0;n<o.length;n++)g(u,o[n]);e._i.push([i,s,a])},e.__SV=1)}(document,window.posthog||[]);

  const isMac = /Macintosh/.test(navigator.userAgent) && !(navigator.maxTouchPoints > 1);

  window.posthog.init(POSTHOG_KEY, {
    api_host: POSTHOG_HOST,
    defaults: "2026-08-30",
    cookieless_mode: "always",
    person_profiles: "never",
    disable_session_recording: true,
    enable_recording_console_log: false,
    enable_heatmaps: false,
    capture_dead_clicks: false,
    disable_surveys: true,
    opt_out_useragent_filter: internal,
    before_send: event => {
      if (event) {
        event.properties.app = "quill";
        if (internal) event.properties.internal = true;
      }
      return event;
    },
  });

  // Which link was clicked: the newest release (the file itself), the code on GitHub, or the install guide.
  function kindOf(a) {
    let url;
    try { url = new URL(a.href, location.href); } catch (e) { return null; }
    if (url.host === "github.com" && url.pathname === REPO + "/releases/latest") return "download_clicked";
    if (url.host === "github.com" && (url.pathname === REPO || url.pathname === REPO + "/")) return "github_clicked";
    if (url.host === location.host && /\/install\/$/.test(url.pathname)) return "install_guide_clicked";
    return null;
  }
  function send(name, button) {
    // A link may leave the page, so the event goes out right away with sendBeacon, which survives the navigation.
    window.posthog.capture(name, { button: button || null, page: location.pathname, is_mac: isMac },
      { send_instantly: true, transport: "sendBeacon" });
  }
  function onClick(e) {
    const a = e.target && e.target.closest ? e.target.closest("a[href]") : null;
    const name = a && kindOf(a);
    if (name) send(name, a.id);
  }
  document.addEventListener("click", onClick, true);
  document.addEventListener("auxclick", onClick, true);
  // The install guide's Copy button: the step that matters most, since the install is one line in Terminal.
  document.addEventListener("quill:copied", e => send("install_command_copied", e.detail && e.detail.button));
})();
