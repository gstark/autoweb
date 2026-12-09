import Foundation

/// The standalone, zero-dependency Python 3 client served at `GET /v1/cli` for remote Linux (and macOS) machines
/// reaching Autoweb over Tailscale (`svc:autoweb`).
public enum RemoteCLI {
    public static let script = #"""
#!/usr/bin/env python3
"""Remote CLI for Autoweb over Tailscale (auto-discovers svc:autoweb)."""

import base64
import concurrent.futures
import json
import os
import re
import socket
import stat
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request


VALUE_FLAGS = {
    "-w", "--workspace", "-p", "--profile", "-o", "--out", "--timeout",
    "--max-results", "--header", "--basic-auth", "--text", "--url", "--filter",
    "--domain", "--path", "--expires", "--same-site", "--type", "--status",
    "--body", "--content-type", "--remove-header", "--format", "--color-scheme",
    "--device", "--accuracy", "--kind", "--rp", "--dest",
}
BINARY_FILE_COMMANDS = {"screenshot", "pdf", "download"}
DEFAULT_PORT = 19415
MAX_SECRET_BYTES = 16 * 1024
MAX_MEDIA_BYTES = 25 * 1024 * 1024
CACHE_PATH = os.path.expanduser("~/.cache/autoweb/remote-url")


def die(msg: str) -> None:
    sys.stderr.write(f"autoweb: {msg}\n")
    sys.exit(1)


def default_workspace() -> str:
    env_ws = os.environ.get("AUTOWEB_WORKSPACE", "").strip()
    if env_ws:
        return env_ws
    host = socket.gethostname().split(".")[0]
    cleaned = re.sub(r"[^a-zA-Z0-9._-]", "-", host).strip("-")
    return cleaned or "remote"


def tailscale_status() -> dict:
    try:
        out = subprocess.check_output(
            ["tailscale", "status", "--json"],
            stderr=subprocess.DEVNULL,
            timeout=3,
        )
        return json.loads(out.decode("utf-8", errors="replace"))
    except Exception:
        return {}


def tailscale_magic_dns_suffix(status_data: dict) -> str:
    suffix = (status_data.get("MagicDNSSuffix") or "").strip().strip(".")
    if suffix:
        return suffix
    try:
        with open("/etc/resolv.conf", "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                parts = line.strip().split()
                if len(parts) >= 2 and parts[0] in ("search", "domain"):
                    for dom in parts[1:]:
                        dom = dom.strip(".")
                        if dom.endswith(".ts.net"):
                            return dom
    except Exception:
        pass
    return ""


def probe_health_url(url: str, timeout: float = 1.5):
    try:
        req = urllib.request.Request(f"{url}/v1/health", headers={"User-Agent": "autoweb-remote-cli/1"})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if resp.status == 200:
                info = json.loads(resp.read().decode("utf-8"))
                if info.get("service") == "autoweb" and info.get("ok"):
                    return url
    except Exception:
        return None
    return None


def read_cached_url() -> str:
    try:
        with open(CACHE_PATH, "r", encoding="utf-8") as f:
            return f.read().strip().rstrip("/")
    except OSError:
        return ""


def write_cached_url(url: str) -> None:
    try:
        os.makedirs(os.path.dirname(CACHE_PATH), mode=0o700, exist_ok=True)
        write_private_file(CACHE_PATH, (url + "\n").encode("utf-8"))
    except OSError:
        pass


def clear_cached_url() -> None:
    try:
        os.unlink(CACHE_PATH)
    except OSError:
        pass


def discover_url(force_refresh: bool = False) -> str:
    explicit = os.environ.get("AUTOWEB_URL", "").strip().rstrip("/")
    if explicit:
        return explicit

    if not force_refresh:
        cached = read_cached_url()
        if cached:
            return cached

    service = os.environ.get("AUTOWEB_SERVICE", "autoweb").strip() or "autoweb"
    port = int(os.environ.get("AUTOWEB_PORT", str(DEFAULT_PORT)))
    st = tailscale_status()
    suffix = tailscale_magic_dns_suffix(st)

    candidates = []
    if suffix:
        candidates.append(f"https://{service}.{suffix}")

    mac_peers = []
    other_peers = []
    for peer in (st.get("Peer") or {}).values():
        if not peer.get("Online"):
            continue
        dns = (peer.get("DNSName") or "").strip().rstrip(".")
        if not dns:
            continue
        url = f"https://{dns}:{port}"
        if (peer.get("OS") or "").lower() == "macos":
            mac_peers.append(url)
        else:
            other_peers.append(url)
    self_dns = ((st.get("Self") or {}).get("DNSName") or "").strip().rstrip(".")
    if self_dns:
        other_peers.append(f"https://{self_dns}:{port}")

    ordered = candidates + mac_peers + other_peers
    if ordered:
        # Check svc:autoweb and macOS peers first in parallel.
        first_batch = candidates + mac_peers
        if first_batch:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(first_batch))) as pool:
                futures = [pool.submit(probe_health_url, u, 2.0) for u in first_batch]
                for fut in futures:
                    hit = fut.result()
                    if hit:
                        write_cached_url(hit)
                        return hit
        if other_peers:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(8, len(other_peers))) as pool:
                futures = [pool.submit(probe_health_url, u, 1.5) for u in other_peers]
                for fut in futures:
                    hit = fut.result()
                    if hit:
                        write_cached_url(hit)
                        return hit

    if candidates:
        return candidates[0]
    die(
        "could not discover an Autoweb host on Tailscale; ensure `autoweb serve install` is running on your Mac "
        "or set AUTOWEB_URL (e.g. https://<mac>.<tailnet>.ts.net:19415)"
    )
    return ""


