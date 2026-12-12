#!/usr/bin/env python3
import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HELPER_PATH = Path(__file__).resolve().parent.parent / "helpers" / "dock_helper.py"
spec = importlib.util.spec_from_file_location("dock_helper", HELPER_PATH)
assert spec and spec.loader
DH = importlib.util.module_from_spec(spec)
spec.loader.exec_module(DH)


class DockHelperTest(unittest.TestCase):
    def test_human_bytes_percent_ports_and_labels(self) -> None:
        self.assertEqual(DH.parse_human_bytes("256MiB"), 256 * 1024 * 1024)
        self.assertEqual(DH.parse_human_bytes("1.5GB (50%)"), 1_500_000_000)
        self.assertEqual(DH.parse_percent("31.42%"), 31.4)
        self.assertEqual(DH.parse_mem_usage_pair("128MiB / 2GiB"), (128 * 1024**2, 2 * 1024**3))

        ports = DH.parse_ports("0.0.0.0:8080->80/tcp, [::]:8080->80/tcp, 127.0.0.1:5432->5432/tcp", fallback_host="10.243.10.4")
        self.assertEqual(len(ports), 2)
        self.assertEqual(ports[0]["hostPort"], 8080)
        self.assertEqual(ports[0]["urlHost"], "10.243.10.4")
        self.assertEqual(ports[1]["hostPort"], 5432)
        self.assertEqual(ports[1]["urlHost"], "127.0.0.1")

        lbls = DH.parse_labels_field("com.docker.compose.project=homelab,com.docker.compose.service=caddy")
        self.assertEqual(lbls["com.docker.compose.project"], "homelab")
        self.assertEqual(lbls["com.docker.compose.service"], "caddy")

    def test_parse_containers_stats_stacks_images_and_df(self) -> None:
        ps_raw = "\n".join([
            json.dumps({
                "ID": "a91f30c18b429900",
                "Names": "caddy-edge",
                "Image": "caddy:2.9-alpine",
                "State": "running",
                "Status": "Up 14 days (healthy)",
                "Ports": "0.0.0.0:443->443/tcp",
                "Labels": "com.docker.compose.project=homelab,com.docker.compose.service=caddy",
            }),
            json.dumps({
                "ID": "7e8b21a501de7722",
                "Names": "grafana",
                "Image": "grafana/grafana:11.4",
                "State": "running",
                "Status": "Up 2 days (unhealthy)",
                "Ports": "0.0.0.0:3000->3000/tcp",
                "Labels": "com.docker.compose.project=homelab,com.docker.compose.service=grafana",
            }),
            json.dumps({
                "ID": "114b88e90f014455",
                "Names": "backup-job",
                "Image": "restic/restic:0.17",
                "State": "exited",
                "Status": "Exited (0) 3 hours ago",
                "Ports": "",
                "Labels": "com.docker.compose.project=homelab,com.docker.compose.service=backup",
            }),
        ])
        stats_raw = "\n".join([
            json.dumps({"ID": "a91f30c18b42", "CPUPerc": "1.40%", "MemUsage": "90MiB / 1GiB", "MemPerc": "8.8%"}),
            json.dumps({"ID": "7e8b21a501de", "CPUPerc": "6.20%", "MemUsage": "512MiB / 2GiB", "MemPerc": "25.0%"}),
        ])
        containers = DH.parse_containers_and_stats(
            DH.parse_json_lines_or_array(ps_raw),
            DH.parse_json_lines_or_array(stats_raw),
            host_id="ssh-prod",
            host_label="docker-prod",
            engine="docker",
            host_kind="remote",
            ssh_target="yann@10.243.10.4",
        )
        self.assertEqual(len(containers), 3)
        # Unhealthy container sorted first
        self.assertEqual(containers[0]["name"], "grafana")
        self.assertTrue(containers[0]["hasIssue"])
        self.assertEqual(containers[0]["cpuPct"], 6.2)

        stacks = DH.build_stacks(containers)
        self.assertEqual(len(stacks), 1)
        self.assertEqual(stacks[0]["name"], "homelab")
        self.assertEqual(stacks[0]["runningCount"], 2)
        self.assertEqual(stacks[0]["totalCount"], 3)
        self.assertEqual(stacks[0]["issueCount"], 1)

        imgs = DH.parse_images_list(
            [
                {"ID": "sha256:8b12a90c4e1100", "Repository": "caddy", "Tag": "2.9-alpine", "Size": "45MB"},
                {"ID": "sha256:9d10b44e0a4400", "Repository": "<none>", "Tag": "<none>", "Size": "600MB"},
            ],
            used_images={"caddy:2.9-alpine"},
            host_id="ssh-prod",
            host_label="docker-prod",
            engine="docker",
        )
        self.assertEqual(imgs[0]["dangling"], True)
        self.assertEqual(imgs[1]["inUse"], True)

        df = DH.parse_df_summary([
            {"Type": "Images", "Size": "4GB", "Reclaimable": "1GB (25%)"},
            {"Type": "Volumes", "Size": "6GB", "Reclaimable": "0B"},
        ])
        self.assertEqual(df["totalBytes"], 10_000_000_000)
        self.assertEqual(df["totalReclaimable"], 1_000_000_000)

    def test_private_hosts_file_and_ssh_quoting_security(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            hpath = os.path.join(td, "hosts.json")
            DH._write_remote_hosts(
                [{"id": "ssh-prod", "label": "prod", "target": "yann@10.243.10.4", "engine": "docker"}],
                hosts_path=hpath,
            )
            self.assertEqual(stat.S_IMODE(os.stat(hpath).st_mode), 0o600)
            self.assertEqual(len(DH._read_remote_hosts(hosts_path=hpath)), 1)

            # Group/world readable or symlink must be refused on read
            os.chmod(hpath, 0o644)
            self.assertEqual(DH._read_remote_hosts(hosts_path=hpath), [])
            os.chmod(hpath, 0o600)
            link = os.path.join(td, "link.json")
            os.symlink(hpath, link)
            self.assertEqual(DH._read_remote_hosts(hosts_path=link), [])

            # Symlinked directory refused on write
            real_d = os.path.join(td, "real")
            os.mkdir(real_d, 0o700)
            sym_d = os.path.join(td, "sym")
            os.symlink(real_d, sym_d)
            with self.assertRaises(OSError):
                DH._write_remote_hosts([], hosts_path=os.path.join(sym_d, "hosts.json"))

            # Read-only ~/.ssh/config alias scanner skips wildcards & comments
            ssh_cfg = os.path.join(td, "ssh_config")
            Path(ssh_cfg).write_text("# comment\nHost *\n  User yann\nHost docker-prod pve-condo\n  HostName 10.243.10.4\n", encoding="utf-8")
            self.assertEqual(DH.parse_ssh_aliases(ssh_cfg), ["docker-prod", "pve-condo"])

        # Remote SSH argv quotes every argument & rejects flag targets
        argv = DH.build_remote_ssh_argv("yann@10.243.10.4", ["docker", "ps", "--format", "{{json .}}"])
        self.assertIn("--", argv)
        self.assertIn("'{{json .}}'", argv[-1])
        with self.assertRaises(ValueError):
            DH.build_remote_ssh_argv("-oProxyCommand=evil", ["docker", "ps"])

    def test_streaming_byte_limit_kills_child_and_reports_error(self) -> None:
        # Overflow stdout must terminate child cleanly and return bounded error (rc=122)
        rc, out, err = DH._run_cmd(
            [sys.executable, "-c", "import sys; sys.stdout.buffer.write(b'A' * 65536); sys.stdout.buffer.flush()"],
            timeout=5.0,
            max_bytes=1024,
        )
        self.assertEqual(rc, 122)
        self.assertEqual(out, "")
        self.assertIn("safety size limit", err)

        # Overflow stderr must also terminate child cleanly
        rc2, out2, err2 = DH._run_cmd(
            [sys.executable, "-c", "import sys; sys.stderr.buffer.write(b'E' * 65536); sys.stderr.buffer.flush()"],
            timeout=5.0,
            max_bytes=4096,
            max_err_bytes=512,
        )
        self.assertEqual(rc2, 122)
        self.assertEqual(out2, "")
        self.assertIn("stderr", err2)

    def test_cli_snapshot_and_rejects_invalid_container_actions(self) -> None:
        res = subprocess.run(
            [sys.executable, "-B", str(HELPER_PATH), "snapshot"],
            capture_output=True, text=True, timeout=15, check=True,
        )
        data = json.loads(res.stdout.strip())
        self.assertTrue(data["ok"])

        bad = subprocess.run(
            [sys.executable, "-B", str(HELPER_PATH), "container-action", "--host-id", "local-podman", "--container", "-evil", "--action", "restart"],
            capture_output=True, text=True, timeout=10, check=False,
        )
        self.assertFalse(json.loads(bad.stdout.strip())["ok"])


if __name__ == "__main__":
    unittest.main()
