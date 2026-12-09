#!/usr/bin/env python3
"""Remote CLI for Autoweb over Tailscale (auto-discovers svc:autoweb)."""

import base64
import json
import os
import queue
import re
import select
import socket
import stat
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

# These constants mirror the Swift CLI; RemoteBridgeTests fails when they drift.
# Every option that takes a value (CommandRegistry.valueFlags), so the command words can be found among them.
VALUE_FLAGS = {
    "-w", "--workspace", "-p", "--profile", "-o", "--out", "--timeout",
    "--secret-cmd", "--secret-file", "--header", "--basic-auth", "--max-results",
    "--text", "--url", "--filter", "--domain", "--path", "--expires", "--same-site",
    "--type", "--status", "--body", "--content-type", "--remove-header", "--format",
    "--color-scheme", "--device", "--accuracy", "--kind", "--rp", "--dest",
    "--port", "--service", "--token", "--allow-user",
    "--baseline", "--diff-out", "--scope",
    "--timezone", "--locale", "--reduced-motion", "--user-agent", "--origin",
    "--response", "--fn", "--console",
}
# LinkInstall.skillFiles
SKILL_PATHS = {
    "claude": ".claude/skills/autoweb/SKILL.md",
    "codex": ".codex/skills/autoweb/SKILL.md",
    "antigravity": ".gemini/config/skills/autoweb/SKILL.md",
}
DEFAULT_PORT = 19415  # RemoteBridge.defaultPort
MAX_SECRET_BYTES = 4096  # SecretSource.maxBytes
SECRET_TIMEOUT = 60  # SecretSource.commandTimeout
MAX_MEDIA_BYTES = 25 << 20  # MediaFile.maxBytes

BINARY_FILE_COMMANDS = {"screenshot", "pdf", "download"}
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
            stdin=subprocess.DEVNULL,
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


def first_healthy(urls: list, timeout: float) -> str:
    """Probes all urls at once and returns the first that answers, without waiting for the slow ones."""
    if not urls:
        return ""
    results = queue.Queue()
    for url in urls:
        # Daemon threads: a probe still waiting on a dead peer never delays the answer or the exit.
        threading.Thread(target=lambda u=url: results.put(probe_health_url(u, timeout)), daemon=True).start()
    deadline = time.monotonic() + timeout + 0.5
    for _ in urls:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            hit = results.get(timeout=remaining)
        except queue.Empty:
            break
        if hit:
            return hit
    return ""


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
    except (OSError, SystemExit):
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

    candidates = [f"https://{service}.{suffix}"] if suffix else []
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

    # svc:autoweb and macOS peers first, then everything else.
    hit = first_healthy(candidates + mac_peers, 2.0) or first_healthy(other_peers, 1.5)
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


