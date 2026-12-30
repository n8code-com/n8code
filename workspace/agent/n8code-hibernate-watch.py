#!/usr/bin/env python3
"""Preflight and temporary detach/restore of CRIU-incompatible inotify watches.

CRIU can dump inotify watches on filesystems that can open their file handles
(ext4 volumes such as /home/dev). Docker mounts the container root as overlay2
without nfs_export=on/index=on; watches on that overlay root make the whole
workspace checkpoint fail with "fsnotify: Can't dump that handle".

Modes:
  preflight  Report processes holding inotify watches on the overlay root.
  detach     Temporarily remove only those watches from the owning processes
             and persist pid/fd/wd/path/mask to the workspace home volume.
  restore    Re-add the persisted watches after a checkpoint restore (or after a
             failed hibernate) preserving watch descriptor numbers.

The script only prints one line prefixed with N8CODE_HIBERNATE_WATCH: containing
JSON. It runs as root inside the workspace container.
"""

import ctypes
import errno
import glob
import json
import os
import stat
import sys
import time

STATE_PATH = "/home/dev/.local/state/n8code/hibernate-watches.json"
MARKER = "N8CODE_HIBERNATE_WATCH:"
IN_ALL_EVENTS = 0xFFF
INOTIFY_IOC_SETNEXTWD = 0x40044900

SYS_PIDFD_OPEN = 434
SYS_PIDFD_GETFD = 438

_libc = ctypes.CDLL("libc.so.6", use_errno=True)
_libc.syscall.restype = ctypes.c_long
_libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
_libc.inotify_add_watch.restype = ctypes.c_int
_libc.inotify_rm_watch.argtypes = [ctypes.c_int, ctypes.c_int]
_libc.inotify_rm_watch.restype = ctypes.c_int
_libc.ioctl.restype = ctypes.c_int


def emit(payload):
    print(MARKER + json.dumps(payload, separators=(",", ":")))


