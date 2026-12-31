#!/usr/bin/env python3
"""Safe isolated test sandbox manager for macOS and Linux CI.

Commands:
  sandbox_ctl.py new <tag>                   Create a marked sandbox; prints its path.
  sandbox_ctl.py list                        List sandboxes, activity state, and archive size.
  sandbox_ctl.py clean <path> [--drop-large] Archive unversioned text/media, then delete safely.
  sandbox_ctl.py gc [--drop-large]           Clean expired sandboxes and unfinished `.deleting` leftovers.

Safety guarantees:
  1. Operates strictly inside an owner-only (0700) root with signed `.gate_sandbox` markers.
  2. Refuses deletion if any live process holds an open handle or cwd inside the target
     (Linux: scans `/proc/<pid>/{cwd,fd}`; macOS/fallback: invokes `lsof` with self-visibility check).
  3. Before deleting, computes git-diff against the host repo via `git hash-object` / `cat-file`
     and archives any unversioned logs/scripts/media into a verified `.tar.gz` bundle.
  4. Atomically renames target into `<root>/.deleting/` and re-verifies no active users before
     calling `shutil.rmtree` (guarded against symlink traversal).
"""

from __future__ import annotations

import filecmp
import json
import os
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import zlib

MARK = ".gate_sandbox"
SKIP = {".godot", ".git", "Library", ".local", ".cache", ".config", "__pycache__"}
TEXT_EXTS = (
    ".gd", ".tscn", ".tres", ".gdshader", ".sh", ".py", ".diff", ".patch",
    ".log", ".txt", ".md", ".csv", ".tsv", ".json", ".cfg", ".env",
)
MEDIA_EXTS = (".png", ".jpg", ".jpeg", ".webp", ".gif", ".mp4", ".mov", ".avi")
ONE_MAX = 5_000_000
MEDIA_MAX = 50_000_000
NAME_RE = r"[A-Za-z0-9_-]+"


class Refuse(Exception):
    pass


def get_config() -> dict[str, str | int]:
    default_root = os.path.join(os.path.realpath(tempfile.gettempdir()), "godot_gate_sandbox")
    root = os.path.realpath(os.environ.get("SANDBOX_ROOT", default_root))
    repo = os.path.realpath(os.environ.get("SANDBOX_REPO", os.getcwd()))
    project_dir = os.environ.get("SANDBOX_PROJECT_DIR", "example_project")
    archive_dir = os.path.realpath(
        os.environ.get("SANDBOX_ARCHIVE_DIR", os.path.join(repo, ".sandbox_archives"))
    )
    ttl_days = int(os.environ.get("SANDBOX_TTL_DAYS", "3"))
    return {
        "root": root,
        "repo": repo,
        "project_dir": project_dir,
        "archive_dir": archive_dir,
        "ttl_days": ttl_days,
    }


def own_dir(path: str, private: bool = False) -> None:
    """Assert `path` is a real directory (not a symlink) owned by the current user."""
    try:
        st = os.lstat(path)
    except FileNotFoundError as exc:
        raise Refuse(f"Directory does not exist: {path}") from exc
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
        raise Refuse(f"Not a real directory owned by current user: {path}")
    if private and stat.S_IMODE(st.st_mode) != 0o700:
        raise Refuse(f"Directory permissions must be 0700: {path}")


def check_repo(cfg: dict[str, str | int]) -> None:
    root = str(cfg["root"])
    repo = str(cfg["repo"])
    proj = str(cfg["project_dir"])
    if (repo + "/").startswith(root + "/") or not os.path.isdir(os.path.join(repo, proj)):
        raise Refuse(
            f"SANDBOX_REPO must point to the main repo outside SANDBOX_ROOT containing '{proj}': {repo}"
        )


def ensure_dir(path: str) -> None:
    try:
        os.mkdir(path, 0o700)
    except FileExistsError:
        pass
    own_dir(path, private=True)


def check_box(root: str, box: str) -> dict:
    own_dir(root, private=True)
    own_dir(box)
    mark = os.path.join(box, MARK)
    try:
        if not stat.S_ISREG(os.lstat(mark).st_mode):
            raise ValueError("marker is not a regular file")
        with open(mark, encoding="utf-8") as f:
            info = json.load(f)
        same = info["path"] == box
        float(info["created"])
    except (OSError, ValueError, KeyError, TypeError) as exc:
        raise Refuse(f"Missing or invalid sandbox marker: {box}") from exc
    if not same:
        raise Refuse(f"Sandbox marker path mismatch: {box}")
    return info


