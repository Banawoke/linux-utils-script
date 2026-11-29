#!/usr/bin/env python3
"""Synchronisation bidirectionnelle Nextcloud via WebDAV (oc:etag), SQLite et GNOME Keyring."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime
import email.utils
import fcntl
import getpass
import json
import os
from pathlib import Path
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.parse
import xml.etree.ElementTree as ET

import gi
gi.require_version("Secret", "1")
from gi.repository import GLib, Secret  # noqa: E402
import requests  # noqa: E402

APP_NAME = "nextcloud-sync"
KEYRING_SCHEMA_NAME = "org.linuxutils.NextcloudSync"
KEYRING_PROFILE = "default"

HOME = Path.home()
SCRIPT_PATH = Path(__file__).resolve()
CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME", HOME / ".config")) / APP_NAME
CONFIG_FILE = CONFIG_DIR / "config.json"
DATA_DIR = Path(os.environ.get("XDG_DATA_HOME", HOME / ".local" / "share")) / APP_NAME
STATE_DB = DATA_DIR / "state.db"
SYSTEMD_DIR = Path(os.environ.get("XDG_CONFIG_HOME", HOME / ".config")) / "systemd" / "user"
SERVICE_NAME = f"{APP_NAME}.service"
TIMER_NAME = f"{APP_NAME}.timer"
LOCK_FILE = Path(os.environ.get("XDG_RUNTIME_DIR", "/tmp")) / f"{APP_NAME}.lock"

IGNORED_NAMES = {".DS_Store", "Thumbs.db"}
IGNORED_PREFIXES = (".nc_sync_tmp_", ".~lock.")

PROPFIND_BODY = (
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">'
    "<d:prop>"
    "<d:resourcetype/>"
    "<d:getetag/>"
    "<d:getcontentlength/>"
    "<d:getlastmodified/>"
    "<oc:etag/>"
    "<oc:fileid/>"
    "</d:prop>"
    "</d:propfind>"
)


@dataclass
class RemoteItem:
    rel_path: str
    is_dir: bool
    etag: str
    fileid: str
    size: int
    mtime: float | None


@dataclass
class LocalItem:
    rel_path: str
    is_dir: bool
    mtime_ns: int
    size: int


@dataclass
class BaselineEntry:
    rel_path: str
    is_dir: bool
    fileid: str
    remote_etag: str
    local_mtime_ns: int
    local_size: int


def get_keyring_schema() -> Secret.Schema:
    return Secret.Schema.new(
        KEYRING_SCHEMA_NAME,
        Secret.SchemaFlags.NONE,
        {
            "profile": Secret.SchemaAttributeType.STRING,
            "field": Secret.SchemaAttributeType.STRING,
        },
    )


def keyring_store(field: str, value: str) -> None:
    schema = get_keyring_schema()
    ok = Secret.password_store_sync(
        schema,
        {"profile": KEYRING_PROFILE, "field": field},
        Secret.COLLECTION_DEFAULT,
        f"Nextcloud Sync ({field})",
        value,
        None,
    )
    if not ok:
        raise RuntimeError(f"Échec d'enregistrement GNOME Keyring ({field}).")


def keyring_lookup(field: str) -> str | None:
    schema = get_keyring_schema()
    try:
        return Secret.password_lookup_sync(
            schema,
            {"profile": KEYRING_PROFILE, "field": field},
            None,
        )
    except GLib.Error:
        return None


def keyring_clear(field: str) -> None:
    schema = get_keyring_schema()
    try:
        Secret.password_clear_sync(
            schema,
            {"profile": KEYRING_PROFILE, "field": field},
            None,
        )
    except GLib.Error:
        pass


def normalize_remote_path(raw: str) -> str:
    cleaned = "/" + "/".join(seg for seg in raw.strip().split("/") if seg)
    return cleaned


def build_dav_root_url(base_url: str, user: str, remote_path: str) -> str:
    base = base_url.strip().rstrip("/")
    rel = normalize_remote_path(remote_path).lstrip("/")
    if "/remote.php/dav/" in base or base.endswith("/remote.php/webdav"):
        dav_base = base
    else:
        dav_base = f"{base}/remote.php/dav/files/{urllib.parse.quote(user, safe='')}"
    if not rel:
        return f"{dav_base}/"
    encoded_rel = "/".join(urllib.parse.quote(seg, safe="") for seg in rel.split("/"))
    return f"{dav_base}/{encoded_rel}/"


def parse_host_port(url: str) -> tuple[str, int]:
    parsed = urllib.parse.urlsplit(url)
    host = parsed.hostname or ""
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    return host, port


def measure_latency_ms(url: str) -> int | None:
    """Mesure la latence réseau en ms (ICMP ping, repli TCP connect si filtré)."""
    host, port = parse_host_port(url)
    if not host:
        return None

    env = os.environ.copy()
    env["LC_ALL"] = "C"
    try:
        proc = subprocess.run(
            ["ping", "-c", "3", "-W", "1", "-q", host],
            capture_output=True,
            text=True,
            env=env,
            timeout=5,
        )
        if proc.returncode == 0:
            for line in proc.stdout.splitlines():
                if line.startswith(("rtt ", "round-trip ")):
                    parts = line.split("=")[1].strip().split("/")
                    return max(0, round(float(parts[1])))
    except (OSError, subprocess.SubprocessError, IndexError, ValueError):
        pass

    try:
        start = time.monotonic()
        with socket.create_connection((host, port), timeout=2.0):
            elapsed_ms = (time.monotonic() - start) * 1000.0
        return max(1, round(elapsed_ms))
    except OSError:
        return None


def is_ignored_name(name: str) -> bool:
    return name in IGNORED_NAMES or name.startswith(IGNORED_PREFIXES)


def parse_http_datetime(raw: str | None) -> float | None:
    if not raw:
        return None
    try:
        dt = email.utils.parsedate_to_datetime(raw.strip())
        return dt.timestamp()
    except (TypeError, ValueError):
        return None


class ConflictError(Exception):
    """Levée sur HTTP 412 Precondition Failed lors d'un conflit concurrent."""