def read_text(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return None


def root_overlay_info():
    """Return the root overlay device and whether its handles are exportable."""
    text = read_text("/proc/self/mountinfo")
    if not text:
        return None
    for line in text.splitlines():
        if " - " not in line:
            continue
        left, right = line.split(" - ", 1)
        lparts = left.split()
        rparts = right.split()
        if len(lparts) < 6 or not rparts:
            continue
        if lparts[4] != "/":
            continue
        fstype = rparts[0]
        if fstype != "overlay":
            return None
        try:
            major_text, minor_text = lparts[2].split(":", 1)
            major = int(major_text)
            minor = int(minor_text)
        except (ValueError, IndexError):
            return None
        sdev = (major << 20) | minor
        mount_opts = {part for part in lparts[5].split(",") if part}
        super_opts = {
            part for part in (rparts[2].split(",") if len(rparts) > 2 else []) if part
        }
        opts = mount_opts | super_opts
        exportable = bool(opts & {"nfs_export=on", "nfs_export=1"}) and bool(
            opts & {"index=on", "index=1"}
        )
        return {
            "sdev": sdev,
            "device": f"{major}:{minor}",
            "exportable": exportable,
        }
    return None


def parse_watches(text):
    watches = []
    if not text:
        return watches
    for line in text.splitlines():
        if not line.startswith("inotify wd:"):
            continue
        values = {}
        for token in line.split()[1:]:
            if ":" not in token:
                continue
            key, value = token.split(":", 1)
            values[key] = value
        try:
            watches.append(
                {
                    "wd": int(values["wd"], 16),
                    "ino": int(values["ino"], 16),
                    "sdev": int(values["sdev"], 16),
                    "mask": int(values["mask"], 16),
                }
            )
        except (KeyError, ValueError):
            continue
    return watches


def process_info(pid):
    comm = (read_text(f"/proc/{pid}/comm") or "").strip()
    raw_cmdline = read_text(f"/proc/{pid}/cmdline") or ""
    cmdline = " ".join(part for part in raw_cmdline.split("\x00") if part).strip()
    try:
        cwd = os.readlink(f"/proc/{pid}/cwd")
    except OSError:
        cwd = ""
    return {
        "process": comm or f"pid {pid}",
        "command": cmdline[:400],
        "cwd": cwd,
    }


def watch_targets(pid, root_sdev):
    """Return [(fd, watch)] for inotify watches on the root overlay device."""
    targets = []
    for fdinfo_path in glob.glob(f"/proc/{pid}/fdinfo/*"):
        text = read_text(fdinfo_path)
        if not text or "inotify wd:" not in text:
            continue
        try:
            fd = int(os.path.basename(fdinfo_path))
        except ValueError:
            continue
        for watch in parse_watches(text):
            if watch["sdev"] != root_sdev:
                continue
            targets.append((fd, watch))
    return targets


def top_level_paths(root_sdev, inodes):
    """Cheap path hints for common root-level watches (/, /home, /etc, ...)."""
    if not inodes:
        return {}
    found = {}
    try:
        root_stat = os.lstat("/")
        if root_stat.st_dev == root_sdev and root_stat.st_ino in inodes:
            found[root_stat.st_ino] = "/"
    except OSError:
        pass
    try:
        entries = list(os.scandir("/"))
    except OSError:
        entries = []
    for entry in entries:
        try:
            entry_stat = entry.stat(follow_symlinks=False)
        except OSError:
            continue
        if entry_stat.st_dev == root_sdev and entry_stat.st_ino in inodes:
            found[entry_stat.st_ino] = entry.path
    return found


def collect_blockers(root_sdev):
    """Scan all container processes for inotify watches on the overlay root."""
    by_pid = {}
    for proc_path in glob.glob("/proc/[0-9]*"):
        try:
            pid = int(os.path.basename(proc_path))
        except ValueError:
            continue
        targets = watch_targets(pid, root_sdev)
        if not targets:
            continue
        by_pid.setdefault(pid, []).extend(targets)

    inodes = {watch["ino"] for entries in by_pid.values() for _, watch in entries}
    hints = top_level_paths(root_sdev, inodes)

    blockers = []
    total = 0
    for pid in sorted(by_pid):
        entries = by_pid[pid]
        info = process_info(pid)
        paths = sorted(
            {hints.get(watch["ino"], "") for _, watch in entries if watch["ino"] in hints}
        )
        by_fd = {}
        for fd, watch in entries:
            by_fd.setdefault(fd, []).append(watch["ino"])
        blockers.append(
            {
                "pid": pid,
                **info,
                "watchCount": len(entries),
                "paths": paths,
                "fds": [
                    {"fd": fd, "watches": len(inodes_for_fd)}
                    for fd, inodes_for_fd in sorted(by_fd.items())
                ],
            }
        )
        total += len(entries)
    return blockers, total


def resolve_overlay_paths(root_sdev, target_inodes):
    """Resolve each watched inode on the root overlay to a container path."""
    remaining = set(target_inodes)
    found = {}
    if not remaining:
        return found
    try:
        root_stat = os.lstat("/")
        if root_stat.st_dev == root_sdev and root_stat.st_ino in remaining:
            found[root_stat.st_ino] = "/"
            remaining.discard(root_stat.st_ino)
    except OSError:
        pass
    stack = ["/"]
    while stack and remaining:
        current = stack.pop()
        try:
            entries = list(os.scandir(current))
        except OSError:
            continue
        for entry in entries:
            try:
                entry_stat = entry.stat(follow_symlinks=False)
            except OSError:
                continue
            if entry_stat.st_dev != root_sdev:
                continue
            if entry_stat.st_ino in remaining:
                found[entry_stat.st_ino] = entry.path
                remaining.discard(entry_stat.st_ino)
                if not remaining:
                    break
            if stat.S_ISDIR(entry_stat.st_mode):
                stack.append(entry.path)
    return found


def pidfd_open(pid):
    fd = _libc.syscall(
        ctypes.c_long(SYS_PIDFD_OPEN), ctypes.c_long(pid), ctypes.c_long(0)
    )
    if fd < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    return int(fd)


def pidfd_getfd(pidfd, target_fd):
    fd = _libc.syscall(
        ctypes.c_long(SYS_PIDFD_GETFD),
        ctypes.c_long(pidfd),
        ctypes.c_long(target_fd),
        ctypes.c_long(0),
    )
    if fd < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    return int(fd)


def set_next_wd(fd, wd):
    result = _libc.ioctl(
        ctypes.c_int(fd),
        ctypes.c_ulong(INOTIFY_IOC_SETNEXTWD),
        ctypes.c_long(wd),
    )
    if result < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))


