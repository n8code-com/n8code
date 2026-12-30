async function main() {
  const args = parseArgs(process.argv.slice(2))
  const command = args._[0] || "help"
  // A broken history store must not prevent file saves: `save` records
  // snapshots best-effort and still writes the workspace file below.
  try {
    ensureRoot()
  } catch {
    // Commands that need history will report their own error/warning.
  }

  switch (command) {
    case "version":
    case "probe":
      return commandVersion()
    case "save":
      return commandSave(args)
    case "record":
      return commandRecord(args)
    case "delete":
      return commandDelete(args)
    case "rename":
      return commandRename(args)
    case "list":
      return commandList(args)
    case "recent":
      return commandRecent(args)
    case "diff":
      return commandDiff(args)
    case "restore":
      return commandRestore(args)
    case "forget":
      return commandForget(args)
    case "clear":
      return commandClear(args)
    case "config":
      return commandConfig()
    case "config-set":
      return commandConfigSet(args)
    case "watch":
      commandWatch()
      // The watcher owns the process lifetime; resolve only on SIGTERM.
      return new Promise(() => {})
    default:
      return {
        ok: true,
        version: VERSION,
        usage: [
          "save --path <rel> --source <source>  (content on stdin)",
          "record --path <rel> [--source watch] [--kind external]",
          "delete --path <rel> [--source explorer]",
          "rename --from <rel> --to <rel>",
          "list --path <rel> [--limit n]",
          "recent [--prefix project] [--limit n]",
          "diff --path <rel> --entry <id>",
          "restore --path <rel> --entry <id>",
          "forget --path <rel> --entry <id>",
          "clear [--path <rel>] [--prefix project]",
          "config | config-set --json <json>",
          "watch",
        ],
      }
  }
}

main()
  .then((result) => {
    process.stdout.write(`${JSON.stringify(result)}\n`)
    process.exitCode = 0
  })
  .catch((error) => {
    process.stderr.write(
      `${JSON.stringify({
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      })}\n`,
    )
    process.exitCode = 1
  })