def auth_headers() -> dict:
    headers = {"User-Agent": "autoweb-remote-cli/1"}
    token = os.environ.get("AUTOWEB_TOKEN", "").strip()
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return headers


def http_request(url: str, data: bytes = None, timeout: int = 130, allow_retry: bool = True) -> tuple:
    headers = auth_headers()
    if data is not None:
        headers["Content-Type"] = "application/json; charset=utf-8"
    req = urllib.request.Request(url, data=data, headers=headers, method="POST" if data is not None else "GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
    except urllib.error.URLError as e:
        if allow_retry and not os.environ.get("AUTOWEB_URL") and read_cached_url():
            old_base = read_cached_url()
            clear_cached_url()
            new_base = discover_url(force_refresh=True)
            if new_base != old_base and url.startswith(old_base):
                return http_request(new_base + url[len(old_base):], data=data, timeout=timeout, allow_retry=False)
        die(
            f"cannot reach Autoweb at {url}: {e.reason}. "
            "On your Mac, run `autoweb serve install` (or `autoweb serve start`)."
        )
    except TimeoutError:
        die(f"timed out waiting for Autoweb at {url}")
    return 0, b""


def write_private_file(path: str, content: bytes) -> str:
    abs_path = os.path.abspath(os.path.expanduser(path))
    parent = os.path.dirname(abs_path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    fd = os.open(abs_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.fchmod(fd, 0o600)
        view = memoryview(content)
        written = 0
        while written < len(content):
            written += os.write(fd, view[written:])
    finally:
        os.close(fd)
    return abs_path


def default_download_path(name: str) -> str:
    safe = os.path.basename(name).replace(":", "_").lstrip(".") or "download"
    folder = os.path.expanduser("~/.local/share/autoweb/downloads")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    stem, ext = os.path.splitext(safe)
    candidate = os.path.join(folder, safe)
    n = 1
    while os.path.exists(candidate):
        n += 1
        candidate = os.path.join(folder, f"{stem} ({n}){ext}")
    return candidate


def read_secret_cmd(cmd: str) -> str:
    proc = subprocess.Popen(
        ["/bin/sh", "-c", cmd],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    assert proc.stdout is not None
    chunks = []
    total = 0
    while total < MAX_SECRET_BYTES:
        data = proc.stdout.read(min(4096, MAX_SECRET_BYTES - total))
        if not data:
            break
        chunks.append(data)
        total += len(data)
        if b"\n" in data:
            break
    try:
        proc.stdout.close()
    except Exception:
        pass
    try:
        proc.wait(timeout=10)
    except subprocess.TimeoutExpired:
        proc.kill()
        die("--secret-cmd timed out")
    raw = b"".join(chunks).split(b"\n", 1)[0].rstrip(b"\r").decode("utf-8", errors="replace")
    if proc.returncode != 0 and not raw:
        err = (proc.stderr.read().decode("utf-8", errors="replace").strip() if proc.stderr else "")
        die(f"--secret-cmd failed: {err or f'exit {proc.returncode}'}")
    if not raw:
        die("--secret-cmd produced an empty secret")
    return raw


def read_secret_file(path: str) -> str:
    abs_path = os.path.abspath(os.path.expanduser(path))
    try:
        with open(abs_path, "rb") as f:
            raw = f.read(MAX_SECRET_BYTES)
    except OSError as e:
        die(f"cannot read secret file {path}: {e.strerror}")
    line = raw.split(b"\n", 1)[0].rstrip(b"\r").decode("utf-8", errors="replace")
    if not line:
        die(f"secret file {path} is empty")
    return line


def handle_remote_subcommand(args: list, base_url: str) -> None:
    sub = args[1] if len(args) > 1 else "status"
    if sub == "status":
        base_url = discover_url(force_refresh=not os.environ.get("AUTOWEB_URL"))
        status, body = http_request(f"{base_url}/v1/health", timeout=10)
        if status != 200:
            die(f"health check failed (HTTP {status}): {body.decode('utf-8', errors='replace')}")
        info = json.loads(body.decode("utf-8"))
        print(f"Endpoint:  {base_url}")
        print(f"Host:      {info.get('host', '?')}")
        print(f"Version:   {info.get('version', '?')}")
        print(f"Workspace: {default_workspace()} (default)")
        sys.exit(0)
    if sub == "update":
        status, body = http_request(f"{base_url}/v1/cli", timeout=15)
        if status != 200 or not body.startswith(b"#!/usr/bin/env python3"):
            die(f"failed to fetch updated CLI (HTTP {status})")
        target = os.path.realpath(os.path.abspath(__file__))
        parent = os.path.dirname(target)
        fd, tmp = tempfile.mkstemp(prefix=".autoweb-update-", dir=parent)
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(body)
            os.chmod(tmp, 0o755)
            os.replace(tmp, target)
        except Exception as e:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            die(f"could not update {target}: {e}")
        print(f"updated {target} from {base_url}")
        sys.exit(0)
    die("usage: autoweb remote status | update")


def handle_install_skill(args: list, base_url: str) -> None:
    agent = "all"
    dest = None
    force = False
    i = 2
    while i < len(args):
        tok = args[i]
        if tok == "--force":
            force = True
        elif tok == "--dest" and i + 1 < len(args):
            dest = args[i + 1]
            i += 1
        elif tok.startswith("--dest="):
            dest = tok.split("=", 1)[1]
        elif not tok.startswith("-"):
            agent = tok
        i += 1
    if agent not in ("claude", "codex", "antigravity", "all"):
        die(f"install skill takes claude, codex, antigravity or all, not '{agent}'")
    status, body = http_request(f"{base_url}/v1/skill", timeout=15)
    if status != 200:
        die(f"failed to fetch skill from {base_url} (HTTP {status})")
    home = os.path.expanduser("~")
    by_agent = {
        "claude": os.path.join(home, ".claude/skills/autoweb/SKILL.md"),
        "codex": os.path.join(home, ".codex/skills/autoweb/SKILL.md"),
        "antigravity": os.path.join(home, ".gemini/config/skills/autoweb/SKILL.md"),
    }
    targets = [os.path.abspath(os.path.expanduser(dest))] if dest else (
        list(by_agent.values()) if agent == "all" else [by_agent[agent]]
    )
    print("### Skill")
    for path in targets:
        if os.path.exists(path) and not force:
            with open(path, "rb") as f:
                existing = f.read()
            if existing == body:
                print(f"- {path} was already up to date")
                continue
            if not existing.startswith(b"---\nname: autoweb\n"):
                die(f"{path} is not an autoweb skill; pass --force to replace it")
        write_private_file(path, body)
        print(f"- installed {path}")
    sys.exit(0)


def split_argv(argv: list):
    """Extract client-side flags (-o/--out, --secret-cmd, --secret-file) and locate command tokens."""
    cleaned = []
    local_out = None
    secret = None
    timeout_override = None
    hide_dashboard = False
    i = 0
    end_of_opts = False
    positionals = []
    pos_indices = []

    while i < len(argv):
        tok = argv[i]
        if end_of_opts:
            pos_indices.append(len(cleaned))
            positionals.append(tok)
            cleaned.append(tok)
            i += 1
            continue
        if tok == "--":
            end_of_opts = True
            cleaned.append(tok)
            i += 1
            continue
        if tok in ("-o", "--out"):
            if i + 1 >= len(argv):
                die(f"{tok} needs a path")
            local_out = argv[i + 1]
            i += 2
            continue
        if tok.startswith("--out="):
            local_out = tok.split("=", 1)[1]
            i += 1
            continue
        if tok == "--secret-cmd":
            if i + 1 >= len(argv):
                die("--secret-cmd needs a command")
            if secret is not None:
                die("use either --secret-cmd or --secret-file, not both")
            secret = read_secret_cmd(argv[i + 1])
            i += 2
            continue
        if tok.startswith("--secret-cmd="):
            if secret is not None:
                die("use either --secret-cmd or --secret-file, not both")
            secret = read_secret_cmd(tok.split("=", 1)[1])
            i += 1
            continue
        if tok == "--secret-file":
            if i + 1 >= len(argv):
                die("--secret-file needs a path")
            if secret is not None:
                die("use either --secret-cmd or --secret-file, not both")
            secret = read_secret_file(argv[i + 1])
            i += 2
            continue
        if tok.startswith("--secret-file="):
            if secret is not None:
                die("use either --secret-cmd or --secret-file, not both")
            secret = read_secret_file(tok.split("=", 1)[1])
            i += 1
            continue
        if tok == "--timeout" and i + 1 < len(argv):
            try:
                timeout_override = int(argv[i + 1])
            except ValueError:
                pass
            cleaned.extend([tok, argv[i + 1]])
            i += 2
            continue
        if tok.startswith("--timeout="):
            try:
                timeout_override = int(tok.split("=", 1)[1])
            except ValueError:
                pass
            cleaned.append(tok)
            i += 1
            continue
        if tok == "--hide":
            hide_dashboard = True
            cleaned.append(tok)
            i += 1
            continue
        if tok in VALUE_FLAGS:
            cleaned.append(tok)
            if i + 1 < len(argv):
                cleaned.append(argv[i + 1])
                i += 2
                continue
            i += 1
            continue
        if tok.startswith("-"):
            cleaned.append(tok)
            i += 1
            continue
        pos_indices.append(len(cleaned))
        positionals.append(tok)
        cleaned.append(tok)
        i += 1

    return cleaned, positionals, pos_indices, local_out, secret, timeout_override, hide_dashboard


def main() -> None:
    raw_argv = sys.argv[1:]
    base_url = discover_url()

    if raw_argv and raw_argv[0] == "remote":
        handle_remote_subcommand(raw_argv, base_url)
    if len(raw_argv) >= 2 and raw_argv[0] == "install" and raw_argv[1] == "skill":
        handle_install_skill(raw_argv, base_url)

    cleaned, positionals, pos_indices, local_out, secret, timeout_override, hide_dashboard = split_argv(raw_argv)
    cmd0 = positionals[0] if positionals else ""
    cmd2 = " ".join(positionals[:2]) if len(positionals) >= 2 else ""

    uploads = []
    want_file = False
    want_output_text = False

    if cmd0 == "upload" and len(positionals) >= 3:
        for idx_in_pos in range(2, len(positionals)):
            fpath = os.path.abspath(os.path.expanduser(positionals[idx_in_pos]))
            try:
                with open(fpath, "rb") as f:
                    data = f.read()
            except OSError:
                die(f"no such file: {positionals[idx_in_pos]}")
            name = os.path.basename(fpath) or "upload"
            uploads.append({"name": name, "data": base64.b64encode(data).decode("ascii")})
            cleaned[pos_indices[idx_in_pos]] = name
    elif cmd2 == "state load" and len(positionals) >= 3:
        fpath = os.path.abspath(os.path.expanduser(positionals[2]))
        try:
            with open(fpath, "rb") as f:
                data = f.read()
        except OSError:
            die(f"cannot read {positionals[2]}")
        name = os.path.basename(fpath) or "state.json"
        uploads.append({"name": name, "data": base64.b64encode(data).decode("ascii")})
        cleaned[pos_indices[2]] = name
    elif cmd2 == "media set" and len(positionals) >= 3 and positionals[2] != "pattern":
        fpath = os.path.abspath(os.path.expanduser(positionals[2]))
        try:
            with open(fpath, "rb") as f:
                data = f.read()
        except OSError:
            die(f"cannot read {positionals[2]}")
        if len(data) > MAX_MEDIA_BYTES:
            die(f"{positionals[2]} is {len(data) >> 20} MB; media set takes files up to 25 MB")
        name = os.path.basename(fpath) or "media"
        uploads.append({"name": name, "data": base64.b64encode(data).decode("ascii")})
        cleaned[pos_indices[2]] = name
    elif cmd0 == "pdf":
        if local_out is None and len(positionals) >= 2:
            local_out = positionals[1]
            del cleaned[pos_indices[1]]
        want_file = True
    elif cmd2 == "state save":
        if local_out is None and len(positionals) >= 3:
            local_out = positionals[2]
            del cleaned[pos_indices[2]]
        if local_out is not None:
            want_output_text = True
    elif cmd0 in BINARY_FILE_COMMANDS:
        want_file = True
    elif cmd0 == "dashboard" and not hide_dashboard and local_out is not None:
        want_file = True
    elif local_out is not None:
        want_output_text = True

    out_label = os.path.abspath(os.path.expanduser(local_out)) if local_out else None
    payload = {
        "argv": cleaned,
        "defaultWorkspace": default_workspace(),
        "wantFile": want_file,
        "wantOutputText": want_output_text,
        "instant": os.environ.get("AUTOWEB_INSTANT") == "1",
    }
    if uploads:
        payload["uploads"] = uploads
    if out_label:
        payload["outLabel"] = out_label
    if secret is not None:
        payload["secret"] = secret

    http_timeout = (timeout_override if timeout_override is not None else (600 if cmd0 == "ask" else 120)) + 20
    status, body = http_request(
        f"{base_url}/v1/exec",
        data=json.dumps(payload).encode("utf-8"),
        timeout=http_timeout,
    )
    if status != 200:
        try:
            err = json.loads(body.decode("utf-8")).get("error")
        except Exception:
            err = body.decode("utf-8", errors="replace").strip()
        die(err or f"HTTP {status}")

    resp = json.loads(body.decode("utf-8"))
    stdout = resp.get("stdout", "")
    stderr = resp.get("stderr", "")

    if resp.get("ok"):
        file_obj = resp.get("file")
        if file_obj and file_obj.get("data") is not None:
            raw_bytes = base64.b64decode(file_obj["data"])
            dest = out_label or default_download_path(file_obj.get("name") or "output")
            saved = write_private_file(dest, raw_bytes)
            if not out_label and file_obj.get("name"):
                stdout = stdout.replace(file_obj["name"], saved, 1)
        elif resp.get("outputText") is not None and out_label:
            write_private_file(out_label, resp["outputText"].encode("utf-8"))

    if secret and len(secret) >= 4:
        stdout = stdout.replace(secret, "<hidden>")
        stderr = stderr.replace(secret, "<hidden>")

    if stderr:
        sys.stderr.write(stderr)
    if stdout:
        sys.stdout.write(stdout)
    sys.exit(int(resp.get("exitCode", 0 if resp.get("ok") else 1)))


if __name__ == "__main__":
    main()
"""#
}