def add_watch(fd, path, mask):
    result = _libc.inotify_add_watch(fd, os.fsencode(path), ctypes.c_uint32(mask))
    if result < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    return int(result)


def remove_watch(fd, wd):
    result = _libc.inotify_rm_watch(fd, wd)
    if result < 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))


def write_state(records):
    directory = os.path.dirname(STATE_PATH)
    os.makedirs(directory, exist_ok=True, mode=0o700)
    payload = {
        "version": 1,
        "createdAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "watches": records,
    }
    tmp = STATE_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(payload, handle, separators=(",", ":"))
    os.chmod(tmp, 0o600)
    os.replace(tmp, STATE_PATH)


def read_state():
    text = read_text(STATE_PATH)
    if not text:
        return None
    try:
        parsed = json.loads(text)
    except json.JSONDecodeError:
        return None
    watches = parsed.get("watches") if isinstance(parsed, dict) else None
    if not isinstance(watches, list):
        return None
    return watches


def remove_state():
    try:
        os.unlink(STATE_PATH)
    except FileNotFoundError:
        pass


def do_preflight():
    overlay = root_overlay_info()
    if not overlay or overlay["exportable"]:
        emit(
            {
                "ok": True,
                "safe": True,
                "blockers": [],
                "watchCount": 0,
                "rootDevice": overlay["device"] if overlay else None,
                "rootExportable": bool(overlay and overlay["exportable"]),
            }
        )
        return
    blockers, total = collect_blockers(overlay["sdev"])
    emit(
        {
            "ok": True,
            "safe": len(blockers) == 0,
            "blockers": blockers,
            "watchCount": total,
            "rootDevice": overlay["device"],
            "rootExportable": False,
        }
    )


def do_detach():
    overlay = root_overlay_info()
    if not overlay or overlay["exportable"]:
        emit({"ok": True, "detached": 0, "stateFile": STATE_PATH})
        return
    blockers, _ = collect_blockers(overlay["sdev"])
    if not blockers:
        emit({"ok": True, "detached": 0, "stateFile": STATE_PATH})
        return

    # Build and validate the whole plan before touching any process.
    plan = []
    all_inodes = set()
    for proc_path in glob.glob("/proc/[0-9]*"):
        try:
            pid = int(os.path.basename(proc_path))
        except ValueError:
            continue
        for fd, watch in watch_targets(pid, overlay["sdev"]):
            plan.append((pid, fd, watch))
            all_inodes.add(watch["ino"])
    paths = resolve_overlay_paths(overlay["sdev"], all_inodes)
    missing = sorted(all_inodes - set(paths))
    if missing:
        emit(
            {
                "ok": False,
                "detached": 0,
                "error": "Could not resolve watched overlay path(s): "
                + ", ".join(hex(ino) for ino in missing[:4]),
            }
        )
        return

    records = [
        {
            "pid": pid,
            "fd": fd,
            "wd": watch["wd"],
            "ino": watch["ino"],
            "path": paths[watch["ino"]],
            "mask": watch["mask"] & IN_ALL_EVENTS,
        }
        for pid, fd, watch in plan
    ]
    # Open the duplicated inotify fds first so rm_watch failures can roll back.
    handles = {}
    removed = []
    try:
        for record in records:
            key = (record["pid"], record["fd"])
            if key not in handles:
                pidfd = pidfd_open(record["pid"])
                try:
                    dupfd = pidfd_getfd(pidfd, record["fd"])
                except Exception:
                    os.close(pidfd)
                    raise
                handles[key] = (pidfd, dupfd)
            _, dupfd = handles[key]
            remove_watch(dupfd, record["wd"])
            removed.append(record)
        write_state(records)
        emit(
            {
                "ok": True,
                "detached": len(removed),
                "watchCount": len(removed),
                "stateFile": STATE_PATH,
            }
        )
    except Exception as exc:  # restore anything already removed before failing
        rollback_errors = []
        for record in reversed(removed):
            key = (record["pid"], record["fd"])
            handle = handles.get(key)
            if not handle:
                continue
            _, dupfd = handle
            try:
                set_next_wd(dupfd, record["wd"])
                add_watch(dupfd, record["path"], record["mask"])
            except Exception as rollback_exc:
                rollback_errors.append(str(rollback_exc))
        remove_state()
        message = str(exc)
        if rollback_errors:
            message += " (rollback errors: " + "; ".join(rollback_errors[:2]) + ")"
        emit({"ok": False, "detached": 0, "error": message})
    finally:
        for pidfd, dupfd in handles.values():
            try:
                os.close(dupfd)
            except OSError:
                pass
            try:
                os.close(pidfd)
            except OSError:
                pass


