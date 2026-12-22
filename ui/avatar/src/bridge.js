// Host adapter: one page, two hosts.
//
// - The web UI embeds this page in a same-origin <iframe> and talks
//   postMessage: it sends {type: "asuna-avatar", method, args} and the page
//   replies with the plain message objects ({type: "ready"}, ...). Messages
//   are only accepted from location.origin (see parseHostMessage in pure.js).
// - The Android WebView injects an AsunaHost JavaScript channel; the page
//   replies by posting JSON strings to it. The host calls methods directly
//   via runJavaScript, so there is no inbound channel to parse.
import { parseHostMessage } from "./pure.js";

export function createBridge(win = window) {
  function hasChannel() {
    return typeof win.AsunaHost !== "undefined" && win.AsunaHost != null;
  }

  // Page -> host. The channel wins when both exist: inside the Android
  // WebView there is no iframe parent to post to, and inside the web UI
  // there is no AsunaHost.
  function post(message) {
    if (hasChannel()) {
      win.AsunaHost.postMessage(JSON.stringify(message));
    } else if (win.parent && win.parent !== win) {
      win.parent.postMessage(message, win.location.origin);
    }
  }

  // Host -> page, for the iframe transport only.
  function listen(handler) {
    win.addEventListener("message", (event) => {
      const parsed = parseHostMessage(event.data, event.origin, win.location.origin);
      if (parsed) handler(parsed.method, parsed.args);
    });
  }

  return { post, listen, hasChannel };
}