def write_private_file(path: str, content: bytes, replace_link: bool = False) -> str:
    """Writes a 0600 temp file beside path and renames it over path, so a reader never sees a partial file and a
    symlink planted at path is never written through. A link or other non-file at path is refused unless
    replace_link, which replaces the link itself."""
    abs_path = os.path.abspath(os.path.expanduser(path))
    parent = os.path.dirname(abs_path) or "."
    os.makedirs(parent, exist_ok=True)
    try:
        st = os.lstat(abs_path)
        if stat.S_ISDIR(st.st_mode):
            die(f"{abs_path} is a directory")
        if not stat.S_ISREG(st.st_mode) and not (replace_link and stat.S_ISLNK(st.st_mode)):
            die(f"{abs_path} is a symbolic link or special file; not written")
    except FileNotFoundError:
        pass
    tmp = os.path.join(parent, f".autoweb-tmp-{os.getpid()}-{os.urandom(6).hex()}")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        try:
            os.fchmod(fd, 0o600)
            view = memoryview(content)
            written = 0
            while written < len(content):
                written += os.write(fd, view[written:])
        finally:
            os.close(fd)
        os.replace(tmp, abs_path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return abs_path


def default_download_path(name: str) -> str:
    safe = os.path.basename(name).replace(":", "_").lstrip(".") or "download"
    folder = os.path.expanduser("~/.local/share/autoweb/downloads")
    os.makedirs(folder, mode=0o700, exist_ok=True)
    stem, ext = os.path.splitext(safe)
    candidate = os.path.join(folder, safe)
    n = 1
    while os.path.lexists(candidate):
        n += 1
        candidate = os.path.join(folder, f"{stem} ({n}){ext}")
    return candidate


def first_line(raw: bytes, what: str) -> str:
    """The secret is the first line, at most MAX_SECRET_BYTES long, as SecretSource.firstLine reads it."""
    if len(raw) > MAX_SECRET_BYTES and b"\n" not in raw[:MAX_SECRET_BYTES]:
        die(f"the secret is over {MAX_SECRET_BYTES} bytes")
    line = raw[:MAX_SECRET_BYTES].split(b"\n", 1)[0].rstrip(b"\r").decode("utf-8", errors="replace")
    if not line:
        die(f"{what} gave an empty secret")
    return line


def read_secret_cmd(cmd: str) -> str:
    """Runs cmd with no stdin and reads at most MAX_SECRET_BYTES + 1 bytes of its stdout within SECRET_TIMEOUT.
    Only a command that exits 0 gives a secret, unless its output already passed the limit."""
    proc = subprocess.Popen(["/bin/sh", "-c", cmd], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
    deadline = time.monotonic() + SECRET_TIMEOUT
    fd = proc.stdout.fileno()
    data = b""
    exited_at = None
    try:
        while len(data) <= MAX_SECRET_BYTES:
            now = time.monotonic()
            if now >= deadline:
                die(f"--secret-cmd timed out after {SECRET_TIMEOUT} s")
            if proc.poll() is not None:
                exited_at = exited_at or now
                # A grandchild may hold stdout open after the command exits; its output is not the command's.
                if now - exited_at > 0.2:
                    break
            ready, _, _ = select.select([fd], [], [], min(0.1, deadline - now))
            if not ready:
                continue
            chunk = os.read(fd, MAX_SECRET_BYTES + 1 - len(data))
            if not chunk:
                break
            data += chunk
        if len(data) > MAX_SECRET_BYTES:
            return first_line(data, "--secret-cmd")
        try:
            status = proc.wait(timeout=max(0.0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            die(f"--secret-cmd timed out after {SECRET_TIMEOUT} s")
        if status != 0:
            die(f"--secret-cmd exited with status {status}" if status > 0 else "--secret-cmd was killed")
        return first_line(data, "--secret-cmd")
    finally:
        proc.stdout.close()
        if proc.poll() is None:
            proc.kill()
            proc.wait()


def read_secret_file(path: str) -> str:
    abs_path = os.path.abspath(os.path.expanduser(path))
    try:
        with open(abs_path, "rb") as f:
            raw = f.read(MAX_SECRET_BYTES + 1)
    except OSError:
        die(f"cannot read {abs_path}")
    return first_line(raw, abs_path)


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
        try:
            write_private_file(target, body)
            os.chmod(target, 0o755)
        except OSError as e:
            die(f"could not update {target}: {e}")
        print(f"updated {target} from {base_url}")
        sys.exit(0)
    die("usage: autoweb remote status | update")


def is_autoweb_skill(data: bytes) -> bool:
    """The frontmatter test of SkillContent.isAutowebSkill: `name: autoweb` on one of the two lines after `---`."""
    if not data.startswith(b"---\n"):
        return False
    return b"name: autoweb" in data.split(b"\n", 3)[1:3]


def handle_install_skill(args: list, base_url: str) -> None:
    agent = None
    dest = None
    force = False
    i = 2
    while i < len(args):
        tok = args[i]
        if tok == "--force":
            force = True
        elif tok == "--dest":
            if i + 1 >= len(args):
                die("--dest needs a value")
            dest = args[i + 1]
            i += 1
        elif tok.startswith("--dest="):
            dest = tok.split("=", 1)[1]
        elif tok.startswith("-"):
            die(f"install skill does not take {tok}; run autoweb help install skill")
        elif agent is None:
            agent = tok
        else:
            die("usage: autoweb install skill [agent]")
        i += 1
    if agent is not None and agent not in list(SKILL_PATHS) + ["all"]:
        die(f"install skill takes {', '.join(SKILL_PATHS)} or all, not '{agent}'")
    if dest and agent == "all":
        die("--dest names one file; name one agent: claude, codex or antigravity")
    status, body = http_request(f"{base_url}/v1/skill", timeout=15)
    if status != 200:
        die(f"failed to fetch skill from {base_url} (HTTP {status})")
    home = os.path.expanduser("~")
    if dest:
        targets = [os.path.abspath(os.path.expanduser(dest))]
    elif agent in (None, "all"):
        targets = [os.path.join(home, p) for p in SKILL_PATHS.values()]
    else:
        targets = [os.path.join(home, SKILL_PATHS[agent])]
    print("### Skill")
    for path in targets:
        try:
            st = os.lstat(path)
        except FileNotFoundError:
            st = None
        if st is not None:
            if stat.S_ISDIR(st.st_mode):
                die(f"{path} is a folder; not replaced")
            if stat.S_ISREG(st.st_mode):
                # A regular file is read, never a link: the read cannot leave the skill folder.
                with open(path, "rb") as f:
                    existing = f.read()
                if existing == body:
                    print(f"- {path} was already up to date")
                    continue
                if not force and not is_autoweb_skill(existing):
                    die(f"{path} is a file autoweb did not write; left alone (--force replaces it)")
            elif not force:
                die(f"{path} is a link or special file, not autoweb's; left alone (--force replaces it)")
        write_private_file(path, body, replace_link=force)
        print(f"- {'replaced' if st is not None else 'installed'} {path}")
    sys.exit(0)


def split_argv(argv: list):
    """Extracts client-side flags (-o/--out, --secret-cmd, --secret-file) and locates the command words. Secrets are
    only located here; main reads them once it knows the request is not for help."""
    cleaned = []
    local_out = None
    secret_source = None
    timeout_override = None
    hide_dashboard = False
    wants_help = False
    wants_json = False
    i = 0
    end_of_opts = False
    positionals = []
    pos_indices = []

    def set_secret(kind: str, value: str) -> None:
        nonlocal secret_source
        if secret_source is not None:
            die("use --secret-cmd or --secret-file, not both")
        secret_source = (kind, value)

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
        name, has_inline, inline = tok.partition("=") if tok.startswith("--") else (tok, "", "")
        if name in ("-o", "--out", "--secret-cmd", "--secret-file"):
            if has_inline:
                value = inline
                i += 1
            elif i + 1 < len(argv):
                value = argv[i + 1]
                i += 2
            else:
                die(f"{name} needs a value")
            if name in ("-o", "--out"):
                local_out = value
            else:
                set_secret(name, value)
            continue
        if name in ("-h", "--help"):
            wants_help = True
        if name == "--json":
            wants_json = True
        if name == "--timeout":
            raw = inline if has_inline else (argv[i + 1] if i + 1 < len(argv) else "")
            try:
                timeout_override = int(raw)
            except ValueError:
                pass
        if name == "--hide":
            hide_dashboard = True
        if name in VALUE_FLAGS and not has_inline:
            cleaned.append(tok)
            if i + 1 < len(argv):
                cleaned.append(argv[i + 1])
                i += 2
                continue
            i += 1
            continue
        if tok.startswith("-") and len(tok) > 1:
            cleaned.append(tok)
            i += 1
            continue
        pos_indices.append(len(cleaned))
        positionals.append(tok)
        cleaned.append(tok)
        i += 1

    wants_help = wants_help or not positionals or positionals[0] == "help"
    return cleaned, positionals, pos_indices, local_out, secret_source, timeout_override, hide_dashboard, wants_json, wants_help


def read_upload(path: str, what: str) -> tuple:
    fpath = os.path.abspath(os.path.expanduser(path))
    try:
        with open(fpath, "rb") as f:
            data = f.read(MAX_MEDIA_BYTES + 1) if what == "media" else f.read()
    except OSError:
        die(f"cannot read {path}")
    return os.path.basename(fpath), data


def main() -> None:
    raw_argv = sys.argv[1:]
    base_url = discover_url()

    if raw_argv and raw_argv[0] == "remote":
        handle_remote_subcommand(raw_argv, base_url)
    if len(raw_argv) >= 2 and raw_argv[0] == "install" and raw_argv[1] == "skill" and "-h" not in raw_argv and "--help" not in raw_argv:
        handle_install_skill(raw_argv, base_url)

    cleaned, positionals, pos_indices, local_out, secret_source, timeout_override, hide_dashboard, wants_json, wants_help = split_argv(raw_argv)
    cmd0 = positionals[0] if positionals else ""
    cmd2 = " ".join(positionals[:2]) if len(positionals) >= 2 else ""

    secret = None
    if secret_source is not None and not wants_help:
        kind, value = secret_source
        secret = read_secret_cmd(value) if kind == "--secret-cmd" else read_secret_file(value)

    uploads = []
    want_file = False
    want_output_text = False

    if wants_help:
        pass
    elif cmd0 == "upload" and len(positionals) >= 3:
        for idx in range(2, len(positionals)):
            name, data = read_upload(positionals[idx], "upload")
            uploads.append({"name": name or "upload", "data": base64.b64encode(data).decode("ascii")})
            cleaned[pos_indices[idx]] = name
    elif cmd2 == "state load" and len(positionals) >= 3:
        name, data = read_upload(positionals[2], "state")
        uploads.append({"name": name or "state.json", "data": base64.b64encode(data).decode("ascii")})
        cleaned[pos_indices[2]] = name
    elif cmd2 == "media set" and len(positionals) >= 3 and positionals[2] != "pattern":
        name, data = read_upload(positionals[2], "media")
        if len(data) > MAX_MEDIA_BYTES:
            die(f"{positionals[2]} is over {MAX_MEDIA_BYTES >> 20} MB; media set takes files up to {MAX_MEDIA_BYTES >> 20} MB")
        uploads.append({"name": name or "media", "data": base64.b64encode(data).decode("ascii")})
        cleaned[pos_indices[2]] = name
    elif cmd0 == "pdf":
        if local_out is None and len(positionals) >= 2:
            local_out = positionals[1]
            del cleaned[pos_indices[1]]
        want_file = True
    elif cmd2 == "net export":
        if local_out is None and len(positionals) >= 3:
            local_out = positionals[2]
            del cleaned[pos_indices[2]]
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
            placeholder = file_obj.get("placeholder")
            if placeholder:
                # The host put a unique token where the path goes; in --json output the path must be escaped.
                shown = json.dumps(saved)[1:-1] if wants_json else saved
                stdout = stdout.replace(placeholder, shown)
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
