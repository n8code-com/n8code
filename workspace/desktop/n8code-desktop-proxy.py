#!/usr/bin/env python3
"""Path-based desktop proxy inside a workspace container.

The workspace container owns the fixed viewer ports (6080 for the owner and
6083-6093 for member desktops). Each project desktop runs in its own display
container on the workspace Docker network. This proxy routes
`/p/<projectId>/...` to the upstream host/port recorded in the per-port map
directory written by the control plane.

It is a deliberately small HTTP/1.1 + WebSocket forwarder: rewrite the request
path, add `Connection: close` for ordinary requests, and pipe bytes in both
directions (WebSocket upgrades stay open).
"""

import argparse
import asyncio
import os
import re
import sys
from urllib.parse import unquote, urlsplit

HEADER_LIMIT = 65536
PROJECT_RE = re.compile(r"^[A-Za-z0-9_.-]+$")
PREFIX = "/p/"


def log(message: str) -> None:
    sys.stderr.write(f"[n8code-desktop-proxy] {message}\n")
    sys.stderr.flush()


def error_response(status: str, body: str) -> bytes:
    payload = body.encode("utf-8", "replace")
    return (
        f"HTTP/1.1 {status}\r\n"
        "Content-Type: text/plain; charset=utf-8\r\n"
        f"Content-Length: {len(payload)}\r\n"
        "Connection: close\r\n"
        "\r\n"
    ).encode("ascii") + payload


