#!/usr/bin/env python3
"""
DockLens helper for Omarchy.

Pure Python 3 stdlib only. Monitors and controls local Docker, rootless Podman,
and remote SSH container hosts concurrently with strict input validation, hard
wall-clock deadlines, byte-capped output, and private 0600 host list persistence.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import selectors
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import time
from typing import Any

CONFIG_DIR = os.path.expanduser("~/.config/omarchy/dock-lens")
HOSTS_PATH = os.path.join(CONFIG_DIR, "hosts.json")
SSH_CONFIG_PATH = os.path.expanduser("~/.ssh/config")

MAX_REMOTE_HOSTS = 8
MAX_CONTAINERS = 240
MAX_IMAGES = 120
MAX_OUTPUT_BYTES = 2 * 1024 * 1024
MAX_LOG_BYTES = 64 * 1024
HOST_POLL_DEADLINE_SEC = 10.0

HOST_ID_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,47}$")
SSH_TARGET_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:@-]{0,127}$")
CONTAINER_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$")
STACK_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$")
ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07")
SIZE_RE = re.compile(r"^\s*([0-9]+(?:\.[0-9]+)?)\s*([a-zA-Z]{1,3})?")
PORT_RE = re.compile(r"(?:(\[[^\]]+\]|[0-9.]+|\*):)?(\d+)(?:-\d+)?->(\d+)(?:-\d+)?/(tcp|udp)")


def clean_text(raw: Any, max_len: int = 120) -> str:
    s = ANSI_RE.sub("", str("" if raw is None else raw))
    s = re.sub(r"[\x00-\x1f\x7f]+", " ", s).strip()
    if len(s) > max_len:
        return s[: max(1, max_len - 1)] + "…"
    return s


def sanitize_log_text(raw: str, max_bytes: int = MAX_LOG_BYTES) -> str:
    if len(raw.encode("utf-8", errors="replace")) > max_bytes:
        raw = raw[-max_bytes:]
    cleaned = ANSI_RE.sub("", raw)
    cleaned = re.sub(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]", "", cleaned)
    return cleaned.strip("\r\n")


def parse_human_bytes(raw: Any) -> int:
    """Parse Docker/Podman human sizes like '12.5MiB', '1.4GB', '256kB', '128MB (50%)'."""
    if isinstance(raw, (int, float)):
        return max(0, int(raw))
    s = str(raw or "").strip()
    if not s or s in ("--", "N/A", "0"):
        return 0
    s = s.split("(", 1)[0].strip()
    m = SIZE_RE.match(s)
    if not m:
        return 0
    val = float(m.group(1))
    unit = (m.group(2) or "B").lower()
    factors = {
        "b": 1,
        "kb": 1000,
        "kib": 1024,
        "k": 1024,
        "mb": 1000**2,
        "mib": 1024**2,
        "m": 1024**2,
        "gb": 1000**3,
        "gib": 1024**3,
        "g": 1024**3,
        "tb": 1000**4,
        "tib": 1024**4,
        "t": 1024**4,
        "pb": 1000**5,
        "pib": 1024**5,
    }
    return max(0, int(round(val * factors.get(unit, 1))))


def parse_percent(raw: Any) -> float:
    if isinstance(raw, (int, float)):
        return round(max(0.0, float(raw)), 1)
    s = str(raw or "").strip().rstrip("%").strip()
    if not s or s in ("--", "N/A"):
        return 0.0
    try:
        return round(max(0.0, float(s)), 1)
    except ValueError:
        return 0.0


def parse_mem_usage_pair(raw: Any) -> tuple[int, int]:
    """Parse '128.4MiB / 16GiB' or '256MB / 4GB' into (used_bytes, limit_bytes)."""
    s = str(raw or "").strip()
    if "/" not in s:
        return parse_human_bytes(s), 0
    left, right = s.split("/", 1)
    return parse_human_bytes(left), parse_human_bytes(right)


def parse_ports(raw: Any, fallback_host: str = "127.0.0.1") -> list[dict[str, Any]]:
    """Parse Docker/Podman Ports strings or structured port lists into deduplicated bindings."""
    out: list[dict[str, Any]] = []
    seen: set[tuple[int, str]] = set()
    clean_fallback = fallback_host.split("@")[-1].strip() or "127.0.0.1"

    if isinstance(raw, list):
        for item in raw:
            if not isinstance(item, dict):
                continue
            hp = int(item.get("host_port") or item.get("hostPort") or 0)
            cp = int(item.get("container_port") or item.get("containerPort") or hp or 0)
            proto = str(item.get("protocol") or "tcp").lower()
            if hp <= 0 or hp > 65535 or (hp, proto) in seen:
                continue
            seen.add((hp, proto))
            hip = str(item.get("host_ip") or item.get("hostIp") or "").strip("[]")
            url_host = clean_fallback if hip in ("", "0.0.0.0", "::", "*") else hip
            out.append({
                "hostPort": hp,
                "containerPort": cp,
                "proto": "udp" if proto == "udp" else "tcp",
                "hostIp": hip or "0.0.0.0",
                "urlHost": url_host,
            })
            if len(out) >= 4:
                break
        return out

    text = str(raw or "")
    for m in PORT_RE.finditer(text):
        hip = (m.group(1) or "").strip("[]")
        hp = int(m.group(2))
        cp = int(m.group(3))
        proto = m.group(4).lower()
        if hp <= 0 or hp > 65535 or (hp, proto) in seen:
            continue
        seen.add((hp, proto))
        url_host = clean_fallback if hip in ("", "0.0.0.0", "::", "*") else hip
        out.append({
            "hostPort": hp,
            "containerPort": cp,
            "proto": proto,
            "hostIp": hip or "0.0.0.0",
            "urlHost": url_host,
        })
        if len(out) >= 4:
            break
    return out


def parse_labels_field(raw: Any) -> dict[str, str]:
    """Parse Docker comma-separated Labels string OR Podman dict Labels cleanly."""
    if isinstance(raw, dict):
        return {str(k): str(v) for k, v in raw.items() if k}
    out: dict[str, str] = {}
    s = str(raw or "").strip()
    if not s:
        return out
    for part in s.split(","):
        if "=" in part:
            k, v = part.split("=", 1)
            k = k.strip()
            if k:
                out[k] = v.strip()
    return out


def parse_json_lines_or_array(raw: str) -> list[dict[str, Any]]:
    """Parse either Docker newline-delimited JSON objects OR Podman JSON array output."""
    s = (raw or "").strip()
    if not s:
        return []
    if s.startswith("["):
        try:
            arr = json.loads(s)
            if isinstance(arr, list):
                return [x for x in arr if isinstance(x, dict)]
        except ValueError:
            pass
    out: list[dict[str, Any]] = []
    for line in s.splitlines():
        line = line.strip()
        if not line or not line.startswith("{"):
            continue
        try:
            obj = json.loads(line)
            if isinstance(obj, dict):
                out.append(obj)
        except ValueError:
            continue
    return out


def parse_ssh_aliases(config_path: str = SSH_CONFIG_PATH) -> list[str]:
    """Read-only scan of ~/.ssh/config Host aliases (never reads keys or modifies config)."""
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(config_path, flags)
    except OSError:
        return []
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > 262144:
            return []
        with os.fdopen(fd, "r", encoding="utf-8", errors="replace") as fh:
            fd = -1
            text = fh.read(262144)
    except OSError:
        return []
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass

    aliases: list[str] = []
    seen: set[str] = set()
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split()
        if len(parts) < 2 or parts[0].lower() != "host":
            continue
        for tok in parts[1:]:
            if any(ch in tok for ch in ("*", "?", "!", "/")):
                continue
            if SSH_TARGET_RE.match(tok) and tok.lower() not in seen:
                seen.add(tok.lower())
                aliases.append(tok)
                if len(aliases) >= 16:
                    return aliases
    return aliases


def make_host_id(label: str, target: str) -> str:
    seed = re.sub(r"[^a-z0-9]+", "-", (label or target).lower()).strip("-")
    if not seed:
        seed = "ssh-host"
    if not seed[0].isalnum():
        seed = "h-" + seed
    return f"ssh-{seed[:40]}"


def is_valid_ssh_target(raw: str) -> bool:
    s = str(raw or "").strip()
    if not s or s.startswith("-") or len(s) > 128:
        return False
    return bool(SSH_TARGET_RE.match(s))


def _read_remote_hosts(hosts_path: str = HOSTS_PATH) -> list[dict[str, Any]]:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(hosts_path, flags)
    except OSError:
        return []
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_size > 32768:
            return []
        if (st.st_mode & 0o077) != 0:
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
            return []
        with os.fdopen(fd, "r", encoding="utf-8") as fh:
            fd = -1
            data = json.load(fh)
        if not isinstance(data, dict) or not isinstance(data.get("hosts"), list):
            return []
    except (OSError, ValueError):
        return []
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass

    out: list[dict[str, Any]] = []
    seen: set[str] = set()
    for item in data["hosts"][:MAX_REMOTE_HOSTS]:
        if not isinstance(item, dict):
            continue
        target = str(item.get("target") or "").strip()
        if not is_valid_ssh_target(target):
            continue
        label = clean_text(item.get("label") or target.split("@")[-1], 36)
        engine = str(item.get("engine") or "auto").strip().lower()
        if engine not in ("auto", "docker", "podman"):
            engine = "auto"
        hid = str(item.get("id") or "").strip()
        if not hid or not HOST_ID_RE.match(hid) or hid in seen:
            hid = make_host_id(label, target)
            n = 2
            base = hid
            while hid in seen:
                hid = f"{base[:42]}-{n}"
                n += 1
        seen.add(hid)
        out.append({"id": hid, "label": label, "target": target, "engine": engine})
    return out


def _write_remote_hosts(hosts: list[dict[str, Any]], hosts_path: str = HOSTS_PATH) -> None:
    parent = os.path.dirname(hosts_path) or "."
    if os.path.islink(parent):
        raise OSError("Refusing to write host configuration into a symlinked directory.")
    os.makedirs(parent, mode=0o700, exist_ok=True)
    pst = os.lstat(parent)
    if not stat.S_ISDIR(pst.st_mode) or pst.st_uid != os.getuid():
        raise OSError("Refusing to write host configuration into an untrusted directory.")
    try:
        os.chmod(parent, 0o700)
    except OSError:
        pass
    fd, tmp = tempfile.mkstemp(prefix=".hosts-", suffix=".tmp", dir=parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fd = -1
            json.dump({"version": 1, "hosts": hosts[:MAX_REMOTE_HOSTS]}, fh, indent=2)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, hosts_path)
    except Exception:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def build_remote_ssh_argv(target: str, remote_args: list[str], connect_timeout: int = 4) -> list[str]:
    """Build a safe BatchMode SSH command quoting every remote argument explicitly."""
    if not is_valid_ssh_target(target):
        raise ValueError("Invalid SSH target.")
    remote_cmd = " ".join(shlex.quote(a) for a in remote_args)
    return [
        "ssh",
        "-o", "BatchMode=yes",
        "-o", f"ConnectTimeout={max(2, min(10, int(connect_timeout)))}",
        "-o", "ServerAliveInterval=4",
        "-o", "ServerAliveCountMax=2",
        "-T",
        "--",
        target,
        remote_cmd,
    ]


def _terminate_and_reap(proc: subprocess.Popen[bytes]) -> None:
    try:
        proc.kill()
    except OSError:
        pass
    try:
        proc.wait(timeout=2.0)
    except (subprocess.TimeoutExpired, OSError):
        pass


def _run_cmd(
    argv: list[str],
    timeout: float = 5.5,
    max_bytes: int = MAX_OUTPUT_BYTES,
    max_err_bytes: int = 16384,
) -> tuple[int, str, str]:
    """
    Execute a child process while streaming stdout/stderr with strict per-stream
    byte caps and a wall-clock deadline. Terminates and reaps the child immediately
    on overflow or timeout instead of buffering unbounded output in memory.
    """
    try:
        proc = subprocess.Popen(
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
    except OSError as exc:
        return 127, "", clean_text(str(exc), 140)

    assert proc.stdout is not None and proc.stderr is not None
    sel = selectors.DefaultSelector()
    out_fd = proc.stdout.fileno()
    err_fd = proc.stderr.fileno()
    os.set_blocking(out_fd, False)
    os.set_blocking(err_fd, False)
    sel.register(out_fd, selectors.EVENT_READ, "out")
    sel.register(err_fd, selectors.EVENT_READ, "err")

    out_chunks: list[bytes] = []
    err_chunks: list[bytes] = []
    out_len = 0
    err_len = 0
    overflow_stream = ""
    timed_out = False
    deadline = time.monotonic() + max(0.3, float(timeout))

    try:
        while sel.get_map():
            rem = deadline - time.monotonic()
            if rem <= 0:
                timed_out = True
                break
            events = sel.select(timeout=min(0.25, rem))
            if not events:
                if proc.poll() is not None:
                    # Drain any final readable bytes without blocking
                    events = sel.select(timeout=0)
                    if not events:
                        break
                else:
                    continue
            for key, _mask in events:
                fd = key.fileobj
                tag = key.data
                try:
                    chunk = os.read(fd, 16384)
                except BlockingIOError:
                    continue
                except OSError:
                    chunk = b""
                if not chunk:
                    sel.unregister(fd)
                    continue
                if tag == "out":
                    if out_len + len(chunk) > max_bytes:
                        overflow_stream = "stdout"
                        break
                    out_chunks.append(chunk)
                    out_len += len(chunk)
                else:
                    if err_len + len(chunk) > max_err_bytes:
                        overflow_stream = "stderr"
                        break
                    err_chunks.append(chunk)
                    err_len += len(chunk)
            if overflow_stream:
                break

        if timed_out:
            _terminate_and_reap(proc)
            return 124, "", "Command timed out."
        if overflow_stream:
            _terminate_and_reap(proc)
            return 122, "", f"Engine {overflow_stream} exceeded safety size limit."

        rem = max(0.2, deadline - time.monotonic())
        try:
            rc = proc.wait(timeout=rem)
        except subprocess.TimeoutExpired:
            _terminate_and_reap(proc)
            return 124, "", "Command timed out."

        return (
            rc,
            b"".join(out_chunks).decode("utf-8", errors="replace"),
            b"".join(err_chunks).decode("utf-8", errors="replace"),
        )
    finally:
        sel.close()
        for pipe in (proc.stdout, proc.stderr):
            try:
                pipe.close()
            except OSError:
                pass
        if proc.poll() is None:
            _terminate_and_reap(proc)


def _run_engine(
    host_spec: dict[str, Any],
    engine: str,
    args: list[str],
    timeout: float = 5.5,
    max_bytes: int = MAX_OUTPUT_BYTES,
) -> tuple[int, str, str]:
    if engine not in ("docker", "podman"):
        return 1, "", "Unsupported container engine."
    if host_spec["kind"] == "local":
        bin_path = shutil.which(engine)
        if not bin_path:
            return 127, "", f"{engine} is not installed."
        return _run_cmd([bin_path] + args, timeout=timeout, max_bytes=max_bytes)
    ssh_bin = shutil.which("ssh")
    if not ssh_bin:
        return 127, "", "ssh is not installed."
    argv = build_remote_ssh_argv(host_spec["target"], [engine] + args, connect_timeout=min(5, int(timeout)))
    argv[0] = ssh_bin
    return _run_cmd(argv, timeout=timeout, max_bytes=max_bytes)


def _resolve_remote_engine(host_spec: dict[str, Any], timeout: float = 4.5) -> tuple[str, str]:
    """Verify remote SSH host and detect docker/podman without executing arbitrary shells."""
    pref = host_spec.get("engine", "auto")
    candidates = [pref] if pref in ("docker", "podman") else ["docker", "podman"]
    last_err = ""
    for eng in candidates:
        rc, _out, err = _run_engine(host_spec, eng, ["version", "--format", "{{.Client.Version}}"], timeout=timeout)
        if rc == 0:
            return eng, ""
        last_err = clean_text(err, 140) or f"Could not reach {eng} on {host_spec['target']}."
        if "permission denied" in last_err.lower() or "could not resolve" in last_err.lower() or "timed out" in last_err.lower():
            break
    return "", last_err


def _normalize_container_state(raw_state: str, raw_status: str) -> tuple[str, str, bool, bool]:
    """Return (state, health, running, has_issue) from Docker/Podman State & Status strings."""
    st_low = (raw_state or "").strip().lower()
    status_low = (raw_status or "").strip().lower()

    if not st_low:
        if status_low.startswith("up"):
            st_low = "running"
        elif status_low.startswith("restarting"):
            st_low = "restarting"
        elif status_low.startswith("paused"):
            st_low = "paused"
        elif status_low.startswith("exited"):
            st_low = "exited"
        elif status_low.startswith("created"):
            st_low = "created"
        else:
            st_low = "exited"

    health = ""
    if "(unhealthy)" in status_low or "unhealthy" in status_low:
        health = "unhealthy"
    elif "(health: starting)" in status_low or "starting" in status_low:
        health = "starting"
    elif "(healthy)" in status_low:
        health = "healthy"

    running = st_low in ("running", "restarting", "paused")
    exited_err = st_low == "exited" and not ("exited (0)" in status_low or "exited (143)" in status_low)
    has_issue = health == "unhealthy" or st_low == "restarting" or exited_err
    return st_low, health, running, has_issue


def parse_containers_and_stats(
    ps_rows: list[dict[str, Any]],
    stats_rows: list[dict[str, Any]],
    host_id: str,
    host_label: str,
    engine: str,
    host_kind: str,
    ssh_target: str = "",
) -> list[dict[str, Any]]:
    stats_by_id: dict[str, dict[str, Any]] = {}
    for row in stats_rows:
        cid = str(row.get("ID") or row.get("Container") or row.get("id") or "").strip()
        if not cid:
            continue
        cpu = parse_percent(row.get("CPUPerc") or row.get("cpu_percent") or row.get("CPU"))
        mem_used, mem_limit = parse_mem_usage_pair(row.get("MemUsage") or row.get("mem_usage") or "")
        mem_pct = parse_percent(row.get("MemPerc") or row.get("mem_percent"))
        if mem_pct <= 0.0 and mem_limit > 0 and mem_used > 0:
            mem_pct = round(min(100.0, (mem_used / mem_limit) * 100.0), 1)
        entry = {"cpuPct": cpu, "memUsed": mem_used, "memLimit": mem_limit, "memPct": mem_pct}
        stats_by_id[cid] = entry
        if len(cid) >= 12:
            stats_by_id[cid[:12]] = entry

    fallback_url_host = "127.0.0.1" if host_kind == "local" else (ssh_target.split("@")[-1] or "127.0.0.1")
    out: list[dict[str, Any]] = []
    for row in ps_rows:
        cid_full = str(row.get("ID") or row.get("Id") or "").strip()
        if not cid_full:
            continue
        short_id = cid_full[:12]
        raw_names = row.get("Names") or row.get("Name") or short_id
        if isinstance(raw_names, list):
            name = clean_text(raw_names[0] if raw_names else short_id, 64).lstrip("/")
        else:
            name = clean_text(str(raw_names).split(",", 1)[0], 64).lstrip("/")

        image = clean_text(row.get("Image") or "", 96)
        raw_state = str(row.get("State") or "")
        raw_status = clean_text(row.get("Status") or raw_state, 64)
        state, health, running, has_issue = _normalize_container_state(raw_state, raw_status)

        labels = parse_labels_field(row.get("Labels"))
        stack = clean_text(
            labels.get("com.docker.compose.project")
            or labels.get("io.podman.compose.project")
            or row.get("PodName")
            or "",
            48,
        )
        service = clean_text(
            labels.get("com.docker.compose.service")
            or labels.get("io.podman.compose.service")
            or "",
            48,
        )

        st = stats_by_id.get(cid_full) or stats_by_id.get(short_id) or {}
        ports = parse_ports(row.get("Ports"), fallback_host=fallback_url_host)

        out.append({
            "key": f"{host_id}:{short_id}",
            "id": short_id,
            "fullId": cid_full[:64],
            "name": name or short_id,
            "image": image,
            "state": state,
            "status": raw_status,
            "health": health,
            "running": running,
            "hasIssue": has_issue,
            "hostId": host_id,
            "hostLabel": host_label,
            "hostKind": host_kind,
            "sshTarget": ssh_target,
            "engine": engine,
            "stack": stack,
            "service": service,
            "ports": ports,
            "cpuPct": float(st.get("cpuPct", 0.0)) if running else 0.0,
            "memUsed": int(st.get("memUsed", 0)) if running else 0,
            "memLimit": int(st.get("memLimit", 0)) if running else 0,
            "memPct": float(st.get("memPct", 0.0)) if running else 0.0,
        })

    out.sort(key=lambda c: (0 if c["hasIssue"] else (1 if c["running"] else 2), c["name"].lower()))
    return out


def parse_images_list(
    image_rows: list[dict[str, Any]],
    used_images: set[str],
    host_id: str,
    host_label: str,
    engine: str,
) -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    seen: set[str] = set()
    for row in image_rows:
        raw_id = str(row.get("ID") or row.get("Id") or "").replace("sha256:", "").strip()
        short_id = raw_id[:12]
        repo = clean_text(row.get("Repository") or "", 80)
        tag = clean_text(row.get("Tag") or "", 40)
        if not repo and isinstance(row.get("Names"), list) and row["Names"]:
            first = str(row["Names"][0])
            if ":" in first:
                repo, tag = first.rsplit(":", 1)
            else:
                repo, tag = first, "latest"
        if not repo:
            repo = "<none>"
        if not tag:
            tag = "<none>"
        dangling = repo == "<none>" or tag == "<none>"
        ref = f"{repo}:{tag}" if not dangling else short_id
        dedup_key = f"{host_id}:{short_id}:{ref}"
        if dedup_key in seen:
            continue
        seen.add(dedup_key)
        size_bytes = parse_human_bytes(row.get("Size") or row.get("VirtualSize") or 0)
        in_use = (ref in used_images) or (repo in used_images) or (short_id in used_images)
        out.append({
            "key": dedup_key,
            "id": short_id,
            "repository": repo,
            "tag": tag,
            "ref": ref,
            "sizeBytes": size_bytes,
            "dangling": dangling,
            "inUse": in_use,
            "hostId": host_id,
            "hostLabel": host_label,
            "engine": engine,
        })
    out.sort(key=lambda x: (-x["sizeBytes"], x["ref"].lower()))
    return out


def parse_df_summary(df_rows: list[dict[str, Any]]) -> dict[str, int]:
    summary = {
        "imagesBytes": 0,
        "imagesReclaimable": 0,
        "containersBytes": 0,
        "containersReclaimable": 0,
        "volumesBytes": 0,
        "volumesReclaimable": 0,
        "cacheBytes": 0,
        "cacheReclaimable": 0,
        "totalBytes": 0,
        "totalReclaimable": 0,
    }
    for row in df_rows:
        rtype = str(row.get("Type") or "").strip().lower()
        sz = parse_human_bytes(row.get("Size") or 0)
        rec = parse_human_bytes(row.get("Reclaimable") or 0)
        if "image" in rtype:
            summary["imagesBytes"] += sz
            summary["imagesReclaimable"] += rec
        elif "container" in rtype:
            summary["containersBytes"] += sz
            summary["containersReclaimable"] += rec
        elif "volume" in rtype:
            summary["volumesBytes"] += sz
            summary["volumesReclaimable"] += rec
        elif "cache" in rtype or "build" in rtype:
            summary["cacheBytes"] += sz
            summary["cacheReclaimable"] += rec
    summary["totalBytes"] = (
        summary["imagesBytes"]
        + summary["containersBytes"]
        + summary["volumesBytes"]
        + summary["cacheBytes"]
    )
    summary["totalReclaimable"] = (
        summary["imagesReclaimable"]
        + summary["containersReclaimable"]
        + summary["volumesReclaimable"]
        + summary["cacheReclaimable"]
    )
    return summary


def build_stacks(containers: list[dict[str, Any]]) -> list[dict[str, Any]]:
    stacks: dict[tuple[str, str], dict[str, Any]] = {}
    for c in containers:
        sname = c.get("stack") or ""
        if not sname:
            continue
        skey = (c["hostId"], sname)
        st = stacks.get(skey)
        if st is None:
            st = {
                "key": f"{c['hostId']}:{sname}",
                "name": sname,
                "hostId": c["hostId"],
                "hostLabel": c["hostLabel"],
                "engine": c["engine"],
                "runningCount": 0,
                "totalCount": 0,
                "issueCount": 0,
                "cpuPct": 0.0,
                "memUsed": 0,
                "memLimit": 0,
                "services": [],
                "containerIds": [],
            }
            stacks[skey] = st
        st["totalCount"] += 1
        if c["running"]:
            st["runningCount"] += 1
            st["cpuPct"] = round(st["cpuPct"] + float(c.get("cpuPct", 0.0)), 1)
            st["memUsed"] += int(c.get("memUsed", 0))
            st["memLimit"] = max(st["memLimit"], int(c.get("memLimit", 0)))
        if c["hasIssue"]:
            st["issueCount"] += 1
        st["services"].append(c["service"] or c["name"])
        st["containerIds"].append(c["id"])

    out = list(stacks.values())
    for st in out:
        st["memPct"] = round(min(100.0, (st["memUsed"] / st["memLimit"]) * 100.0), 1) if st["memLimit"] > 0 else 0.0
    out.sort(key=lambda x: (0 if x["issueCount"] > 0 else (1 if x["runningCount"] > 0 else 2), x["name"].lower()))
    return out


def _poll_one_host(host_spec: dict[str, Any], full: bool) -> dict[str, Any]:
    hid = host_spec["id"]
    label = host_spec["label"]
    kind = host_spec["kind"]
    target = host_spec.get("target", "")
    engine = host_spec["engine"]

    meta = {
        "id": hid,
        "label": label,
        "kind": kind,
        "target": target,
        "engine": engine,
        "online": False,
        "permissionDenied": False,
        "error": "",
        "runningCount": 0,
        "totalCount": 0,
        "issueCount": 0,
    }

    if kind == "remote" and engine == "auto":
        detected, derr = _resolve_remote_engine(host_spec, timeout=4.5)
        if not detected:
            meta["error"] = derr or f"No docker/podman runtime detected on {target}."
            return {"meta": meta, "containers": [], "images": [], "storage": parse_df_summary([])}
        engine = detected
        meta["engine"] = engine

    rc, ps_out, ps_err = _run_engine(host_spec, engine, ["ps", "-a", "--no-trunc", "--format", "{{json .}}"], timeout=5.5)
    if rc != 0:
        err_clean = clean_text(ps_err, 160)
        low = err_clean.lower()
        if "permission denied" in low:
            meta["permissionDenied"] = True
            meta["error"] = "Socket permission denied (docker group required)."
        elif "cannot connect to the docker daemon" in low or "is the docker daemon running" in low:
            meta["error"] = "Docker daemon is not running."
        else:
            meta["error"] = err_clean or f"{engine} unavailable."
        return {"meta": meta, "containers": [], "images": [], "storage": parse_df_summary([])}

    ps_rows = parse_json_lines_or_array(ps_out)
    has_running = any(
        _normalize_container_state(str(r.get("State") or ""), str(r.get("Status") or ""))[2]
        for r in ps_rows
    )

    stats_rows: list[dict[str, Any]] = []
    image_rows: list[dict[str, Any]] = []
    df_rows: list[dict[str, Any]] = []

    if full:
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
            f_stats = ex.submit(_run_engine, host_spec, engine, ["stats", "--no-stream", "--format", "{{json .}}"], 4.5) if has_running else None
            f_imgs = ex.submit(_run_engine, host_spec, engine, ["images", "--format", "{{json .}}"], 4.0)
            f_df = ex.submit(_run_engine, host_spec, engine, ["system", "df", "--format", "{{json .}}"], 4.0)

            if f_stats is not None:
                s_rc, s_out, _ = f_stats.result()
                if s_rc == 0:
                    stats_rows = parse_json_lines_or_array(s_out)
            i_rc, i_out, _ = f_imgs.result()
            if i_rc == 0:
                image_rows = parse_json_lines_or_array(i_out)
            d_rc, d_out, _ = f_df.result()
            if d_rc == 0:
                df_rows = parse_json_lines_or_array(d_out)

    containers = parse_containers_and_stats(ps_rows, stats_rows, hid, label, engine, kind, ssh_target=target)
    used_imgs = {c["image"] for c in containers if c.get("image")}
    images = parse_images_list(image_rows, used_imgs, hid, label, engine)
    storage = parse_df_summary(df_rows)
    if storage["imagesBytes"] == 0 and images:
        storage["imagesBytes"] = sum(im["sizeBytes"] for im in images)
        storage["imagesReclaimable"] = sum(im["sizeBytes"] for im in images if not im["inUse"])
        storage["totalBytes"] = storage["imagesBytes"] + storage["containersBytes"] + storage["volumesBytes"] + storage["cacheBytes"]
        storage["totalReclaimable"] = storage["imagesReclaimable"] + storage["containersReclaimable"] + storage["volumesReclaimable"] + storage["cacheReclaimable"]

    meta["online"] = True
    meta["runningCount"] = sum(1 for c in containers if c["running"])
    meta["totalCount"] = len(containers)
    meta["issueCount"] = sum(1 for c in containers if c["hasIssue"])
    return {"meta": meta, "containers": containers, "images": images, "storage": storage}


def _all_host_specs(hosts_path: str = HOSTS_PATH) -> list[dict[str, Any]]:
    specs: list[dict[str, Any]] = []
    if shutil.which("docker"):
        specs.append({"id": "local-docker", "label": "Local Docker", "kind": "local", "target": "", "engine": "docker"})
    if shutil.which("podman"):
        specs.append({"id": "local-podman", "label": "Local Podman", "kind": "local", "target": "", "engine": "podman"})
    for rh in _read_remote_hosts(hosts_path):
        specs.append({
            "id": rh["id"],
            "label": rh["label"],
            "kind": "remote",
            "target": rh["target"],
            "engine": rh["engine"],
        })
    return specs


def _find_host_spec(host_id: str, hosts_path: str = HOSTS_PATH) -> dict[str, Any] | None:
    for sp in _all_host_specs(hosts_path):
        if sp["id"] == host_id:
            return sp
    return None


def cmd_snapshot(full: bool, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    specs = _all_host_specs(hosts_path)
    tools = {
        "docker": bool(shutil.which("docker")),
        "podman": bool(shutil.which("podman")),
        "ssh": bool(shutil.which("ssh")),
        "terminal": bool(shutil.which("xdg-terminal-exec")),
        "wlCopy": bool(shutil.which("wl-copy")),
    }
    ssh_aliases = parse_ssh_aliases() if full else []

    if not specs:
        return {
            "ok": True,
            "hosts": [],
            "containers": [],
            "stacks": [],
            "images": [],
            "storage": parse_df_summary([]),
            "summary": {"hostsOnline": 0, "hostsTotal": 0, "runningCount": 0, "totalCount": 0, "issueCount": 0, "offlineRemote": 0},
            "tools": tools,
            "sshAliases": ssh_aliases,
        }

    ex = concurrent.futures.ThreadPoolExecutor(max_workers=min(len(specs), 6))
    fut_map = {ex.submit(_poll_one_host, sp, full): sp for sp in specs}
    done, _pending = concurrent.futures.wait(fut_map.keys(), timeout=HOST_POLL_DEADLINE_SEC)

    hosts_meta: list[dict[str, Any]] = []
    all_containers: list[dict[str, Any]] = []
    all_images: list[dict[str, Any]] = []
    agg_storage = parse_df_summary([])

    for fut, sp in fut_map.items():
        if fut in done:
            try:
                res = fut.result()
                hosts_meta.append(res["meta"])
                all_containers.extend(res["containers"])
                all_images.extend(res["images"])
                st = res["storage"]
                for k in agg_storage:
                    agg_storage[k] += int(st.get(k, 0))
                continue
            except Exception as exc:
                err_msg = clean_text(str(exc), 140) or "Host poll failed."
        else:
            fut.cancel()
            err_msg = f"Host {sp['label']} timed out."
        hosts_meta.append({
            "id": sp["id"],
            "label": sp["label"],
            "kind": sp["kind"],
            "target": sp.get("target", ""),
            "engine": sp["engine"],
            "online": False,
            "permissionDenied": False,
            "error": err_msg,
            "runningCount": 0,
            "totalCount": 0,
            "issueCount": 0,
        })
    ex.shutdown(wait=False, cancel_futures=True)

    all_containers.sort(key=lambda c: (0 if c["hasIssue"] else (1 if c["running"] else 2), c["hostLabel"].lower(), c["name"].lower()))
    all_images.sort(key=lambda im: (-im["sizeBytes"], im["ref"].lower()))
    stacks = build_stacks(all_containers)

    # Count only usable/configured hosts for online header (don't flag unconfigured docker.sock permission denied as an outage if podman/remote is healthy)
    online_hosts = [h for h in hosts_meta if h["online"]]
    active_or_remote = [h for h in hosts_meta if h["online"] or h["kind"] == "remote"]
    offline_remote = sum(1 for h in hosts_meta if h["kind"] == "remote" and not h["online"])

    return {
        "ok": True,
        "hosts": hosts_meta,
        "containers": all_containers[:MAX_CONTAINERS],
        "stacks": stacks,
        "images": all_images[:MAX_IMAGES],
        "storage": agg_storage,
        "summary": {
            "hostsOnline": len(online_hosts),
            "hostsTotal": len(active_or_remote) if active_or_remote else len(hosts_meta),
            "runningCount": sum(1 for c in all_containers if c["running"]),
            "totalCount": len(all_containers),
            "issueCount": sum(1 for c in all_containers if c["hasIssue"]),
            "offlineRemote": offline_remote,
        },
        "tools": tools,
        "sshAliases": ssh_aliases,
    }


def cmd_logs(host_id: str, container_id: str, tail: int, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    if not CONTAINER_ID_RE.match(container_id or ""):
        return {"ok": False, "error": "Invalid container identifier."}
    sp = _find_host_spec(host_id, hosts_path)
    if not sp:
        return {"ok": False, "error": "Unknown container host."}
    engine = sp["engine"]
    if sp["kind"] == "remote" and engine == "auto":
        engine, derr = _resolve_remote_engine(sp, timeout=4.0)
        if not engine:
            return {"ok": False, "error": derr or "Remote container engine unavailable."}
    tail_n = max(10, min(200, int(tail or 80)))
    rc, out, err = _run_engine(
        sp,
        engine,
        ["logs", "--tail", str(tail_n), "--timestamps", container_id],
        timeout=6.0,
        max_bytes=MAX_LOG_BYTES,
    )
    if rc != 0:
        return {"ok": False, "error": clean_text(err, 160) or "Could not fetch container logs."}
    combined = (out + ("\n" + err if err else "")).strip()
    return {"ok": True, "logs": sanitize_log_text(combined, MAX_LOG_BYTES)}


def cmd_container_action(host_id: str, container_id: str, action: str, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    if action not in ("start", "stop", "restart"):
        return {"ok": False, "error": "Unsupported container action."}
    if not CONTAINER_ID_RE.match(container_id or ""):
        return {"ok": False, "error": "Invalid container identifier."}
    sp = _find_host_spec(host_id, hosts_path)
    if not sp:
        return {"ok": False, "error": "Unknown container host."}
    engine = sp["engine"]
    if sp["kind"] == "remote" and engine == "auto":
        engine, derr = _resolve_remote_engine(sp, timeout=4.0)
        if not engine:
            return {"ok": False, "error": derr or "Remote container engine unavailable."}
    rc, _out, err = _run_engine(sp, engine, [action, container_id], timeout=12.0)
    if rc != 0:
        return {"ok": False, "error": clean_text(err, 160) or f"Failed to {action} container."}
    return {"ok": True, "action": action, "container": container_id}


def cmd_stack_action(host_id: str, stack_name: str, action: str, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    if action not in ("start", "stop", "restart"):
        return {"ok": False, "error": "Unsupported stack action."}
    if not STACK_RE.match(stack_name or ""):
        return {"ok": False, "error": "Invalid stack name."}
    sp = _find_host_spec(host_id, hosts_path)
    if not sp:
        return {"ok": False, "error": "Unknown container host."}
    engine = sp["engine"]
    if sp["kind"] == "remote" and engine == "auto":
        engine, derr = _resolve_remote_engine(sp, timeout=4.0)
        if not engine:
            return {"ok": False, "error": derr or "Remote container engine unavailable."}

    rc, ps_out, ps_err = _run_engine(sp, engine, ["ps", "-a", "--no-trunc", "--format", "{{json .}}"], timeout=5.5)
    if rc != 0:
        return {"ok": False, "error": clean_text(ps_err, 160) or "Could not query host containers."}
    containers = parse_containers_and_stats(parse_json_lines_or_array(ps_out), [], sp["id"], sp["label"], engine, sp["kind"], sp.get("target", ""))
    target_ids = [c["id"] for c in containers if c.get("stack") == stack_name and CONTAINER_ID_RE.match(c["id"])]
    if not target_ids:
        return {"ok": False, "error": f"No containers found in stack {stack_name}."}
    rc2, _out2, err2 = _run_engine(sp, engine, [action] + target_ids[:32], timeout=20.0)
    if rc2 != 0:
        return {"ok": False, "error": clean_text(err2, 160) or f"Failed to {action} stack."}
    return {"ok": True, "action": action, "stack": stack_name, "count": len(target_ids[:32])}


def cmd_prune(host_id: str, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    """Prune ONLY dangling unused images and exited containers (never touches active volumes)."""
    sp = _find_host_spec(host_id, hosts_path)
    if not sp:
        return {"ok": False, "error": "Unknown container host."}
    engine = sp["engine"]
    if sp["kind"] == "remote" and engine == "auto":
        engine, derr = _resolve_remote_engine(sp, timeout=4.0)
        if not engine:
            return {"ok": False, "error": derr or "Remote container engine unavailable."}

    reclaimed = 0
    for sub in (["image", "prune", "-f"], ["container", "prune", "-f"]):
        rc, out, err = _run_engine(sp, engine, sub, timeout=15.0)
        if rc != 0:
            return {"ok": False, "error": clean_text(err, 160) or "Prune failed."}
        m = re.search(r"Total reclaimed space:\s*([0-9.]+\s*[a-zA-Z]{0,3})", out)
        if m:
            reclaimed += parse_human_bytes(m.group(1))
    return {"ok": True, "reclaimedBytes": reclaimed}


def cmd_save_host(raw_stdin: str, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    try:
        payload = json.loads(raw_stdin or "{}")
    except ValueError:
        return {"ok": False, "error": "Invalid JSON payload."}
    if not isinstance(payload, dict):
        return {"ok": False, "error": "Invalid host payload."}

    target = str(payload.get("target") or "").strip()
    if not is_valid_ssh_target(target):
        return {"ok": False, "error": "Enter a valid SSH target (alias or user@host)."}
    label = clean_text(payload.get("label") or target.split("@")[-1], 36)
    engine = str(payload.get("engine") or "auto").strip().lower()
    if engine not in ("auto", "docker", "podman"):
        engine = "auto"

    hosts = _read_remote_hosts(hosts_path)
    req_id = str(payload.get("id") or "").strip()
    existing = next((h for h in hosts if h["id"] == req_id), None) if req_id else None
    if existing is None:
        existing = next((h for h in hosts if h["target"].lower() == target.lower()), None)
    if existing is None and len(hosts) >= MAX_REMOTE_HOSTS:
        return {"ok": False, "error": f"Maximum of {MAX_REMOTE_HOSTS} remote hosts reached."}

    probe_spec = {"id": "probe", "label": label, "kind": "remote", "target": target, "engine": engine}
    detected, derr = _resolve_remote_engine(probe_spec, timeout=5.5)
    if not detected:
        return {"ok": False, "error": derr or f"Could not reach Docker or Podman over SSH on {target}."}

    final_id = existing["id"] if existing else make_host_id(label, target)
    if existing is None:
        used = {h["id"] for h in hosts}
        base = final_id
        n = 2
        while final_id in used:
            final_id = f"{base[:42]}-{n}"
            n += 1

    rec = {"id": final_id, "label": label, "target": target, "engine": detected if engine == "auto" else engine}
    updated = [rec if h["id"] == final_id else h for h in hosts] if existing else (hosts + [rec])
    try:
        _write_remote_hosts(updated, hosts_path)
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}
    return {"ok": True, "host": rec}


def cmd_remove_host(host_id: str, hosts_path: str = HOSTS_PATH) -> dict[str, Any]:
    hosts = _read_remote_hosts(hosts_path)
    remaining = [h for h in hosts if h["id"] != host_id]
    if len(remaining) == len(hosts):
        return {"ok": False, "error": "Remote host not found."}
    try:
        _write_remote_hosts(remaining, hosts_path)
    except OSError as exc:
        return {"ok": False, "error": clean_text(str(exc), 140)}
    return {"ok": True, "removed": host_id}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="dock_helper.py", add_help=False)
    sub = parser.add_subparsers(dest="cmd")

    p_snap = sub.add_parser("snapshot")
    p_snap.add_argument("--full", action="store_true")

    p_logs = sub.add_parser("logs")
    p_logs.add_argument("--host-id", required=True)
    p_logs.add_argument("--container", required=True)
    p_logs.add_argument("--tail", type=int, default=80)

    p_act = sub.add_parser("container-action")
    p_act.add_argument("--host-id", required=True)
    p_act.add_argument("--container", required=True)
    p_act.add_argument("--action", required=True)

    p_sact = sub.add_parser("stack-action")
    p_sact.add_argument("--host-id", required=True)
    p_sact.add_argument("--stack", required=True)
    p_sact.add_argument("--action", required=True)

    p_prune = sub.add_parser("prune")
    p_prune.add_argument("--host-id", required=True)

    sub.add_parser("save-host")

    p_rm = sub.add_parser("remove-host")
    p_rm.add_argument("--id", required=True)

    sub.add_parser("ssh-aliases")

    try:
        ns = parser.parse_args(argv)
    except SystemExit:
        print(json.dumps({"ok": False, "error": "Invalid arguments."}))
        return 1

    if ns.cmd == "snapshot":
        res = cmd_snapshot(full=ns.full)
    elif ns.cmd == "logs":
        res = cmd_logs(ns.host_id, ns.container, ns.tail)
    elif ns.cmd == "container-action":
        res = cmd_container_action(ns.host_id, ns.container, ns.action)
    elif ns.cmd == "stack-action":
        res = cmd_stack_action(ns.host_id, ns.stack, ns.action)
    elif ns.cmd == "prune":
        res = cmd_prune(ns.host_id)
    elif ns.cmd == "save-host":
        res = cmd_save_host(sys.stdin.read(8192))
    elif ns.cmd == "remove-host":
        res = cmd_remove_host(ns.id)
    elif ns.cmd == "ssh-aliases":
        res = {"ok": True, "aliases": parse_ssh_aliases()}
    else:
        res = {"ok": False, "error": "Unknown command."}

    print(json.dumps(res, ensure_ascii=False))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