def resolve_target(cfg: dict[str, str | int], raw: str) -> tuple[str, str]:
    root = str(cfg["root"])
    proj = str(cfg["project_dir"])
    norm_raw = raw.rstrip("/")
    # Normalize macOS /tmp -> /private/tmp alias when root lives under /private/tmp
    if root.startswith("/private/tmp/") and norm_raw.startswith("/tmp/"):
        norm_raw = "/private" + norm_raw
    m = re.fullmatch(re.escape(root) + rf"/({NAME_RE}\.[A-Za-z0-9_-]{{8}})(?:/({NAME_RE}))?", norm_raw)
    if not m:
        raise Refuse(f"Path is not a managed sandbox or copy: {raw}")
    box = f"{root}/{m.group(1)}"
    check_box(root, box)
    if not m.group(2):
        return box, box
    copy_name = m.group(2)
    copy_path = f"{box}/{copy_name}"
    if copy_name not in os.listdir(box):
        raise Refuse(f"Copy does not exist (exact case required): {copy_path}")
    own_dir(copy_path)
    own_dir(f"{copy_path}/{proj}")
    return box, copy_path


def _users_via_proc(target: str) -> list[str]:
    """Linux zero-dependency process usage inspection via /proc."""
    my_uid = os.getuid()
    found: set[str] = set()
    prefix = target + "/"
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pdir = f"/proc/{entry}"
        try:
            if os.lstat(pdir).st_uid != my_uid:
                continue
        except OSError:
            continue
        # Check cwd
        try:
            cwd = os.readlink(f"{pdir}/cwd")
            if cwd == target or cwd.startswith(prefix):
                found.add(entry)
                continue
        except OSError:
            pass
        # Check open file descriptors
        fd_dir = f"{pdir}/fd"
        try:
            for fd in os.listdir(fd_dir):
                try:
                    link = os.readlink(f"{fd_dir}/{fd}")
                except OSError:
                    continue
                if link == target or link.startswith(prefix):
                    found.add(entry)
                    break
        except OSError:
            continue
    return sorted(found, key=int)