class WebDAVClient:
    def __init__(self, dav_root_url: str, user: str, password: str) -> None:
        self.dav_root_url = dav_root_url if dav_root_url.endswith("/") else f"{dav_root_url}/"
        self.base_unquoted = urllib.parse.unquote(
            urllib.parse.urlsplit(self.dav_root_url).path
        ).rstrip("/")
        self.session = requests.Session()
        self.session.auth = (user, password)
        self.session.headers.update({"User-Agent": f"{APP_NAME}/1.0"})

    def item_url(self, rel_path: str, is_dir: bool = False) -> str:
        if not rel_path:
            return self.dav_root_url
        encoded = "/".join(urllib.parse.quote(seg, safe="") for seg in rel_path.split("/"))
        suffix = "/" if is_dir else ""
        return f"{self.dav_root_url}{encoded}{suffix}"

    def propfind(self, rel_path: str, depth: str) -> list[RemoteItem]:
        url = self.item_url(rel_path, is_dir=True)
        resp = self.session.request(
            "PROPFIND",
            url,
            data=PROPFIND_BODY.encode("utf-8"),
            headers={"Depth": depth, "Content-Type": "application/xml; charset=utf-8"},
            timeout=(10, 60),
        )
        if resp.status_code == 401:
            raise PermissionError("Authentification WebDAV refusée (HTTP 401).")
        if resp.status_code == 404:
            raise FileNotFoundError(f"Chemin distant introuvable : {url}")
        if resp.status_code != 207:
            raise RuntimeError(f"PROPFIND inattendu (HTTP {resp.status_code}) sur {url}")
        return self._parse_multistatus(resp.content)

    def _parse_multistatus(self, xml_bytes: bytes) -> list[RemoteItem]:
        root = ET.fromstring(xml_bytes)
        items: list[RemoteItem] = []

        for resp_el in root.findall("{DAV:}response"):
            href_el = resp_el.find("{DAV:}href")
            if href_el is None or not href_el.text:
                continue
            item_unquoted = urllib.parse.unquote(
                urllib.parse.urlsplit(href_el.text).path
            ).rstrip("/")

            if item_unquoted == self.base_unquoted:
                rel_path = ""
            elif item_unquoted.startswith(self.base_unquoted + "/"):
                rel_path = item_unquoted[len(self.base_unquoted) + 1 :]
            else:
                continue

            if rel_path and any(is_ignored_name(part) for part in rel_path.split("/")):
                continue

            is_dir = False
            etag = ""
            fileid = ""
            size = 0
            mtime: float | None = None

            for propstat in resp_el.findall("{DAV:}propstat"):
                status_el = propstat.find("{DAV:}status")
                if status_el is None or " 200 " not in (status_el.text or ""):
                    continue
                prop = propstat.find("{DAV:}prop")
                if prop is None:
                    continue

                rt = prop.find("{DAV:}resourcetype")
                if rt is not None and any(c.tag.endswith("}collection") or c.tag == "collection" for c in rt):
                    is_dir = True

                oc_etag = prop.findtext("{http://owncloud.org/ns}etag")
                dav_etag = prop.findtext("{DAV:}getetag")
                raw_etag = oc_etag or dav_etag or ""
                if raw_etag:
                    etag = raw_etag.strip().strip('"')

                fid = prop.findtext("{http://owncloud.org/ns}fileid")
                if fid:
                    fileid = fid.strip()

                cl = prop.findtext("{DAV:}getcontentlength")
                if cl and cl.strip().isdigit():
                    size = int(cl.strip())

                lm = prop.findtext("{DAV:}getlastmodified")
                if lm:
                    mtime = parse_http_datetime(lm)

            items.append(
                RemoteItem(
                    rel_path=rel_path,
                    is_dir=is_dir,
                    etag=etag,
                    fileid=fileid,
                    size=size,
                    mtime=mtime,
                )
            )
        return items

    def download_file(self, rel_path: str, dest_path: Path, remote_mtime: float | None) -> tuple[int, int]:
        url = self.item_url(rel_path, is_dir=False)
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_name = tempfile.mkstemp(prefix=".nc_sync_tmp_", dir=str(dest_path.parent))
        tmp_path = Path(tmp_name)
        try:
            with os.fdopen(fd, "wb") as fh:
                with self.session.get(url, stream=True, timeout=(10, 180)) as resp:
                    if resp.status_code != 200:
                        raise RuntimeError(f"GET {rel_path} échoué (HTTP {resp.status_code})")
                    for chunk in resp.iter_content(chunk_size=65536):
                        if chunk:
                            fh.write(chunk)
                fh.flush()
                os.fsync(fh.fileno())
            if remote_mtime is not None:
                os.utime(tmp_path, (remote_mtime, remote_mtime))
            os.replace(tmp_path, dest_path)
        except Exception:
            tmp_path.unlink(missing_ok=True)
            raise
        st = dest_path.stat()
        return st.st_mtime_ns, st.st_size

    def upload_file(self, rel_path: str, src_path: Path, expected_etag: str | None) -> RemoteItem:
        url = self.item_url(rel_path, is_dir=False)
        headers: dict[str, str] = {}
        if expected_etag:
            headers["If-Match"] = f'"{expected_etag}"'
        else:
            headers["If-None-Match"] = "*"

        with src_path.open("rb") as fh:
            resp = self.session.put(url, data=fh, headers=headers, timeout=(10, 180))

        if resp.status_code == 412:
            raise ConflictError(f"Conflit distant détecté sur {rel_path}")
        if resp.status_code not in (200, 201, 204):
            raise RuntimeError(f"PUT {rel_path} échoué (HTTP {resp.status_code})")

        items = self.propfind(rel_path, depth="0")
        for item in items:
            if item.rel_path == rel_path:
                return item
        etag = (resp.headers.get("OC-ETag") or resp.headers.get("ETag") or "").strip().strip('"')
        st = src_path.stat()
        return RemoteItem(rel_path=rel_path, is_dir=False, etag=etag, fileid="", size=st.st_size, mtime=None)

    def mkcol(self, rel_path: str) -> RemoteItem:
        url = self.item_url(rel_path, is_dir=True)
        resp = self.session.request("MKCOL", url, timeout=(10, 60))
        if resp.status_code not in (200, 201, 204, 405):
            raise RuntimeError(f"MKCOL {rel_path} échoué (HTTP {resp.status_code})")
        items = self.propfind(rel_path, depth="0")
        for item in items:
            if item.rel_path == rel_path:
                return item
        return RemoteItem(rel_path=rel_path, is_dir=True, etag="", fileid="", size=0, mtime=None)

    def delete(self, rel_path: str, is_dir: bool, expected_etag: str | None = None) -> None:
        url = self.item_url(rel_path, is_dir=is_dir)
        headers: dict[str, str] = {}
        if expected_etag and not is_dir:
            headers["If-Match"] = f'"{expected_etag}"'
        resp = self.session.delete(url, headers=headers, timeout=(10, 60))
        if resp.status_code == 412:
            raise ConflictError(f"Conflit lors de la suppression distante de {rel_path}")
        if resp.status_code not in (200, 204, 404):
            raise RuntimeError(f"DELETE {rel_path} échoué (HTTP {resp.status_code})")


