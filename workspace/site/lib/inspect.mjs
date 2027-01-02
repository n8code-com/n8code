import { createInspectCollector } from "./inspect-collect.mjs"
import { createReplayCollector } from "./inspect-replay.mjs"

export const INSPECT_SCRIPT_URL = "/__n8code/i.js"
export const INSPECT_REPLAY_SCRIPT_URL = "/__n8code/r.js"
export const INSPECT_COLLECT_PATH = "/__n8code/i/c"
export const INSPECT_REPLAY_PATH = "/__n8code/i/r"
export const INSPECT_DRAIN_PATH = "/__n8code/internal/drain"

/**
 * Site inspect/replay collector facade. The queues and live socket live in
 * inspect-collect.mjs and inspect-replay.mjs; this module validates config
 * wiring, injects the tag and serves the static scripts.
 */
export function createInspector({ getConfig, getInspectScript, getReplayScript, log }) {
  function inspectActive() {
    return Boolean(getConfig().inspect && getInspectScript())
  }

  function injectInspect(html) {
    if (!inspectActive()) return html
    if (html.includes("data-n8code-i")) return html
    const consent = getConfig().inspect.consentRequired ? ' data-consent="1"' : ""
    const replay = getConfig().inspect.replay ? ' data-replay="1"' : ""
    const tag = `<script src="${INSPECT_SCRIPT_URL}" defer data-n8code-i="1"${consent}${replay}></script>`
    const lower = html.toLowerCase()
    const bodyIndex = lower.lastIndexOf("</body>")
    if (bodyIndex >= 0) return html.slice(0, bodyIndex) + tag + html.slice(bodyIndex)
    const htmlIndex = lower.lastIndexOf("</html>")
    if (htmlIndex >= 0) return html.slice(0, htmlIndex) + tag + html.slice(htmlIndex)
    return html + tag
  }

  function sendInspectNotFound(res) {
    res.statusCode = 404
    res.setHeader("Content-Type", "text/plain; charset=utf-8")
    res.setHeader("Cache-Control", "no-store")
    res.end("Not found")
  }

  function handleInspectScript(res) {
    if (!inspectActive()) return sendInspectNotFound(res)
    res.statusCode = 200
    res.setHeader("Content-Type", "text/javascript; charset=utf-8")
    res.setHeader("Cache-Control", "public, max-age=300")
    res.setHeader("Content-Length", Buffer.byteLength(getInspectScript()))
    res.end(getInspectScript())
  }

  function replayActive() {
    return Boolean(inspectActive() && getConfig().inspect.replay && getReplayScript())
  }

  function handleInspectReplayScript(res) {
    if (!replayActive()) return sendInspectNotFound(res)
    res.statusCode = 200
    res.setHeader("Content-Type", "text/javascript; charset=utf-8")
    res.setHeader("Cache-Control", "public, max-age=300")
    res.setHeader("Content-Length", Buffer.byteLength(getReplayScript()))
    res.end(getReplayScript())
  }

  const replay = createReplayCollector({
    getConfig,
    replayActive,
    sendInspectNotFound,
    log,
  })
  const collect = createInspectCollector({
    getConfig,
    inspectActive,
    sendInspectNotFound,
    log,
    replay,
  })

  return {
    inspectActive,
    replayActive,
    injectInspect,
    handleInspectScript,
    handleInspectReplayScript,
    handleInspectCollect: collect.handleInspectCollect,
    handleInspectReplayCollect: replay.handleInspectReplayCollect,
    handleInspectDrain: collect.handleInspectDrain,
    flushInspect: collect.flushInspect,
    flushReplay: replay.flushReplay,
    connectInspectLive: replay.connectInspectLive,
    shutdownLive: replay.shutdownLive,
  }
}