class DesktopProxy:
    def __init__(self, port: int, map_dir: str) -> None:
        self.port = port
        self.map_dir = map_dir
        self.server = None

    def target_for(self, project_id: str) -> tuple[str, int] | None:
        if not PROJECT_RE.match(project_id) or project_id in (".", ".."):
            return None
        path = os.path.join(self.map_dir, project_id)
        # The map filename is validated; resolve still guards against surprises.
        if not os.path.realpath(path).startswith(os.path.realpath(self.map_dir) + os.sep):
            return None
        try:
            with open(path, "r", encoding="utf-8") as handle:
                line = handle.readline().strip()
        except OSError:
            return None
        parts = line.split()
        if len(parts) != 2:
            return None
        host, raw_port = parts
        if not PROJECT_RE.match(host):
            return None
        try:
            port = int(raw_port)
        except ValueError:
            return None
        if port <= 0 or port > 65535:
            return None
        return host, port

    def default_project(self) -> str | None:
        """Legacy root URL fallback when exactly one project is mapped."""
        try:
            names = [
                name
                for name in os.listdir(self.map_dir)
                if not name.startswith(".") and os.path.isfile(os.path.join(self.map_dir, name))
            ]
        except OSError:
            return None
        return names[0] if len(names) == 1 else None

    def route(self, raw_path: str) -> tuple[str, str, str, int] | None:
        """Return (project_id, upstream_path_with_query, upstream_host, upstream_port)."""
        parsed = urlsplit(raw_path)
        path = parsed.path or "/"
        query = parsed.query
        project_id = ""
        rest = path
        if path.startswith(PREFIX):
            remainder = path[len(PREFIX):]
            if remainder and "/" in remainder:
                raw_project, tail = remainder.split("/", 1)
                project_id = unquote(raw_project)
                rest = "/" + tail
            else:
                project_id = unquote(remainder)
                rest = "/"
        else:
            default = self.default_project()
            if default is None:
                return None
            project_id = default
            rest = path
        target = self.target_for(project_id)
        if target is None:
            return None
        if query:
            rest = f"{rest}?{query}"
        return project_id, rest, target[0], target[1]

    async def handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        upstream_writer = None
        upstream_reader = None
        try:
            try:
                head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), timeout=30)
            except (asyncio.IncompleteReadError, asyncio.LimitOverrunError, asyncio.TimeoutError):
                writer.write(error_response("400 Bad Request", "Malformed request.\n"))
                await writer.drain()
                return
            lines = head.split(b"\r\n")
            request_line = lines[0].decode("latin-1")
            parts = request_line.split(" ", 2)
            if len(parts) != 3:
                writer.write(error_response("400 Bad Request", "Malformed request line.\n"))
                await writer.drain()
                return
            method, target, version = parts
            routed = self.route(target)
            if routed is None:
                writer.write(error_response("404 Not Found", "Desktop route not found.\n"))
                await writer.drain()
                return
            _project_id, upstream_target, host, port = routed
            headers: list[tuple[str, str]] = []
            upgrade = False
            upgrade_value = ""
            for raw in lines[1:]:
                if not raw:
                    continue
                if b":" not in raw:
                    continue
                name_b, value_b = raw.split(b":", 1)
                name = name_b.decode("latin-1").strip()
                value = value_b.decode("latin-1").strip()
                lower = name.lower()
                if lower in ("connection", "proxy-connection", "keep-alive"):
                    tokens = {token.strip().lower() for token in value.split(",")}
                    if lower == "connection" and "upgrade" in tokens:
                        upgrade = True
                    continue
                if lower == "host":
                    continue
                if lower == "upgrade":
                    upgrade_value = value
                    continue
                headers.append((name, value))
            if upgrade:
                headers.append(("Connection", "Upgrade"))
                headers.append(("Upgrade", upgrade_value or "websocket"))
            else:
                headers.append(("Connection", "close"))
            try:
                upstream_reader, upstream_writer = await asyncio.wait_for(
                    asyncio.open_connection(host, port), timeout=10
                )
            except (OSError, asyncio.TimeoutError) as exc:
                log(f"upstream {host}:{port} failed: {exc}")
                writer.write(error_response("502 Bad Gateway", "Desktop is unavailable.\n"))
                await writer.drain()
                return
            head_out = [f"{method} {upstream_target} {version}", f"Host: {host}:{port}"]
            head_out.extend(f"{name}: {value}" for name, value in headers)
            upstream_writer.write(("\r\n".join(head_out) + "\r\n\r\n").encode("latin-1"))
            await upstream_writer.drain()

            async def pipe(src: asyncio.StreamReader, dst: asyncio.StreamWriter) -> None:
                try:
                    while True:
                        chunk = await src.read(65536)
                        if not chunk:
                            break
                        dst.write(chunk)
                        await dst.drain()
                except (ConnectionError, OSError, asyncio.CancelledError):
                    pass

            client_to_up = asyncio.create_task(pipe(reader, upstream_writer))
            up_to_client = asyncio.create_task(pipe(upstream_reader, writer))
            if upgrade:
                done, pending = await asyncio.wait(
                    {client_to_up, up_to_client}, return_when=asyncio.FIRST_COMPLETED
                )
            else:
                await up_to_client
                done, pending = {up_to_client}, {client_to_up}
            for task in pending:
                task.cancel()
            for task in done:
                try:
                    task.result()
                except Exception:
                    pass
        except Exception as exc:  # keep the server alive on unexpected clients
            log(f"proxy error: {exc}")
        finally:
            for stream in (upstream_writer, writer):
                if stream is not None:
                    try:
                        stream.close()
                    except Exception:
                        pass

    async def serve(self) -> None:
        self.server = await asyncio.start_server(
            self.handle,
            host="0.0.0.0",
            port=self.port,
            limit=HEADER_LIMIT,
            reuse_address=True,
        )
        log(f"listening on 0.0.0.0:{self.port} maps {self.map_dir}")
        async with self.server:
            await self.server.serve_forever()


def main() -> int:
    parser = argparse.ArgumentParser(description="N8 Code per-workspace desktop path proxy")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--map-dir", required=True)
    args = parser.parse_args()
    if args.port <= 0 or args.port > 65535:
        log("invalid port")
        return 2
    try:
        asyncio.run(DesktopProxy(args.port, args.map_dir).serve())
    except KeyboardInterrupt:
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