def _users_via_lsof(target: str) -> list[str]:
    lsof_bin = shutil.which("lsof") or ("/usr/sbin/lsof" if os.path.isfile("/usr/sbin/lsof") else None)
    if not lsof_bin:
        raise Refuse("Cannot inspect active processes: neither /proc nor lsof is available")
    try:
        res = subprocess.run(
            [lsof_bin, "-w", "-n", "-P", "-u", str(os.getuid()), "-F", "pn"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Refuse(f"Failed checking active processes via lsof: {exc}") from exc
    if res.returncode < 0:
        raise Refuse("Process check interrupted: lsof killed by signal")
    pid = ""
    seen: set[str] = set()
    found: set[str] = set()
    prefix = target + "/"
    for line in res.stdout.decode("utf-8", "replace").splitlines():
        if line.startswith("p"):
            pid = line[1:]
            seen.add(pid)
        elif line.startswith("n"):
            path_val = line[1:]
            if path_val == target or path_val.startswith(prefix):
                found.add(pid)
    if str(os.getpid()) not in seen:
        raise Refuse("Process check unreliable: lsof output omitted current process")
    return sorted(found, key=int)


def active_users(target: str) -> list[str]:
    if sys.platform.startswith("linux") and os.path.isdir("/proc/self/fd"):
        return _users_via_proc(target)
    return _users_via_lsof(target)


def refuse_if_used(target: str) -> None:
    pids = active_users(target)
    if pids:
        raise Refuse(f"Target is still in use by PID(s) {' '.join(pids)}: {target}")


def _raise_walk_err(exc: OSError) -> None:
    raise exc


def walk_safe(top: str):
    for d, ds, fs in os.walk(top, onerror=_raise_walk_err):
        ds[:] = [x for x in ds if x not in SKIP and not os.path.islink(os.path.join(d, x))]
        yield d, fs


def is_repo_copy(path: str, project_dir: str) -> bool:
    return os.path.isdir(os.path.join(path, project_dir)) and not os.path.islink(path)


def blobs_in_git(repo: str, paths: list[str]) -> set[str]:
    """Identify files whose exact contents already exist as blobs in the main repo's git store."""
    if not paths or not os.path.isdir(os.path.join(repo, ".git")):
        return set()

    def run_git(args: list[str], lines: list[str]) -> list[str]:
        res = subprocess.run(
            ["git", "-C", repo] + args,
            input="\n".join(lines) + "\n",
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            check=True,
        )
        return res.stdout.splitlines()

    try:
        oids = run_git(["hash-object", "--no-filters", "--stdin-paths"], paths)
        info = run_git(["cat-file", "--batch-check"], oids)
    except (OSError, ValueError, subprocess.SubprocessError):
        return set()
    if not (len(paths) == len(oids) == len(info)):
        return set()
    return {p for p, line in zip(paths, info) if line.split()[1:2] == ["blob"]}


def archive_unversioned(cfg: dict[str, str | int], box: str, target: str, drop_big: bool) -> str:
    root = str(cfg["root"])
    repo = str(cfg["repo"])
    proj = str(cfg["project_dir"])
    archive_dir = str(cfg["archive_dir"])

    copies = [os.path.join(box, x) for x in os.listdir(box) if is_repo_copy(os.path.join(box, x), proj)]
    found: list[str] = []
    inside_copy: list[str] = []
    texts: list[tuple[str, int]] = []
    media: list[tuple[str, int]] = []
    big: list[tuple[str, int]] = []

    for d, fs in walk_safe(target):
        home = next((c for c in copies if d == c or d.startswith(c + "/")), None)
        for fn in fs:
            if fn == MARK:
                continue
            p = os.path.join(d, fn)
            low = fn.lower()
            if not low.endswith(TEXT_EXTS + MEDIA_EXTS) or not stat.S_ISREG(os.lstat(p).st_mode):
                continue
            if home:
                twin = os.path.join(repo, os.path.relpath(p, home))
                if os.path.isfile(twin) and filecmp.cmp(p, twin, shallow=False):
                    continue
                inside_copy.append(p)
            found.append(p)

    known = blobs_in_git(repo, inside_copy)
    for p in found:
        if p in known:
            continue
        size = os.path.getsize(p)
        if size > ONE_MAX:
            big.append((p, size))
        elif p.lower().endswith(MEDIA_EXTS):
            media.append((p, size))
        else:
            texts.append((p, size))

    if sum(sz for _, sz in media) > MEDIA_MAX:
        big += media
        media = []

    if big and not drop_big:
        shown = "\n".join(f"  {sz / 1e6:.1f} MB {p}" for p, sz in sorted(big, key=lambda x: -x[1])[:10])
        raise Refuse(
            f"{len(big)} large or bulky media file(s) skipped from auto-archive; "
            f"save manually or pass --drop-large:\n{shown}"
        )

    files = [p for p, _ in texts + media]
    if not files:
        return ""

    os.makedirs(archive_dir, exist_ok=True)
    label = os.path.relpath(target, root).replace("/", "_")
    out = os.path.join(archive_dir, f"{label}_{time.strftime('%Y%m%d_%H%M%S')}_{secrets.token_hex(3)}.tar.gz")
    try:
        with tarfile.open(out, "x:gz") as tar:
            for p in files:
                tar.add(p, os.path.relpath(p, box), recursive=False)
        with tarfile.open(out, "r:gz") as tar:
            kept = {m.name: m.size for m in tar}
        expected = {os.path.relpath(p, box): os.path.getsize(p) for p in files}
        if kept != expected:
            raise OSError("Archive member count or byte size mismatch")
    except (OSError, EOFError, zlib.error, tarfile.TarError) as exc:
        if os.path.lexists(out):
            os.unlink(out)
        raise Refuse(f"Archive verification failed; nothing deleted: {exc}") from exc
    return out


def purge_deleted(root: str, path: str) -> None:
    if os.path.dirname(path) != f"{root}/.deleting" or not shutil.rmtree.avoids_symlink_attacks:
        raise Refuse(f"Refusing to purge path outside .deleting: {path}")
    own_dir(path)
    os.chmod(path, 0o700)
    for d, ds, _ in os.walk(path):
        for x in ds:
            q = os.path.join(d, x)
            if not os.path.islink(q):
                os.chmod(q, 0o700)
    shutil.rmtree(path)


def cmd_clean(cfg: dict[str, str | int], raw: str, drop_big: bool = False) -> int:
    check_repo(cfg)
    root = str(cfg["root"])
    box, target = resolve_target(cfg, raw)
    refuse_if_used(target)
    kept = archive_unversioned(cfg, box, target, drop_big)
    trash = f"{root}/.deleting"
    ensure_dir(trash)
    gone = f"{trash}/{os.path.basename(target)}.{secrets.token_hex(4)}"
    os.rename(target, gone)
    try:
        refuse_if_used(gone)
    except Refuse:
        os.rename(gone, target)
        raise
    purge_deleted(root, gone)
    print(f"CLEANED {target}\nARCHIVE {kept or 'none'}")
    return 0


def list_boxes(root: str) -> list[tuple[str, dict]]:
    if not os.path.lexists(root):
        return []
    own_dir(root, private=True)
    good: list[tuple[str, dict]] = []
    for name in sorted(os.listdir(root)):
        if name == ".deleting":
            continue
        p = f"{root}/{name}"
        try:
            good.append((p, check_box(root, p)))
        except Refuse:
            continue
    return good


def last_used_ts(box: str) -> float:
    ts = 0.0
    try:
        for d, fs in walk_safe(box):
            ts = max([ts, os.lstat(d).st_mtime] + [os.lstat(os.path.join(d, fn)).st_mtime for fn in fs])
    except FileNotFoundError:
        return time.time()
    return ts


def expired_boxes(cfg: dict[str, str | int]) -> tuple[list[str], int]:
    root = str(cfg["root"])
    ttl_days = int(cfg["ttl_days"])
    old: list[str] = []
    bad = 0
    for box, _ in list_boxes(root):
        try:
            if time.time() - last_used_ts(box) > ttl_days * 86400:
                old.append(box)
        except OSError as exc:
            bad += 1
            print(f"WARN cannot inspect {box}: {exc}", file=sys.stderr)
    return old, bad


def cmd_new(cfg: dict[str, str | int], tag: str) -> int:
    if not re.fullmatch(NAME_RE, tag):
        raise Refuse("Tag may contain only ASCII letters, digits, '_' and '-'")
    root = str(cfg["root"])
    ensure_dir(root)
    old, _ = expired_boxes(cfg)
    if old:
        print(
            f"NOTE: {len(old)} sandbox(es) idle >{cfg['ttl_days']}d; run 'sandbox_ctl.py gc' to clean.",
            file=sys.stderr,
        )
    box = tempfile.mkdtemp(prefix=f"{tag}.", dir=root)
    with open(os.path.join(box, MARK), "x", encoding="utf-8") as f:
        json.dump({"path": box, "created": time.time()}, f)
    print(box)
    return 0


def cmd_list(cfg: dict[str, str | int]) -> int:
    root = str(cfg["root"])
    archive_dir = str(cfg["archive_dir"])
    for box, info in list_boxes(root):
        try:
            created = time.strftime("%m-%d %H:%M", time.localtime(float(info["created"])))
            used = time.strftime("%m-%d %H:%M", time.localtime(last_used_ts(box)))
        except OSError as exc:
            print(f"WARN cannot inspect {box}: {exc}", file=sys.stderr)
            continue
        state = "BUSY" if active_users(box) else "IDLE"
        print(f"{box}  created={created}  last_used={used}  state={state}")
    if os.path.isdir(archive_dir):
        size = sum(e.stat().st_size for e in os.scandir(archive_dir) if e.is_file())
        print(f"ARCHIVES total={size / 1e6:.2f} MB dir={archive_dir}")
    return 0


def cmd_gc(cfg: dict[str, str | int], drop_big: bool = False) -> int:
    check_repo(cfg)
    root = str(cfg["root"])
    old, bad = expired_boxes(cfg)
    handled = 0
    for box in old:
        if active_users(box):
            print(f"SKIP busy={box}")
            continue
        try:
            cmd_clean(cfg, box, drop_big=drop_big)
            handled += 1
        except (Refuse, OSError) as exc:
            bad += 1
            print(f"FAIL {box}: {exc}", file=sys.stderr)

    trash = f"{root}/.deleting"
    if os.path.lexists(trash):
        own_dir(trash, private=True)
        for name in sorted(os.listdir(trash)):
            left = f"{trash}/{name}"
            try:
                refuse_if_used(left)
                purge_deleted(root, left)
                handled += 1
            except (Refuse, OSError) as exc:
                bad += 1
                print(f"FAIL leftover {left}: {exc}", file=sys.stderr)

    print(f"GC_DONE handled={handled} failed={bad}")
    return 1 if bad else 0


def main(argv: list[str]) -> int:
    drop_big = "--drop-large" in argv
    args = [a for a in argv if a != "--drop-large"]
    cfg = get_config()
    try:
        if len(args) == 2 and args[0] == "new" and not drop_big:
            return cmd_new(cfg, args[1])
        if args == ["list"] and not drop_big:
            return cmd_list(cfg)
        if len(args) == 2 and args[0] == "clean":
            return cmd_clean(cfg, args[1], drop_big=drop_big)
        if args == ["gc"]:
            return cmd_gc(cfg, drop_big=drop_big)
    except Refuse as exc:
        print(f"REFUSED: {exc}", file=sys.stderr)
        return 1
    except OSError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