class StateDB:
    def __init__(self, db_path: Path) -> None:
        db_path.parent.mkdir(parents=True, exist_ok=True)
        self.conn = sqlite3.connect(str(db_path))
        self.conn.execute("PRAGMA journal_mode=WAL")
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS entries (
                rel_path TEXT PRIMARY KEY,
                is_dir INTEGER NOT NULL,
                fileid TEXT NOT NULL,
                remote_etag TEXT NOT NULL,
                local_mtime_ns INTEGER NOT NULL,
                local_size INTEGER NOT NULL
            )
            """
        )
        self.conn.execute(
            """
            CREATE TABLE IF NOT EXISTS dir_etags (
                rel_path TEXT PRIMARY KEY,
                remote_etag TEXT NOT NULL
            )
            """
        )
        self.conn.commit()

    def close(self) -> None:
        self.conn.close()

    def load_entries(self) -> dict[str, BaselineEntry]:
        rows = self.conn.execute(
            "SELECT rel_path, is_dir, fileid, remote_etag, local_mtime_ns, local_size FROM entries"
        ).fetchall()
        return {
            r[0]: BaselineEntry(
                rel_path=r[0],
                is_dir=bool(r[1]),
                fileid=r[2],
                remote_etag=r[3],
                local_mtime_ns=r[4],
                local_size=r[5],
            )
            for r in rows
        }

    def load_dir_etags(self) -> dict[str, str]:
        rows = self.conn.execute("SELECT rel_path, remote_etag FROM dir_etags").fetchall()
        return {r[0]: r[1] for r in rows}

    def upsert_entry(self, entry: BaselineEntry) -> None:
        self.conn.execute(
            """
            INSERT INTO entries (rel_path, is_dir, fileid, remote_etag, local_mtime_ns, local_size)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(rel_path) DO UPDATE SET
                is_dir=excluded.is_dir,
                fileid=excluded.fileid,
                remote_etag=excluded.remote_etag,
                local_mtime_ns=excluded.local_mtime_ns,
                local_size=excluded.local_size
            """,
            (
                entry.rel_path,
                int(entry.is_dir),
                entry.fileid,
                entry.remote_etag,
                entry.local_mtime_ns,
                entry.local_size,
            ),
        )

    def delete_entry(self, rel_path: str) -> None:
        self.conn.execute("DELETE FROM entries WHERE rel_path = ?", (rel_path,))

    def replace_dir_etags(self, dir_etags: dict[str, str]) -> None:
        self.conn.execute("DELETE FROM dir_etags")
        self.conn.executemany(
            "INSERT INTO dir_etags (rel_path, remote_etag) VALUES (?, ?)",
            list(dir_etags.items()),
        )

    def commit(self) -> None:
        self.conn.commit()


def scan_local(local_dir: Path) -> dict[str, LocalItem]:
    items: dict[str, LocalItem] = {}

    def walk(cur: Path, prefix: str) -> None:
        with os.scandir(cur) as it:
            for entry in it:
                if is_ignored_name(entry.name) or entry.is_symlink():
                    continue
                rel = f"{prefix}/{entry.name}" if prefix else entry.name
                st = entry.stat(follow_symlinks=False)
                is_dir = entry.is_dir(follow_symlinks=False)
                items[rel] = LocalItem(
                    rel_path=rel,
                    is_dir=is_dir,
                    mtime_ns=st.st_mtime_ns,
                    size=0 if is_dir else st.st_size,
                )
                if is_dir:
                    walk(Path(entry.path), rel)

    walk(local_dir, "")
    return items


class SyncEngine:
    def __init__(self, client: WebDAVClient, db: StateDB, local_dir: Path) -> None:
        self.client = client
        self.db = db
        self.local_dir = local_dir
        self.propfind_calls = 0

    def fetch_remote_tree(
        self,
        baseline: dict[str, BaselineEntry],
        cached_dir_etags: dict[str, str],
        full_scan: bool,
    ) -> tuple[dict[str, RemoteItem], dict[str, str]]:
        """Parcourt l'arbre distant en élaguant les sous-dossiers dont oc:etag est inchangé."""
        self.propfind_calls += 1
        root_items = self.client.propfind("", depth="0")
        root_entry = next((x for x in root_items if x.rel_path == ""), None)
        if root_entry is None:
            raise RuntimeError("Réponse PROPFIND racine invalide.")

        # Aucun changement sur l'ensemble du dossier distant
        if (
            not full_scan
            and root_entry.etag
            and cached_dir_etags.get("") == root_entry.etag
            and baseline
        ):
            remote_from_db = {
                rel: RemoteItem(
                    rel_path=rel,
                    is_dir=b.is_dir,
                    etag=b.remote_etag,
                    fileid=b.fileid,
                    size=b.local_size,
                    mtime=None,
                )
                for rel, b in baseline.items()
            }
            return remote_from_db, dict(cached_dir_etags)

        remote_map: dict[str, RemoteItem] = {}
        new_dir_etags: dict[str, str] = {}

        def copy_subtree_from_baseline(dir_rel: str) -> None:
            prefix = f"{dir_rel}/"
            for rel, b in baseline.items():
                if rel.startswith(prefix):
                    remote_map[rel] = RemoteItem(
                        rel_path=rel,
                        is_dir=b.is_dir,
                        etag=b.remote_etag,
                        fileid=b.fileid,
                        size=b.local_size,
                        mtime=None,
                    )
            for d_rel, d_etag in cached_dir_etags.items():
                if d_rel == dir_rel or d_rel.startswith(prefix):
                    new_dir_etags[d_rel] = d_etag

        def walk_remote_dir(dir_rel: str, known_etag: str) -> None:
            if (
                not full_scan
                and dir_rel
                and known_etag
                and cached_dir_etags.get(dir_rel) == known_etag
                and dir_rel in baseline
                and baseline[dir_rel].is_dir
            ):
                copy_subtree_from_baseline(dir_rel)
                return

            self.propfind_calls += 1
            entries = self.client.propfind(dir_rel, depth="1")
            self_item = next((x for x in entries if x.rel_path == dir_rel), None)
            if self_item and self_item.etag:
                new_dir_etags[dir_rel] = self_item.etag

            for child in entries:
                if child.rel_path == dir_rel:
                    continue
                remote_map[child.rel_path] = child
                if child.is_dir:
                    walk_remote_dir(child.rel_path, child.etag)

        walk_remote_dir("", root_entry.etag)
        return remote_map, new_dir_etags

    def _preserve_conflict(self, rel_path: str) -> str:
        src = self.local_dir / rel_path
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        p = Path(rel_path)
        conflict_name = f"{p.stem}.conflict-{stamp}{p.suffix}"
        conflict_rel = str(p.with_name(conflict_name)) if str(p.parent) != "." else conflict_name
        conflict_abs = self.local_dir / conflict_rel
        shutil.move(str(src), str(conflict_abs))
        return conflict_rel

    def _resolve_conflict(
        self, rel: str, local_is_dir: bool, remote_is_dir: bool, stats: dict[str, int]
    ) -> bool:
        wrote_remote = False
        if not local_is_dir:
            conflict_rel = self._preserve_conflict(rel)
            c_item = self.local_dir / conflict_rel
            c_st = c_item.stat()
            c_up = self.client.upload_file(conflict_rel, c_item, expected_etag=None)
            self.db.upsert_entry(
                BaselineEntry(conflict_rel, False, c_up.fileid, c_up.etag, c_st.st_mtime_ns, c_st.st_size)
            )
            stats["uploaded"] += 1
            wrote_remote = True
        stats["conflicts"] += 1
        if remote_is_dir:
            (self.local_dir / rel).mkdir(parents=True, exist_ok=True)
            st = (self.local_dir / rel).stat()
            fresh = self.client.propfind(rel, depth="0")[0]
            self.db.upsert_entry(BaselineEntry(rel, True, fresh.fileid, fresh.etag, st.st_mtime_ns, 0))
        else:
            fresh = self.client.propfind(rel, depth="0")[0]
            mtime_ns, size = self.client.download_file(rel, self.local_dir / rel, fresh.mtime)
            self.db.upsert_entry(BaselineEntry(rel, False, fresh.fileid, fresh.etag, mtime_ns, size))
            stats["downloaded"] += 1
        return wrote_remote

    def _upload_file_or_conflict(
        self, rel: str, local: LocalItem, expected_etag: str | None, stats: dict[str, int]
    ) -> None:
        try:
            uploaded = self.client.upload_file(rel, self.local_dir / rel, expected_etag=expected_etag)
            self.db.upsert_entry(
                BaselineEntry(rel, False, uploaded.fileid, uploaded.etag, local.mtime_ns, local.size)
            )
            stats["uploaded"] += 1
        except ConflictError:
            self._resolve_conflict(rel, local_is_dir=False, remote_is_dir=False, stats=stats)

    def _local_changed(self, local: LocalItem, base: BaselineEntry) -> bool:
        if local.is_dir or base.is_dir:
            return local.is_dir != base.is_dir
        return local.mtime_ns != base.local_mtime_ns or local.size != base.local_size

    def _remote_changed(self, remote: RemoteItem, base: BaselineEntry) -> bool:
        if remote.is_dir or base.is_dir:
            return remote.is_dir != base.is_dir
        if base.remote_etag and remote.etag:
            return remote.etag != base.remote_etag
        return remote.size != base.local_size

    def sync(self, full_scan: bool = False) -> dict[str, int]:
        baseline = self.db.load_entries()
        cached_dir_etags = self.db.load_dir_etags()

        remote_map, dir_etags = self.fetch_remote_tree(baseline, cached_dir_etags, full_scan)
        local_map = scan_local(self.local_dir)
        initial_adoption = len(baseline) == 0

        stats = {"downloaded": 0, "uploaded": 0, "deleted_local": 0, "deleted_remote": 0, "conflicts": 0}
        wrote_remote = False

        all_paths = sorted(set(baseline) | set(remote_map) | set(local_map))
        pending_local_deletes: list[tuple[str, bool]] = []
        pending_remote_deletes: list[tuple[str, bool, str]] = []
        preserved_prefixes: set[str] = set()

        def mark_preserved(path_str: str) -> None:
            parts = path_str.split("/")
            for i in range(1, len(parts)):
                preserved_prefixes.add("/".join(parts[:i]))

        def ensure_remote_parents(path_str: str) -> None:
            parts = path_str.split("/")
            for i in range(1, len(parts)):
                parent_rel = "/".join(parts[:i])
                if parent_rel not in remote_map:
                    created = self.client.mkcol(parent_rel)
                    remote_map[parent_rel] = created
                    p_st = (self.local_dir / parent_rel).stat()
                    self.db.upsert_entry(
                        BaselineEntry(parent_rel, True, created.fileid, created.etag, p_st.st_mtime_ns, 0)
                    )

        for rel in all_paths:
            b = baseline.get(rel)
            r = remote_map.get(rel)
            l = local_map.get(rel)

            # 1. Nouveau distant uniquement
            if b is None and r is not None and l is None:
                if r.is_dir:
                    (self.local_dir / rel).mkdir(parents=True, exist_ok=True)
                    st = (self.local_dir / rel).stat()
                    self.db.upsert_entry(BaselineEntry(rel, True, r.fileid, r.etag, st.st_mtime_ns, 0))
                else:
                    mtime_ns, size = self.client.download_file(rel, self.local_dir / rel, r.mtime)
                    self.db.upsert_entry(BaselineEntry(rel, False, r.fileid, r.etag, mtime_ns, size))
                    stats["downloaded"] += 1
                continue

            # 2. Nouveau local uniquement
            if b is None and r is None and l is not None:
                if l.is_dir:
                    created = self.client.mkcol(rel)
                    self.db.upsert_entry(BaselineEntry(rel, True, created.fileid, created.etag, l.mtime_ns, 0))
                else:
                    self._upload_file_or_conflict(rel, l, expected_etag=None, stats=stats)
                wrote_remote = True
                continue

            # 3. Présent des deux côtés sans baseline (adoption initiale ou collision)
            if b is None and r is not None and l is not None:
                if r.is_dir and l.is_dir:
                    self.db.upsert_entry(BaselineEntry(rel, True, r.fileid, r.etag, l.mtime_ns, 0))
                elif not r.is_dir and not l.is_dir and initial_adoption and r.size == l.size:
                    self.db.upsert_entry(BaselineEntry(rel, False, r.fileid, r.etag, l.mtime_ns, l.size))
                else:
                    if self._resolve_conflict(rel, l.is_dir, r.is_dir, stats):
                        wrote_remote = True
                continue

            # 4. Supprimé des deux côtés
            if b is not None and r is None and l is None:
                self.db.delete_entry(rel)
                continue

            # 5. Supprimé côté distant uniquement
            if b is not None and r is None and l is not None:
                if self._local_changed(l, b) and not l.is_dir:
                    ensure_remote_parents(rel)
                    self._upload_file_or_conflict(rel, l, expected_etag=None, stats=stats)
                    mark_preserved(rel)
                    wrote_remote = True
                else:
                    pending_local_deletes.append((rel, l.is_dir))
                continue

            # 6. Supprimé côté local uniquement
            if b is not None and r is not None and l is None:
                if self._remote_changed(r, b) and not r.is_dir:
                    mtime_ns, size = self.client.download_file(rel, self.local_dir / rel, r.mtime)
                    self.db.upsert_entry(BaselineEntry(rel, False, r.fileid, r.etag, mtime_ns, size))
                    mark_preserved(rel)
                    stats["downloaded"] += 1
                else:
                    pending_remote_deletes.append((rel, r.is_dir, r.etag))
                continue

            # 7. Présent des deux côtés avec baseline
            assert b is not None and r is not None and l is not None
            r_changed = self._remote_changed(r, b)
            l_changed = self._local_changed(l, b)

            if not r_changed and not l_changed:
                if r.etag != b.remote_etag or r.fileid != b.fileid:
                    self.db.upsert_entry(
                        BaselineEntry(rel, r.is_dir, r.fileid, r.etag, l.mtime_ns, l.size)
                    )
                continue

            if r_changed and not l_changed:
                if r.is_dir:
                    (self.local_dir / rel).mkdir(parents=True, exist_ok=True)
                    st = (self.local_dir / rel).stat()
                    self.db.upsert_entry(BaselineEntry(rel, True, r.fileid, r.etag, st.st_mtime_ns, 0))
                else:
                    mtime_ns, size = self.client.download_file(rel, self.local_dir / rel, r.mtime)
                    self.db.upsert_entry(BaselineEntry(rel, False, r.fileid, r.etag, mtime_ns, size))
                    stats["downloaded"] += 1
                continue

            if l_changed and not r_changed:
                if l.is_dir:
                    created = self.client.mkcol(rel)
                    self.db.upsert_entry(BaselineEntry(rel, True, created.fileid, created.etag, l.mtime_ns, 0))
                else:
                    self._upload_file_or_conflict(rel, l, expected_etag=b.remote_etag or None, stats=stats)
                wrote_remote = True
                continue

            # Conflit réel : modifié localement et à distance
            if self._resolve_conflict(rel, l.is_dir, r.is_dir, stats):
                wrote_remote = True

        # Suppressions bottom-up (fichiers puis sous-dossiers vides uniquement)
        for rel, is_dir in sorted(pending_local_deletes, key=lambda x: x[0].count("/"), reverse=True):
            if rel in preserved_prefixes:
                continue
            target = self.local_dir / rel
            if target.exists():
                if is_dir:
                    try:
                        target.rmdir()
                    except OSError:
                        continue
                else:
                    target.unlink(missing_ok=True)
            self.db.delete_entry(rel)
            stats["deleted_local"] += 1

        for rel, is_dir, etag in sorted(pending_remote_deletes, key=lambda x: x[0].count("/"), reverse=True):
            if rel in preserved_prefixes:
                continue
            try:
                self.client.delete(rel, is_dir=is_dir, expected_etag=etag or None)
                self.db.delete_entry(rel)
                stats["deleted_remote"] += 1
                wrote_remote = True
            except ConflictError:
                fresh = self.client.propfind(rel, depth="0")[0]
                if not fresh.is_dir:
                    mtime_ns, size = self.client.download_file(rel, self.local_dir / rel, fresh.mtime)
                    self.db.upsert_entry(BaselineEntry(rel, False, fresh.fileid, fresh.etag, mtime_ns, size))
                    mark_preserved(rel)
                    stats["downloaded"] += 1

        # Rafraîchit uniquement les ETags des branches modifiées pour garder le cache chaud
        if wrote_remote:
            updated_baseline = self.db.load_entries()
            _, dir_etags = self.fetch_remote_tree(updated_baseline, dir_etags, full_scan=False)

        self.db.replace_dir_etags(dir_etags)
        self.db.commit()
        return stats


