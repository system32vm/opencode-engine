"""Assemble and publish one engine bundle from the official upstream binary.

Weekly CI: if anomalyco/opencode published a newer version than our latest
engine-* release, download its linux-arm64-musl binary (verified against the
official SHA256SUMS), add Alpine's musl loader/libraries/patchelf, patch the
loader's DNS paths, smoke-test under qemu-aarch64, and publish the bundle.
"""
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
UPSTREAM_REPO = "anomalyco/opencode"
UA = {"User-Agent": "opencode-engine-ci"}


def get(url: str) -> bytes:
    print("GET", url, flush=True)
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=300) as r:
        return r.read()


def gh(args: list[str]) -> subprocess.CompletedProcess:
    return subprocess.run(["gh", *args], capture_output=True, text=True)


def latest_upstream_version() -> str:
    result = gh(["api", f"repos/{UPSTREAM_REPO}/releases/latest", "--jq", ".tag_name"])
    if result.returncode == 0 and result.stdout.strip():
        return result.stdout.strip().removeprefix("v")
    data = json.loads(get(f"https://api.github.com/repos/{UPSTREAM_REPO}/releases/latest"))
    return data["tag_name"].removeprefix("v")


def already_published(version: str) -> bool:
    result = gh(["release", "view", f"engine-{version}", "-R", os.environ.get("GITHUB_REPOSITORY", "system32vm/opencode-engine"), "--json", "assets"])
    if result.returncode != 0:
        return False
    try:
        names = [a["name"] for a in json.loads(result.stdout)["assets"]]
    except (json.JSONDecodeError, KeyError, TypeError):
        return False
    return f"opencode-termux-{version}-aarch64.tar.gz" in names


