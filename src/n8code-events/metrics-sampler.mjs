function createWorkspaceMetricsSampler(options) {
  const hostname = os.hostname()
  const kernel = os.release()
  const cpuModel = readCpuModel()
  const metaCache = new Map()
  let running = false
  let timer = null
  let previousCpu = null
  let previousProcs = new Map()
  let previousAt = 0
  let sampleCount = 0
  let cachedDisk

  const clearTimer = () => {
    if (timer) clearTimeout(timer)
    timer = null
  }

  const schedule = (delay) => {
    if (!running) return
    clearTimer()
    timer = setTimeout(() => {
      timer = null
      if (!running) return
      try {
        sample()
      } catch (error) {
        logError(error)
      }
      schedule(METRICS_INTERVAL_MS)
    }, delay)
    timer.unref?.()
  }

  const sample = () => {
    const now = Date.now()
    const cpuNow = readCpuStats()
    const procsNow = readProcessSnapshot()
    // Hide the broker process itself from the process table (the old API
    // sampler excluded its own shell for the same reason).
    procsNow.delete(process.pid)
    const elapsedMs = Math.max(1, now - previousAt)
    const windowSec = elapsedMs / 1000
    const memory = {
      ...memoryMetrics(readMeminfo()),
      ...readCgroupMemory(),
    }
    const uptimeSec = os.uptime()
    if (sampleCount % DISK_EVERY_SAMPLES === 0) cachedDisk = readDiskMetrics()
    sampleCount += 1
    const processes = buildProcesses(
      previousProcs,
      procsNow,
      metaCache,
      windowSec,
      memory.totalKb,
      uptimeSec,
    )
    const metrics = {
      // Stamped by the API relay / Electron main, which know the workspace id.
      workspaceId: "",
      sampledAt: new Date(now).toISOString(),
      sampleMs: elapsedMs,
      hostname,
      kernel,
      uptimeSec: Math.round(uptimeSec),
      loadAvg: os.loadavg().slice(0, 3),
      cpu: cpuMetrics(previousCpu ?? cpuNow, cpuNow, cpuModel),
      memory,
      tasks: taskCounts(procsNow),
      ...(cachedDisk ? { disk: cachedDisk } : {}),
      processes: processes.slice(0, PROCESS_LIMIT),
      containers: containerList(processes),
    }
    previousCpu = cpuNow
    previousProcs = procsNow
    previousAt = now
    options.onSample(metrics)
  }

  return {
    start() {
      if (running) return
      running = true
      sampleCount = 0
      cachedDisk = undefined
      metaCache.clear()
      previousCpu = readCpuStats()
      previousProcs = readProcessSnapshot()
      previousProcs.delete(process.pid)
      previousAt = Date.now()
      schedule(FIRST_METRICS_DELAY_MS)
    },
    stop() {
      running = false
      clearTimer()
      previousCpu = null
      previousProcs = new Map()
      metaCache.clear()
    },
  }
}