def load_config() -> dict:
    if not CONFIG_FILE.is_file():
        raise FileNotFoundError(f"Configuration absente ({CONFIG_FILE}). Exécuter : {Path(sys.argv[0]).name} install")
    data = json.loads(CONFIG_FILE.read_text(encoding="utf-8"))
    for key in ("url", "remote_path", "local_dir", "max_latency_ms", "interval_min"):
        if key not in data:
            raise ValueError(f"Clé manquante dans {CONFIG_FILE} : {key}")
    return data


def cmd_install(_args: argparse.Namespace) -> int:
    if os.geteuid() == 0:
        print("Erreur : exécuter ce script sans privilèges root.", file=sys.stderr)
        return 1

    url = input("URL Nextcloud (ex. https://cloud.example.com) : ").strip().rstrip("/")
    if not url.startswith(("http://", "https://")):
        print("Erreur : URL invalide.", file=sys.stderr)
        return 1

    user = input("Identifiant Nextcloud : ").strip()
    if not user:
        print("Erreur : identifiant vide.", file=sys.stderr)
        return 1

    password = getpass.getpass("Mot de passe d'application Nextcloud : ")
    if not password:
        print("Erreur : mot de passe vide.", file=sys.stderr)
        return 1

    remote_path = normalize_remote_path(input("Dossier distant à synchroniser [/] : ") or "/")
    raw_local = input("Dossier local cible [~/Nextcloud] : ").strip() or "~/Nextcloud"
    local_dir = Path(raw_local).expanduser().resolve()

    raw_lat = input("Latence maximale tolérée en ms [100] : ").strip() or "100"
    if not raw_lat.isdigit():
        print("Erreur : la latence doit être un entier >= 0.", file=sys.stderr)
        return 1
    max_latency_ms = int(raw_lat)

    raw_int = input("Intervalle de synchronisation en minutes [15] : ").strip() or "15"
    if not raw_int.isdigit() or int(raw_int) < 1:
        print("Erreur : l'intervalle doit être un entier >= 1.", file=sys.stderr)
        return 1
    interval_min = int(raw_int)

    # Valide l'accès WebDAV avant de persister la configuration
    dav_root = build_dav_root_url(url, user, remote_path)
    client = WebDAVClient(dav_root, user, password)
    try:
        client.propfind("", depth="0")
    except Exception as exc:
        print(f"Erreur de connexion WebDAV : {exc}", file=sys.stderr)
        return 1

    # Enregistrement strict dans GNOME Keyring sans aucun fallback sur disque
    try:
        keyring_store("user", user)
        keyring_store("password", password)
    except Exception as exc:
        print(f"Erreur GNOME Keyring : {exc}", file=sys.stderr)
        return 1
    finally:
        password = ""

    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(CONFIG_DIR, 0o700)
    CONFIG_FILE.write_text(
        json.dumps(
            {
                "url": url,
                "remote_path": remote_path,
                "local_dir": str(local_dir),
                "max_latency_ms": max_latency_ms,
                "interval_min": interval_min,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    os.chmod(CONFIG_FILE, 0o600)

    local_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(SCRIPT_PATH, 0o755)

    SYSTEMD_DIR.mkdir(parents=True, exist_ok=True)
    (SYSTEMD_DIR / SERVICE_NAME).write_text(
        "[Unit]\n"
        "Description=Synchronisation Nextcloud WebDAV (Python)\n"
        "After=gnome-keyring-daemon.socket\n\n"
        "[Service]\n"
        "Type=oneshot\n"
        f"ExecStart={SCRIPT_PATH} run\n",
        encoding="utf-8",
    )
    (SYSTEMD_DIR / TIMER_NAME).write_text(
        "[Unit]\n"
        "Description=Synchronisation Nextcloud au lancement de session et périodique\n\n"
        "[Timer]\n"
        "OnStartupSec=30s\n"
        f"OnUnitInactiveSec={interval_min}min\n"
        "Persistent=true\n\n"
        "[Install]\n"
        "WantedBy=timers.target\n",
        encoding="utf-8",
    )

    subprocess.run(["systemctl", "--user", "daemon-reload"], check=True)
    subprocess.run(["systemctl", "--user", "enable", "--now", TIMER_NAME], check=True)

    print("Installation terminée :")
    print(f"  - Script  : {SCRIPT_PATH}")
    print(f"  - Config  : {CONFIG_FILE}")
    print(f"  - Secrets : GNOME Keyring ({KEYRING_SCHEMA_NAME})")
    print(f"  - Dossier : {local_dir} <-> {remote_path}")
    print(f"  - Timer   : {TIMER_NAME} (toutes les {interval_min} min, latence max {max_latency_ms} ms)")
    return 0


def cmd_run(args: argparse.Namespace) -> int:
    if os.geteuid() == 0:
        print("Erreur : exécuter ce script sans privilèges root.", file=sys.stderr)
        return 1

    cfg = load_config()
    local_dir = Path(cfg["local_dir"])
    local_dir.mkdir(parents=True, exist_ok=True)

    LOCK_FILE.parent.mkdir(parents=True, exist_ok=True)
    lock_fh = LOCK_FILE.open("w")
    try:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("Synchronisation déjà en cours, cycle ignoré.")
        return 0

    try:
        latency_ms = measure_latency_ms(cfg["url"])
        if latency_ms is None:
            print("Serveur injoignable, cycle ignoré.")
            return 0
        if latency_ms > int(cfg["max_latency_ms"]):
            print(f"Latence trop élevée ({latency_ms} ms > {cfg['max_latency_ms']} ms), cycle ignoré.")
            return 0

        user = keyring_lookup("user")
        password = keyring_lookup("password")
        if not user or not password:
            print(
                "Erreur : identifiants introuvables dans GNOME Keyring (ou trousseau verrouillé).",
                file=sys.stderr,
            )
            return 1

        dav_root = build_dav_root_url(cfg["url"], user, cfg["remote_path"])
        client = WebDAVClient(dav_root, user, password)
        password = ""

        db = StateDB(STATE_DB)
        try:
            engine = SyncEngine(client, db, local_dir)
            stats = engine.sync(full_scan=args.full_scan)
            print(
                f"Sync OK ({latency_ms} ms, PROPFIND={engine.propfind_calls}) : "
                f"dl={stats['downloaded']} ul={stats['uploaded']} "
                f"rm_local={stats['deleted_local']} rm_remote={stats['deleted_remote']} "
                f"conflits={stats['conflicts']}"
            )
        finally:
            db.close()
        return 0
    finally:
        fcntl.flock(lock_fh.fileno(), fcntl.LOCK_UN)
        lock_fh.close()


def cmd_status(_args: argparse.Namespace) -> int:
    print("=== Configuration ===")
    if CONFIG_FILE.is_file():
        cfg = load_config()
        for k in ("url", "remote_path", "local_dir", "max_latency_ms", "interval_min"):
            print(f"{k:15s}: {cfg[k]}")
    else:
        print(f"Non configuré ({CONFIG_FILE} absent)")

    print("\n=== GNOME Keyring ===")
    print(f"user           : {'PRÉSENT' if keyring_lookup('user') else 'ABSENT'}")
    print(f"password       : {'PRÉSENT' if keyring_lookup('password') else 'ABSENT'}")

    print("\n=== Base SQLite ===")
    if STATE_DB.is_file():
        db = StateDB(STATE_DB)
        count = len(db.load_entries())
        db.close()
        print(f"Chemin         : {STATE_DB} ({count} entrée(s) suivie(s))")
    else:
        print("Non initialisée")

    print("\n=== Timer systemd --user ===")
    subprocess.run(["systemctl", "--user", "status", TIMER_NAME, "--no-pager"], check=False)
    print("\n=== Derniers logs ===")
    subprocess.run(["journalctl", "--user", "-u", SERVICE_NAME, "-n", "20", "--no-pager"], check=False)
    return 0


def cmd_uninstall(_args: argparse.Namespace) -> int:
    subprocess.run(["systemctl", "--user", "disable", "--now", TIMER_NAME], stderr=subprocess.DEVNULL, check=False)
    subprocess.run(["systemctl", "--user", "stop", SERVICE_NAME], stderr=subprocess.DEVNULL, check=False)
    (SYSTEMD_DIR / SERVICE_NAME).unlink(missing_ok=True)
    (SYSTEMD_DIR / TIMER_NAME).unlink(missing_ok=True)
    shutil.rmtree(CONFIG_DIR, ignore_errors=True)
    shutil.rmtree(DATA_DIR, ignore_errors=True)
    subprocess.run(["systemctl", "--user", "daemon-reload"], stderr=subprocess.DEVNULL, check=False)
    keyring_clear("user")
    keyring_clear("password")
    print("Synchronisation Nextcloud désinstallée.")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Synchronisation Nextcloud WebDAV légère")
    sub = parser.add_subparsers(dest="action")
    sub.add_parser("install", help="Configure, vérifie WebDAV, stocke dans Keyring et active systemd")
    run_p = sub.add_parser("run", help="Exécute un cycle de synchronisation")
    run_p.add_argument("--full-scan", action="store_true", help="Force un parcours complet sans cache ETag")
    sub.add_parser("status", help="Affiche l'état de la configuration, Keyring, SQLite et systemd")
    sub.add_parser("uninstall", help="Supprime systemd, config, SQLite et secrets Keyring")

    args = parser.parse_args()
    action = args.action or ("run" if CONFIG_FILE.is_file() else "install")
    if action == "run" and not hasattr(args, "full_scan"):
        args.full_scan = False

    handlers = {
        "install": cmd_install,
        "run": cmd_run,
        "status": cmd_status,
        "uninstall": cmd_uninstall,
    }
    return handlers[action](args)


if __name__ == "__main__":
    sys.exit(main())
