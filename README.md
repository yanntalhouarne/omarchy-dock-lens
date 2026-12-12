# DockLens — Docker & Podman Cockpit for Omarchy

![DockLens Preview](preview.png)

A native, theme-aware container cockpit for `omarchy-shell` that brings **local Docker**, **rootless Podman**, and **remote SSH container hosts** (over LAN, ZeroTier, Tailscale, WireGuard, or `~/.ssh/config`) into one unified top-bar dashboard.

## Features

- **Unified Bar Indicator** — crisp monochrome container emblem with live `running/total` count and automatic amber/red alert indicators when any container becomes `unhealthy`, starts crash-looping, or a remote host drops offline.
- **Multi-Host Switcher** — automatically detects local Docker and rootless Podman runtimes alongside up to 8 remote SSH container hosts (`All · Local Podman · docker-prod`) with 1-click suggestions from `~/.ssh/config`.
- **Aligned CPU & RAM Usage Bars** — every running container card displays color-coded inline CPU and RAM progress bars with live percentages and compact usage (`256M/1G`), plus a whole-host summary strip.
- **1-Click Workflows** — open clickable published ports (`:8080`, `:3000`, `:443`) straight in your browser, launch interactive container shells (`exec -it`) in your terminal, tail recent logs inline right inside the panel, or copy container IDs and logs via `wl-copy` stdin.
- **Compose Stacks & Podman Pods** — auto-groups containers by Compose project (`com.docker.compose.project`) or Podman pod with rolled-up CPU/RAM meters and 2-click guarded **Start / Restart / Stop**.
- **Storage Breakdown & Safe Prune** — visual footprint bars across Images, Containers, Volumes, and Build Cache, plus 2-click guarded **Prune Dangling** (removes only unused dangling images and exited containers — active volumes and tagged images are never touched).
- **Keyboard-First & Multilingual** — native Wayland `KeyboardPanel` (`↑`/`↓` select, `Enter` shell, `L` inline logs, `R` refresh, `1`–`4` tabs, `/` search, `Esc` close) and 7 built-in languages (`en`, `da`, `de`, `es`, `fr`, `ja`, `pt-BR`).

## Requirements

- **Omarchy** (`omarchy-shell`)
- **Python 3** (standard library only — zero external packages)
- At least one of:
  - `podman` (works rootless out of the box)
  - `docker` (with user access to the local Docker socket)
  - `ssh` (for remote Docker/Podman hosts using your existing SSH keys/agent)
- Optional: `xdg-terminal-exec` (interactive container shells), `wl-copy` (clipboard copy)

## Installation

Install directly from the Omarchy Plugin Marketplace or via the CLI:

```bash
omarchy plugin install https://github.com/yanntalhouarne/omarchy-dock-lens
```

Then enable **DockLens** in your Omarchy bar settings.

## Removal

```bash
omarchy plugin remove io.github.yanntalhouarne.dock-lens
```

Optional cleanup of saved remote SSH host list (no secrets are stored):

```bash
rm -rf ~/.config/omarchy/dock-lens
```

## Security & Privacy

- **Zero secrets stored** — remote SSH hosts rely strictly on your existing OpenSSH keys / `ssh-agent` (`BatchMode=yes`), and `~/.config/omarchy/dock-lens/hosts.json` is stored privately at `0600` using atomic `mkstemp` writes and `O_NOFOLLOW` + uid/permission checks on read.
- **Strict input validation & quoting** — container IDs, stack names, ports, and SSH targets are strictly validated before execution, every remote argument is individually quoted with `shlex.quote`, and every subprocess has hard wall-clock deadlines plus a panel watchdog timer.
- **Safe QML text & guarded writes** — all dynamic container names, images, and logs render through `Text.PlainText`, all tooltips are neutralized, clipboard copies stream via `wl-copy` stdin, and destructive/disruptive controls require 2-click confirmation (or can be hidden entirely with Read-Only Mode).

## License

MIT — see [LICENSE](LICENSE).