def do_restore():
    records = read_state()
    if records is None:
        emit({"ok": True, "restored": 0, "failed": [], "skipped": 0})
        return
    by_handle = {}
    for record in records:
        if not isinstance(record, dict):
            continue
        try:
            key = (int(record["pid"]), int(record["fd"]))
        except (KeyError, TypeError, ValueError):
            continue
        by_handle.setdefault(key, []).append(record)

    restored = 0
    skipped = 0
    failed = []
    for (pid, fd), entries in by_handle.items():
        if not os.path.isdir(f"/proc/{pid}"):
            skipped += len(entries)
            continue
        pidfd = None
        dupfd = None
        try:
            pidfd = pidfd_open(pid)
            dupfd = pidfd_getfd(pidfd, fd)
        except Exception as exc:
            for record in entries:
                failed.append(
                    {
                        "pid": pid,
                        "fd": fd,
                        "wd": record.get("wd"),
                        "path": record.get("path"),
                        "error": str(exc),
                    }
                )
            if dupfd is not None:
                os.close(dupfd)
            if pidfd is not None:
                os.close(pidfd)
            continue
        for record in sorted(entries, key=lambda item: int(item.get("wd", 0))):
            wd = int(record["wd"])
            path = str(record["path"])
            mask = int(record.get("mask", IN_ALL_EVENTS)) & IN_ALL_EVENTS
            try:
                set_next_wd(dupfd, wd)
                got = add_watch(dupfd, path, mask)
                if got != wd:
                    try:
                        remove_watch(dupfd, got)
                    except OSError:
                        pass
                    raise OSError(
                        errno.EINVAL,
                        f"watch descriptor {got} does not match restored {wd}",
                    )
                restored += 1
            except Exception as exc:
                failed.append(
                    {
                        "pid": pid,
                        "fd": fd,
                        "wd": wd,
                        "path": path,
                        "error": str(exc),
                    }
                )
        try:
            os.close(dupfd)
        except OSError:
            pass
        try:
            os.close(pidfd)
        except OSError:
            pass
    remove_state()
    emit(
        {
            "ok": True,
            "restored": restored,
            "failed": failed,
            "skipped": skipped,
        }
    )


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else "preflight"
    try:
        if mode == "preflight":
            do_preflight()
        elif mode == "detach":
            do_detach()
        elif mode == "restore":
            do_restore()
        else:
            emit({"ok": False, "error": f"Unknown mode: {mode}"})
            sys.exit(2)
    except Exception as exc:
        emit({"ok": False, "error": str(exc)})
        sys.exit(1)


if __name__ == "__main__":
    main()
