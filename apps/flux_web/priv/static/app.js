// Connect the LiveView socket. Phoenix + LiveView are loaded as classic scripts
// (UMD globals) in the root layout, so no bundler is needed for this first cut.
// NOTE: the browser live-update path is pending real-browser validation; the
// server-side dashboard (render + refresh) is unit-tested.
(function () {
  var meta = document.querySelector("meta[name='csrf-token']");
  var csrfToken = meta && meta.getAttribute("content");
  var LV = window.LiveView || window.phoenix_live_view;
  if (!window.Phoenix || !LV) return;
  var liveSocket = new LV.LiveSocket("/live", window.Phoenix.Socket, {
    params: { _csrf_token: csrfToken }
  });
  liveSocket.connect();
  window.liveSocket = liveSocket;
})();