def sha256_hex(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def alpine_index() -> tuple[str, dict[str, str]]:
    listing = get("https://dl-cdn.alpinelinux.org/alpine/").decode("utf-8", "replace")
    versions = [tuple(map(int, v.split("."))) for v in re.findall(r'href="v(\d+\.\d+)/"', listing)]
    av = ".".join(map(str, max(versions)))
    raw = tarfile.open(fileobj=io.BytesIO(get(
        f"https://dl-cdn.alpinelinux.org/alpine/v{av}/main/aarch64/APKINDEX.tar.gz")), mode="r:gz")
    index = raw.extractfile("APKINDEX").read().decode("utf-8", "replace")
    pkgs = {}
    for block in index.split("\n\n"):
        fields = dict(line.split(":", 1) for line in block.splitlines() if ":" in line)
        if "P" in fields and "V" in fields:
            pkgs[fields["P"]] = fields["V"]
    return av, pkgs


def apk_files(av: str, pkgs: dict[str, str], name: str) -> dict[str, bytes]:
    fname = f"{name}-{pkgs[name]}.apk"
    data = get(f"https://dl-cdn.alpinelinux.org/alpine/v{av}/main/aarch64/{fname}")
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tf:
        return {m.name: tf.extractfile(m).read() for m in tf.getmembers() if m.isfile()}


def main() -> int:
    version = latest_upstream_version()
    print("upstream:", version)
    if already_published(version):
        print("already published, nothing to do")
        return 0
    repo = os.environ.get("GITHUB_REPOSITORY", "system32vm/opencode-engine")
    with tempfile.TemporaryDirectory() as td:
        work = Path(td)
        base = f"https://github.com/{UPSTREAM_REPO}/releases/download/v{version}"
        (work / "oc.tar.gz").write_bytes(get(f"{base}/opencode-linux-arm64-musl.tar.gz"))
        sums = get(f"{base}/SHA256SUMS").decode("utf-8", "replace")
        expected = next(line.split()[0] for line in sums.splitlines() if line.rstrip().endswith("opencode-linux-arm64-musl.tar.gz"))
        actual = sha256_hex(work / "oc.tar.gz")
        if actual != expected.lower():
            print(f"CHECKSUM MISMATCH upstream: {actual} != {expected}", file=sys.stderr)
            return 1
        print("upstream checksum ok")
        with tarfile.open(work / "oc.tar.gz", "r:gz") as tf:
            tf.extract("opencode", work)

        vendor = work / "bundle" / f"opencode-termux-{version}-aarch64" / "vendor"
        vendor.mkdir(parents=True)
        shutil.copyfile(work / "opencode", vendor / "opencode")

        av, pkgs = alpine_index()
        print("alpine:", av, {k: pkgs[k] for k in ("musl", "libstdc++", "libgcc", "patchelf")})
        musl = apk_files(av, pkgs, "musl")
        loader_key = next(k for k in musl if k.endswith("ld-musl-aarch64.so.1"))
        (vendor / "ld-musl.so").write_bytes(musl[loader_key])
        for pkg in ("libstdc++", "libgcc", "patchelf"):
            for key, content in apk_files(av, pkgs, pkg).items():
                if key.startswith("."):
                    continue
                dest = vendor / Path(key.replace("\\", "/")).name
                dest.write_bytes(content)
        for exe in ("opencode", "patchelf", "ld-musl.so"):
            p = vendor / exe
            if p.exists():
                p.chmod(0o755)

        sys.path.insert(0, str(ROOT / "scripts"))
        from patch_dns import patch
        patched = patch(vendor / "ld-musl.so")
        print("dns paths repointed:", patched)

        musl_link = vendor / "libc.musl-aarch64.so.1"
        if not musl_link.exists() and not musl_link.is_symlink():
            musl_link.symlink_to("ld-musl.so")
        for real in sorted(vendor.glob("libstdc++.so.6.*")):
            if real.is_file():
                link = vendor / "libstdc++.so.6"
                if not link.exists() and not link.is_symlink():
                    link.symlink_to(real.name)
                break

        qemu = shutil.which("qemu-aarch64-static") or shutil.which("qemu-aarch64")
        if qemu:
            home = work / "home"
            (home / "etc").mkdir(parents=True, exist_ok=True)
            (home / "etc" / "resolv.conf").write_text("nameserver 1.1.1.1\n")
            (home / "etc" / "hosts").write_text("127.0.0.1 localhost\n")
            env = {**os.environ, "HOME": str(home), "LD_LIBRARY_PATH": str(vendor), "PATH": os.environ.get("PATH", "")}
            out = subprocess.run(
                [qemu, str(vendor / "ld-musl.so"), "--library-path", str(vendor), str(vendor / "opencode"), "--version"],
                capture_output=True, text=True, env=env, cwd=work)
            print("smoke:", out.stdout.strip(), out.stderr.strip())
            if out.returncode != 0:
                print("SMOKE TEST FAILED, not publishing", file=sys.stderr)
                return 1
        else:
            print("WARNING: no qemu-aarch64, skipping smoke test")

        bundle_name = f"opencode-termux-{version}-aarch64.tar.gz"
        bundle_path = work / bundle_name
        with tarfile.open(bundle_path, "w:gz", compresslevel=6) as tf:
            root_dir = vendor.parent
            for f in sorted(root_dir.rglob("*")):
                if f.is_symlink():
                    info = tarfile.TarInfo(str(f.relative_to(root_dir.parent)))
                    info.type = tarfile.SYMTYPE
                    info.linkname = os.readlink(f)
                    info.mtime = 0
                    tf.addfile(info)
                elif f.is_file():
                    info = tf.gettarinfo(str(f), arcname=str(f.relative_to(root_dir.parent)))
                    info.mtime = 0
                    info.mode = 0o755 if f.name in ("opencode", "patchelf", "ld-musl.so") else 0o644
                    with f.open("rb") as fh:
                        tf.addfile(info, fh)
        sums_path = work / "SHA256SUMS.txt"
        sums_path.write_text(f"{sha256_hex(bundle_path)}  {bundle_name}\n")
        print("publishing engine-" + version)
        result = gh(["release", "create", f"engine-{version}", str(bundle_path), str(sums_path),
                     "-R", repo, "--title", f"Engine {version}",
                     "--notes", f"Official binary opencode v{version} (linux-arm64-musl) with Alpine musl loader/libraries. See README."])
        print(result.stdout, result.stderr)
        return result.returncode


if __name__ == "__main__":
    raise SystemExit(main())
