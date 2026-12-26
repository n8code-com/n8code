/* N8 Code Sites inspect script.
 *
 * Served same-origin by the site runtime at /__n8code/i.js and injected into
 * HTML pages only when Inspect is enabled for the site. It records cookieless
 * page views (initial load and SPA route changes), client errors and Web
 * Vitals, and optionally loads the rrweb recorder from /__n8code/r.js for
 * owner-visible session replay. No cookies, no localStorage.
 */
(function () {
  var script = document.currentScript
  var tags
  if (!script) {
    tags = document.querySelectorAll("script[data-n8code-i]")
    script = tags[tags.length - 1]
  }
  if (!script || window.__n8codeInspectLoaded) return
  window.__n8codeInspectLoaded = true

  var consentRequired = script.getAttribute("data-consent") === "1"
  var replayEnabled = script.getAttribute("data-replay") === "1"
  var granted = !consentRequired
  var endpoint = "/__n8code/i/c"
  var replayEndpoint = "/__n8code/i/r"
  var queue = []
  var timer = null
  var lastPath = ""
  var sid = ""

  try {
    sid = sessionStorage.getItem("__n8code_sid") || ""
  } catch (_error) {
    sid = ""
  }
  if (!sid) {
    sid = Math.random().toString(36).slice(2, 10) + Date.now().toString(36)
    try {
      sessionStorage.setItem("__n8code_sid", sid)
    } catch (_error) {
      // Storage may be blocked; the session id just stays in memory.
    }
  }

  function flush() {
    if (!granted || queue.length === 0) return
    var payload = JSON.stringify({ v: 1, sid: sid, events: queue })
    queue = []
    try {
      if (
        navigator.sendBeacon &&
        navigator.sendBeacon(
          endpoint,
          new Blob([payload], { type: "text/plain;charset=UTF-8" }),
        )
      ) {
        return
      }
    } catch (_error) {
      // Fall through to fetch.
    }
    try {
      fetch(endpoint, {
        method: "POST",
        body: payload,
        headers: { "content-type": "text/plain;charset=UTF-8" },
        credentials: "omit",
        keepalive: true,
      }).catch(function () {})
    } catch (_error) {
      // Ignore network failures; telemetry is best-effort.
    }
  }

  function schedule() {
    if (timer) return
    timer = setTimeout(function () {
      timer = null
      flush()
    }, 4000)
  }

  function push(event) {
    queue.push(event)
    if (queue.length >= 30) flush()
    else schedule()
  }

  function cleanPath(value) {
    var path = String(value || "/")
    var cut = path.search(/[?#]/)
    if (cut >= 0) path = path.slice(0, cut)
    if (path.charAt(0) !== "/") path = "/" + path
    return path.slice(0, 500)
  }

  function currentPath() {
    return cleanPath(location.pathname)
  }

  function recordView(internal) {
    if (!granted) return
    var path = currentPath()
    if (path === lastPath) return
    var previous = lastPath
    lastPath = path
    var referrer = ""
    if (internal && previous) {
      referrer = ""
    } else if (!internal) {
      referrer = String(document.referrer || "").slice(0, 500)
    }
    push({
      type: "pv",
      path: path,
      title: String(document.title || "").slice(0, 200),
      ref: referrer,
      spa: internal ? 1 : 0,
      vw: window.innerWidth || 0,
      vh: window.innerHeight || 0,
      lang: String(navigator.language || "").slice(0, 16),
    })
  }

  // --- Errors ---------------------------------------------------------------

  var errorCounts = {}

  function reportError(kind, message, source, line, col, stack) {
    if (!granted) return
    var text = String(message || "").slice(0, 500)
    var key = kind + "|" + text.slice(0, 160)
    errorCounts[key] = (errorCounts[key] || 0) + 1
    if (errorCounts[key] > 10) return
    push({
      type: "err",
      kind: kind,
      message: text,
      source: String(source || "").slice(0, 500),
      line: Number(line) || 0,
      col: Number(col) || 0,
      stack: String(stack || "").slice(0, 2000),
      path: currentPath(),
    })
  }

  if (window.addEventListener) {
    window.addEventListener(
      "error",
      function (event) {
        var target = event.target
        var url = ""
        if (target && target !== window && (target.src || target.href)) {
          url = String(target.src || target.href)
          reportError(
            "resource",
            String(target.tagName || "resource") + " failed to load: " + url.slice(0, 300),
            url,
            0,
            0,
            "",
          )
          return
        }
        var error = event.error
        reportError(
          "js",
          event.message || (error && error.message) || "Script error",
          event.filename || (error && error.fileName) || "",
          event.lineno || 0,
          event.colno || 0,
          (error && error.stack) || "",
        )
      },
      true,
    )
    window.addEventListener("unhandledrejection", function (event) {
      var reason = event.reason
      var message =
        reason && reason.message ? reason.message : String(reason || "Unhandled rejection")
      reportError("promise", message, "", 0, 0, (reason && reason.stack) || "")
    })
  }

  // --- Web Vitals -----------------------------------------------------------

  var vitals = { LCP: 0, FCP: 0, CLS: 0, INP: 0, TTFB: -1 }

  function observeVitals() {
    var nav
    try {
      nav =
        window.performance &&
        performance.getEntriesByType &&
        performance.getEntriesByType("navigation")[0]
      if (nav && nav.responseStart > 0) {
        vitals.TTFB = Math.max(0, Math.round(nav.responseStart - nav.startTime))
      }
    } catch (_error) {
      // Navigation timing unavailable.
    }
    try {
      if (!window.PerformanceObserver) return
      new PerformanceObserver(function (list) {
        var entries = list.getEntries()
        if (entries.length) vitals.LCP = Math.round(entries[entries.length - 1].startTime)
      }).observe({ type: "largest-contentful-paint", buffered: true })
      new PerformanceObserver(function (list) {
        var entries = list.getEntries()
        var i
        for (i = 0; i < entries.length; i += 1) {
          if (entries[i].name === "first-contentful-paint") {
            vitals.FCP = Math.round(entries[i].startTime)
          }
        }
      }).observe({ type: "paint", buffered: true })
      new PerformanceObserver(function (list) {
        var entries = list.getEntries()
        var i
        for (i = 0; i < entries.length; i += 1) {
          if (!entries[i].hadRecentInput) vitals.CLS += entries[i].value
        }
      }).observe({ type: "layout-shift", buffered: true })
      try {
        new PerformanceObserver(function (list) {
          var entries = list.getEntries()
          var i
          var duration
          for (i = 0; i < entries.length; i += 1) {
            duration = entries[i].duration || 0
            if (entries[i].interactionId && duration > vitals.INP) {
              vitals.INP = Math.round(duration)
            }
          }
        }).observe({ type: "event", buffered: true, durationThreshold: 40 })
      } catch (_error) {
        // Event Timing unavailable.
      }
    } catch (_error) {
      // PerformanceObserver unavailable.
    }
  }

  function sendVitals() {
    if (!granted) return
    var path = currentPath()
    var any = false
    if (vitals.LCP > 0) {
      push({ type: "vital", metric: "LCP", value: vitals.LCP, path: path })
      any = true
    }
    if (vitals.FCP > 0) {
      push({ type: "vital", metric: "FCP", value: vitals.FCP, path: path })
      any = true
    }
    if (vitals.CLS > 0) {
      push({ type: "vital", metric: "CLS", value: Math.round(vitals.CLS * 1000), path: path })
      any = true
    }
    if (vitals.INP > 0) {
      push({ type: "vital", metric: "INP", value: vitals.INP, path: path })
      any = true
    }
    if (vitals.TTFB >= 0) {
      push({ type: "vital", metric: "TTFB", value: vitals.TTFB, path: path })
      any = true
    }
    if (any) {
      vitals.LCP = 0
      vitals.FCP = 0
      vitals.CLS = 0
      vitals.INP = 0
    }
  }

  // --- Session replay (rrweb, loaded lazily when replay is enabled) ---------

  var replayStarted = false
  var replayLoading = false
  var replayQueue = []
  var replayBytes = 0
  var replayTimer = null
  var REPLAY_MAX_BUFFER = 300000

  function flushReplay() {
    if (replayQueue.length === 0) return
    var payload = JSON.stringify({ sid: sid, path: currentPath(), events: replayQueue })
    replayQueue = []
    replayBytes = 0
    if (payload.length > 400000) return
    try {
      if (
        document.visibilityState === "hidden" &&
        navigator.sendBeacon &&
        navigator.sendBeacon(
          replayEndpoint,
          new Blob([payload], { type: "text/plain;charset=UTF-8" }),
        )
      ) {
        return
      }
    } catch (_error) {
      // Fall through to fetch.
    }
    try {
      fetch(replayEndpoint, {
        method: "POST",
        body: payload,
        headers: { "content-type": "text/plain;charset=UTF-8" },
        credentials: "omit",
      }).catch(function () {})
    } catch (_error) {
      // Best-effort replay upload.
    }
  }

  function scheduleReplay() {
    if (replayTimer) return
    replayTimer = setTimeout(function () {
      replayTimer = null
      flushReplay()
    }, 2000)
  }

  function beginRecord() {
    if (replayStarted || !granted || !window.rrweb || typeof window.rrweb.record !== "function") {
      return
    }
    replayStarted = true
    try {
      window.rrweb.record({
        emit: function (event) {
          if (!granted) return
          var size = 1000
          try {
            size = JSON.stringify(event).length
          } catch (_error) {
            size = 1000
          }
          if (size > 500000) return
          if (replayBytes + size > REPLAY_MAX_BUFFER) flushReplay()
          replayQueue.push(event)
          replayBytes += size
          if (replayQueue.length >= 25 || replayBytes >= 60000) flushReplay()
          else scheduleReplay()
        },
        maskAllInputs: true,
        maskTextSelector: "[data-n8code-private]",
        blockSelector: "[data-n8code-private], input[type=password]",
        recordCanvas: false,
        collectFonts: false,
        inlineStylesheet: true,
        sampling: { mousemove: 50, mouselag: 500, scroll: 150, media: 800, input: "last" },
      })
    } catch (_error) {
      replayStarted = false
    }
  }

  function startReplay() {
    if (!replayEnabled || replayStarted || replayLoading || !granted) return
    if (window.rrweb && typeof window.rrweb.record === "function") {
      beginRecord()
      return
    }
    if (document.querySelector("script[data-n8code-replay-src]")) return
    replayLoading = true
    var element = document.createElement("script")
    element.src = "/__n8code/r.js"
    element.async = true
    element.setAttribute("data-n8code-replay-src", "1")
    element.onload = function () {
      replayLoading = false
      beginRecord()
    }
    element.onerror = function () {
      replayLoading = false
    }
    ;(document.head || document.documentElement).appendChild(element)
  }

  // --- Navigation -----------------------------------------------------------

  var lastUrl = location.href

  function onRouteChange() {
    if (location.href === lastUrl) return
    lastUrl = location.href
    if (!granted) return
    sendVitals()
    recordView(true)
  }

  function installNavigationHooks() {
    var wrap = function (name) {
      var original = history[name]
      if (typeof original !== "function") return
      history[name] = function () {
        var result = original.apply(this, arguments)
        setTimeout(onRouteChange, 0)
        return result
      }
    }
    try {
      wrap("pushState")
      wrap("replaceState")
    } catch (_error) {
      // History may be non-writable in exotic embeds.
    }
    window.addEventListener("popstate", function () {
      setTimeout(onRouteChange, 0)
    })
  }

  function start() {
    installNavigationHooks()
    recordView(false)
    startReplay()
  }

  window.n8codeInspect = {
    consent: function (value) {
      if (value === true) {
        if (granted) return
        granted = true
        lastPath = ""
        lastUrl = location.href
        start()
      } else if (value === false) {
        granted = false
        queue = []
        replayQueue = []
        replayBytes = 0
      }
    },
    track: function (name, props) {
      if (!granted || !name) return
      push({
        type: "event",
        name: String(name).slice(0, 100),
        props:
          props && typeof props === "object" ? JSON.stringify(props).slice(0, 1000) : "",
        path: currentPath(),
      })
    },
  }

  observeVitals()
  if (granted) start()

  document.addEventListener("visibilitychange", function () {
    if (document.visibilityState === "hidden") {
      sendVitals()
      flush()
      flushReplay()
    }
  })
  window.addEventListener("pagehide", function () {
    sendVitals()
    flush()
    flushReplay()
  })
})()
