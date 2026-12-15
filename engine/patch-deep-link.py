#!/usr/bin/python3
"""Keep clone deep links separate while routing OAuth through ``codex://``.

The desktop app normally derives both its OAuth callback URL and its runtime
protocol registration from one helper. Packaged clones therefore compete for
``codex://`` merely by launching. Google, however, validates the exact
OpenAI-registered ``codex://connector/oauth_callback`` redirect and rejects a
clone-specific replacement.

This patch gives ordinary runtime registration a per-instance scheme, but
keeps the registered OAuth callback unchanged. When a clone actually starts
connector OAuth it claims ``codex://`` immediately before returning that
callback URL. The initiating instance therefore receives the result without
making Google validate an unregistered redirect URI.

ASAR is deliberately handled here without a third-party package. The format is
a JSON file table followed by concatenated file data. Rewriting the one changed
member also updates subsequent offsets, per-file integrity, and prints the
new header hash required by ElectronAsarIntegrity in Info.plist.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import mmap
import plistlib
import os
import re
import stat
import struct
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterator


PATCH_INSERTION = b"process.env.DOPPEL_URL_SCHEME?.trim()||"
OAUTH_PATCH_MARKER = b"Doppel could not claim codex:// OAuth callback"
RESTORE_PATCH_MARKER = b"DOPPEL_URL_HANDLER_HELPER"
RESTORE_SPAWN_MARKER = (
    b'require("node:child_process").spawn(process.env.' + RESTORE_PATCH_MARKER
)
REQUIRED_NEIGHBOURS = (
    b"setAsDefaultProtocolClient",
    b"chatgpt.com",
    b"codex-dev",
)

# Minified symbol names change between vendor releases. Match the behavior,
# not today's names: the protocol helper returns production or development
# scheme depending on app.isPackaged and platform.
#
# Build 61615 moved to a different bundler: strings are double-quoted, the
# platform comparisons put the constant first, and the two schemes are inlined
# as literals instead of named constants. Both layouts are accepted.
PROTOCOL_HELPER = re.compile(
    rb"function (?P<function>[A-Za-z_$][A-Za-z0-9_$]*)"
    rb"\(e,t=process\.platform\)\{return "
    rb"e\|\|(?:t===[`\"']win32[`\"']|[`\"']win32[`\"']===t)\|\|(?:t===[`\"']linux[`\"']|[`\"']linux[`\"']===t)\?"
    rb"(?P<production>[A-Za-z_$][A-Za-z0-9_$]*|`[a-z-]+`|\"[a-z-]+\"):"
    rb"(?P<development>[A-Za-z_$][A-Za-z0-9_$]*|`[a-z-]+`|\"[a-z-]+\")\}"
)

# The helper is called as ``ns.name(`` or, since build 61615, ``(0,ns.name)(``.
PROTOCOL_CALLEE = (
    rb"(?:[A-Za-z_$][A-Za-z0-9_$]*\.[A-Za-z_$][A-Za-z0-9_$]*"
    rb"|\(0,[A-Za-z_$][A-Za-z0-9_$]*\.[A-Za-z_$][A-Za-z0-9_$]*\))\("
)

# The member holding the protocol helper is minified too, and it is renamed on
# the vendor's own schedule: builds up to 6415 called it ``u``, 6644 onwards call
# it ``K``. Pinning the name meant every clone build failed the moment that
# letter changed, which is the same mistake the note above warns about. The
# anchors that make this unambiguous are the literal message key and the
# ``isPackaged`` argument either side of it, not the name in the middle.
OAUTH_CALLBACK_HANDLER = re.compile(
    rb'"app-connect-oauth-callback-url":async\(\)=>\(\{callbackUrl:`\$\{'
    + PROTOCOL_CALLEE +
    rb"(?P<electron>[A-Za-z_$][A-Za-z0-9_$]*)\.app\.isPackaged\)"
    rb"\}://connector/oauth_callback`\}\)"
)

# Build 51333 dropped the ``app-connect-oauth-callback-url`` message handler
# and moved the same lookup onto a class method that returns the bare URL
# string instead of ``{callbackUrl}``. Both shapes are kept: older builds are
# still rebuilt from archived bundles and the patcher must recognise either.
OAUTH_CALLBACK_GETTER = re.compile(
    rb"async getCallbackUrl\(\)\{return`\$\{"
    + PROTOCOL_CALLEE +
    rb"(?P<electron>[A-Za-z_$][A-Za-z0-9_$]*)\.app\.isPackaged\)"
    rb"\}://connector/oauth_callback`\}"
)
OAUTH_PATCHED_CALLBACKS = (
    b"callbackUrl:`codex://connector/oauth_callback`",
    b"return`codex://connector/oauth_callback`}",
)

OPEN_URL_HANDLER = re.compile(
    rb"return (?P<mac>[A-Za-z_$][A-Za-z0-9_$]*)&&"
    rb"(?P<app>[A-Za-z_$][A-Za-z0-9_$]*)\.on\([`\"']open-url[`\"'],\("
    rb"(?P<event>[A-Za-z_$][A-Za-z0-9_$]*),(?P<url>[A-Za-z_$][A-Za-z0-9_$]*)"
    rb"\)=>\{let (?P<route>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"(?P<parse>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=url)\);(?P=route)&&\("
    rb"(?P<queue>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)\),"
    rb"(?P<callback>[A-Za-z_$][A-Za-z0-9_$]*)\?\.\("
    rb"(?P<predicate>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)\)\?"
    rb"(?P=url):void 0\),(?P=event)\.preventDefault\(\)\)\}\),"
)

# Build 6321 moved macOS URL intake into a shared open-path queue. The route
# behavior is the same, but the listener now delegates to a local function so
# initial argv URLs and later ``open-url`` events take one path. Match that
# complete shape: patching only the short ``open-url`` wrapper would not cover
# an OAuth callback delivered while the app is starting.
#
# Build 6644 started passing the original URL to the predicate alongside the
# parsed route, so its argument list is optional here. What the predicate
# decides is unchanged, the patch does not rebuild the call, and requiring the
# single-argument form meant every clone build failed against 6644 and later.
QUEUED_OPEN_URL_HANDLER = re.compile(
    rb"(?P<prefix>if\((?P<enabled>[A-Za-z_$][A-Za-z0-9_$]*)\)\{let "
    rb"(?P<handler>[A-Za-z_$][A-Za-z0-9_$]*)=\("
    rb"(?P<url>[A-Za-z_$][A-Za-z0-9_$]*),(?P<event>[A-Za-z_$][A-Za-z0-9_$]*)"
    rb"\)=>\{let (?P<route>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"(?P<parse>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=url)\);if\((?P=route)\)\{"
    rb"(?P<queue>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)\),"
    rb"(?P<callback>[A-Za-z_$][A-Za-z0-9_$]*)\?\.\("
    rb"(?P<predicate>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)(?:,(?P=url))?\)\?"
    rb"(?P=url):void 0\)),"
    rb"(?P<suffix>(?P=event)\?\.preventDefault\(\);return\}let "
    rb"(?P<path>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"(?P<parse_path>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=url)\);"
    rb"(?P=path)&&\((?P<open_path>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=path)\),"
    rb"(?P=event)\?\.preventDefault\(\)\)\};"
    rb"(?P<app>[A-Za-z_$][A-Za-z0-9_$]*)\.on\([`\"']open-url[`\"'],\("
    rb"(?P<listener_event>[A-Za-z_$][A-Za-z0-9_$]*),"
    rb"(?P<listener_url>[A-Za-z_$][A-Za-z0-9_$]*)\)=>\{"
    rb"(?P=handler)\((?P=listener_url),(?P=listener_event)\)\}\);)"
)

# Build 6971 folded macOS URL intake into one shared handler. The codex-route
# branch and the http(s) branch live in a single arrow function, the
# ``open-url`` listener delegates to it, and a startup drain then replays the
# URLs an early open-path queue captured before this handler existed. The
# deep-link callback no longer receives a predicate ternary; it takes a source
# URL derived from the route (the derivation call keeps its second argument
# optional — requiring one argument shape is what broke against 6644).
# Insertion still lands between the deep-link callback and preventDefault, so
# a drained startup delivery takes the same restored-ownership path as a live
# event: the drain invokes the handler without an event, and the event is
# optional throughout. The minifier reuses one-letter names across scopes
# (this build names both the handler and the route ``n``, and both the url
# parameter and the app ``e``), so every backreference below stays within a
# single scope and same-looking names still get distinct groups.
# Build 12404 wraps the same handler in a guarded function and registers a
# universal-link listener before draining. Preserve both shipped layouts.
# Build 31256 skips the deep-link callback for one route kind
# (``n.kind!==`wakeQueuedThread`&&d?.(...)``), so that guard is optional.
DRAINED_OPEN_URL_HANDLER = re.compile(
    rb"(?P<prefix>(?:if\([A-Za-z_$][A-Za-z0-9_$]*\)\{|"
    rb"function [A-Za-z_$][A-Za-z0-9_$]*\(\)\{if\(!"
    rb"[A-Za-z_$][A-Za-z0-9_$]*\)return;)let "
    rb"(?P<handler>[A-Za-z_$][A-Za-z0-9_$]*)=\("
    rb"(?P<url>[A-Za-z_$][A-Za-z0-9_$]*),(?P<event>[A-Za-z_$][A-Za-z0-9_$]*)"
    rb"\)=>\{let (?P<route>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"(?P<parse>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=url)\);if\((?P=route)\)\{"
    rb"(?P<queue>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)\),"
    rb"(?:(?P=route)\.kind!==[`\"'][A-Za-z]+[`\"']&&)?"
    rb"(?P<callback>[A-Za-z_$][A-Za-z0-9_$]*)\?\.\("
    rb"(?P<source>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)(?:,(?P=url))?\)\)),"
    rb"(?P<suffix>(?P=event)\?\.preventDefault\(\);return\}let "
    rb"(?P<http>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"(?P<parse_http>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=url)\);"
    rb"(?P=http)&&\((?P<queue_http>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=http)\),"
    rb"(?P=event)\?\.preventDefault\(\)\)\};"
    rb"(?P<app>[A-Za-z_$][A-Za-z0-9_$]*)\.on\([`\"']open-url[`\"'],\("
    rb"(?P<listener_event>[A-Za-z_$][A-Za-z0-9_$]*),"
    rb"(?P<listener_url>[A-Za-z_$][A-Za-z0-9_$]*)\)=>\{"
    rb"(?P=handler)\((?P=listener_url),(?P=listener_event)\)\}\)"
    rb"(?:,[A-Za-z_$][A-Za-z0-9_$]*\.[A-Za-z_$][A-Za-z0-9_$]*\("
    rb"(?P=app),\([A-Za-z_$][A-Za-z0-9_$]*,"
    rb"(?P<universal_route>[A-Za-z_$][A-Za-z0-9_$]*)\)=>\("
    rb"(?P=queue)\((?P=universal_route)\),(?P=callback)\?\.\(void 0\),!0\)\))?;"
    rb"for\(let (?P<drained>[A-Za-z_$][A-Za-z0-9_$]*) of "
    rb"(?P<queue_module>[A-Za-z_$][A-Za-z0-9_$]*)\."
    rb"(?P<flush>[A-Za-z_$][A-Za-z0-9_$]*)\(\)\)"
    rb"(?P=handler)\((?P=drained)\)\})"
)


# Build 61615 stopped declaring the deep-link and http(s) branches as separate
# statements the earlier shapes shared: the handler gains a leading space-page
# branch and the codex-route branch is now just ``if(route){...}``. Only that
# branch is matched, anchored by what must follow it (the http(s) fallback and
# the ``open-url`` registration inside the startup drain), so the leading
# space-page code can change without breaking the patch. The wake guard is
# written ``"kind"!==route.kind&&`` here, and optional, as in 31256.
INLINE_OPEN_URL_HANDLER = re.compile(
    rb"(?P<prefix>if\((?P<route>[A-Za-z_$][A-Za-z0-9_$]*)\)\{"
    rb"(?P<queue>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)\),"
    rb"(?:[\"`][A-Za-z]+[\"`]!==(?P=route)\.kind&&)?"
    rb"(?P<callback>[A-Za-z_$][A-Za-z0-9_$]*)\?\.\("
    rb"(?P<source>[A-Za-z_$][A-Za-z0-9_$]*)\((?P=route)(?:,[A-Za-z_$][A-Za-z0-9_$]*)?\)\)),"
    rb"(?P<suffix>(?P<event>[A-Za-z_$][A-Za-z0-9_$]*)\?\.preventDefault\(\);return\}"
    rb"let (?P<http>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"(?P<parse_http>[A-Za-z_$][A-Za-z0-9_$]*)\([A-Za-z_$][A-Za-z0-9_$]*\);"
    rb"(?P=http)&&\([A-Za-z_$][A-Za-z0-9_$]*\((?P=http)\),"
    rb"(?P=event)\?\.preventDefault\(\)\)\};"
    rb"for\(let [A-Za-z_$][A-Za-z0-9_$]* of\("
    rb"[A-Za-z_$][A-Za-z0-9_$]*\.on\([`\"']open-url[`\"'],)"
)


# Build 41890 split parsing from queueing: every link, from any source, goes
# through one small function that takes the URL and where it came from, and the
# ``open-url`` listener and the startup drain both call it with "os". Only that
# function is matched. The lookahead requires the listener to call it, so an
# unrelated function with the same shape is never patched.
SOURCED_OPEN_URL_HANDLER = re.compile(
    rb"(?P<prefix>function (?P<handler>[A-Za-z_$][A-Za-z0-9_$]*)\("
    rb"(?P<url>[A-Za-z_$][A-Za-z0-9_$]*),(?P<source>[A-Za-z_$][A-Za-z0-9_$]*),"
    rb"(?P<host>[A-Za-z_$][A-Za-z0-9_$]*)\)\{let (?P<entry>[A-Za-z_$][A-Za-z0-9_$]*)="
    rb"[A-Za-z_$][A-Za-z0-9_$]*\((?P=url),(?P=source),(?P=host)\);)"
    rb"(?P<suffix>return null!=(?P=entry)&&[A-Za-z_$][A-Za-z0-9_$]*\(\[(?P=entry)\]\)\})"
    rb"(?=.{0,8000}?\.on\([`\"']open-url[`\"'],\("
    rb"(?P<event>[A-Za-z_$][A-Za-z0-9_$]*),(?P<listener_url>[A-Za-z_$][A-Za-z0-9_$]*)\)=>\{"
    rb"(?P=handler)\((?P=listener_url),[`\"']os[`\"']\)&&(?P=event)\.preventDefault\(\)\}\))",
    re.DOTALL,
)


class PatchError(RuntimeError):
    pass


@dataclass
class Archive:
    path: Path
    header: dict[str, Any]
    header_json: bytes
    data_offset: int
    size: int


@dataclass
class Member:
    path: str
    entry: dict[str, Any]
    offset: int
    size: int


def read_archive(path: Path) -> Archive:
    with path.open("rb") as archive:
        prefix = archive.read(16)
        if len(prefix) != 16:
            raise PatchError("the ASAR header is truncated")
        size_pickle_payload, header_pickle_size, header_payload, json_size = struct.unpack(
            "<IIII", prefix
        )
        if size_pickle_payload != 4:
            raise PatchError("the ASAR size pickle has an unexpected shape")
        if header_pickle_size != header_payload + 4:
            raise PatchError("the ASAR header pickle sizes disagree")
        if json_size > header_payload - 4:
            raise PatchError("the ASAR JSON size exceeds its header payload")
        header_json = archive.read(json_size)
        try:
            header = json.loads(header_json)
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise PatchError(f"the ASAR file table is invalid JSON: {error}") from error
        data_offset = 8 + header_pickle_size
        archive.seek(0, os.SEEK_END)
        size = archive.tell()
    if data_offset > size:
        raise PatchError("the ASAR data offset is outside the archive")
    return Archive(path, header, header_json, data_offset, size)


def members(archive: Archive) -> Iterator[Member]:
    def walk(files: dict[str, Any], parent: str = "") -> Iterator[Member]:
        for name, entry in files.items():
            member_path = f"{parent}/{name}" if parent else name
            child_files = entry.get("files")
            if isinstance(child_files, dict):
                yield from walk(child_files, member_path)
                continue
            if entry.get("unpacked") or "offset" not in entry or "size" not in entry:
                continue
            try:
                offset = int(entry["offset"])
                size = int(entry["size"])
            except (TypeError, ValueError) as error:
                raise PatchError(f"invalid offset or size for {member_path}") from error
            if offset < 0 or size < 0 or archive.data_offset + offset + size > archive.size:
                raise PatchError(f"member lies outside the archive: {member_path}")
            yield Member(member_path, entry, offset, size)

    files = archive.header.get("files")
    if not isinstance(files, dict):
        raise PatchError("the ASAR file table has no files dictionary")
    yield from walk(files)


def read_member(archive: Archive, member: Member) -> bytes:
    with archive.path.open("rb") as source:
        source.seek(archive.data_offset + member.offset)
        data = source.read(member.size)
    if len(data) != member.size:
        raise PatchError(f"member is truncated: {member.path}")
    return data


def patched_helper(match: re.Match[bytes]) -> bytes:
    function_name = match.group("function")
    production = match.group("production")
    development = match.group("development")
    return (
        b"function "
        + function_name
        + b"(e,t=process.platform){return "
        + PATCH_INSERTION
        + b"(e||t===`win32`||t===`linux`?"
        + production
        + b":"
        + development
        + b")}"
    )


def locate_protocol_member(archive: Archive) -> tuple[Member, bytes, bool]:
    patched: list[tuple[Member, bytes]] = []
    unpatched: list[tuple[Member, bytes, re.Match[bytes]]] = []
    for member in members(archive):
        if not member.path.endswith(".js") or member.size == 0:
            continue
        data = read_member(archive, member)
        if not all(marker in data for marker in REQUIRED_NEIGHBOURS):
            continue
        if PATCH_INSERTION in data:
            patched.append((member, data))
            continue
        matches = list(PROTOCOL_HELPER.finditer(data))
        if len(matches) == 1:
            unpatched.append((member, data, matches[0]))
        elif matches:
            raise PatchError(
                f"found {len(matches)} protocol helpers in {member.path}; refusing an ambiguous patch"
            )
    if patched and unpatched:
        raise PatchError("the archive contains both patched and unpatched protocol helpers")
    if len(patched) == 1:
        return patched[0][0], patched[0][1], True
    if len(unpatched) == 1:
        member, data, match = unpatched[0]
        replacement = patched_helper(match)
        return member, data[: match.start()] + replacement + data[match.end() :], False
    count = len(patched) + len(unpatched)
    if count == 0:
        raise PatchError(
            "the packaged app no longer contains the expected OAuth/deep-link protocol helper"
        )
    raise PatchError(f"found {count} candidate protocol members; refusing an ambiguous patch")


def oauth_ownership_guard(electron: bytes) -> bytes:
    app = electron + b".app"
    return (
        b"if(!"
        + app
        + b".setAsDefaultProtocolClient(`codex`)&&!"
        + app
        + b".isDefaultProtocolClient(`codex`))throw Error(`"
        + OAUTH_PATCH_MARKER
        + b"`);"
    )


def patched_oauth_handler(match: re.Match[bytes]) -> bytes:
    return (
        b'"app-connect-oauth-callback-url":async()=>{'
        + oauth_ownership_guard(match.group("electron"))
        + b"return{callbackUrl:`codex://connector/oauth_callback`}}"
    )


def patched_oauth_getter(match: re.Match[bytes]) -> bytes:
    return (
        b"async getCallbackUrl(){"
        + oauth_ownership_guard(match.group("electron"))
        + b"return`codex://connector/oauth_callback`}"
    )


def locate_oauth_member(archive: Archive) -> tuple[Member, bytes, bool]:
    patched: list[tuple[Member, bytes]] = []
    unpatched: list[tuple[Member, bytes, re.Match[bytes]]] = []
    for member in members(archive):
        if not member.path.endswith(".js") or member.size == 0:
            continue
        data = read_member(archive, member)
        if OAUTH_PATCH_MARKER in data:
            if data.count(OAUTH_PATCH_MARKER) != 1 or sum(
                data.count(callback) for callback in OAUTH_PATCHED_CALLBACKS
            ) != 1:
                raise PatchError(
                    f"the OAuth ownership patch is malformed in {member.path}"
                )
            patched.append((member, data))
            continue
        matches = list(OAUTH_CALLBACK_HANDLER.finditer(data)) + list(
            OAUTH_CALLBACK_GETTER.finditer(data)
        )
        if len(matches) == 1:
            unpatched.append((member, data, matches[0]))
        elif matches:
            raise PatchError(
                f"found {len(matches)} OAuth callback handlers in {member.path}; refusing an ambiguous patch"
            )
    if patched and unpatched:
        raise PatchError("the archive contains both patched and unpatched OAuth handlers")
    if len(patched) == 1:
        return patched[0][0], patched[0][1], True
    if len(unpatched) == 1:
        member, data, match = unpatched[0]
        replacement = (
            patched_oauth_getter(match)
            if match.re is OAUTH_CALLBACK_GETTER
            else patched_oauth_handler(match)
        )
        return member, data[: match.start()] + replacement + data[match.end() :], False
    count = len(patched) + len(unpatched)
    if count == 0:
        raise PatchError("the packaged app no longer contains the expected OAuth callback handler")
    raise PatchError(f"found {count} candidate OAuth members; refusing an ambiguous patch")


def patched_open_url_handler(match: re.Match[bytes]) -> bytes:
    mac = match.group("mac")
    app = match.group("app")
    event = match.group("event")
    url = match.group("url")
    route = match.group("route")
    parse = match.group("parse")
    queue = match.group("queue")
    callback = match.group("callback")
    predicate = match.group("predicate")
    return (
        b"return "
        + mac
        + b"&&"
        + app
        + b".on(`open-url`,("
        + event
        + b"," + url + b")=>{let " + route + b"=" + parse + b"(" + url + b");if("
        + route
        + b"){"
        + queue
        + b"("
        + route
        + b"),"
        + callback
        + b"?.("
        + predicate
        + b"("
        + route
        + b")?"
        + url
        + b":void 0);if("
        + route
        + b".kind===`connectorOAuthCallback`&&process.env."
        + RESTORE_PATCH_MARKER
        + b"&&process.env.DOPPEL_PRIMARY_APP&&process.env.DOPPEL_PRIMARY_BUNDLE_ID)try{"
        + b'require("node:child_process").spawn(process.env.'
        + RESTORE_PATCH_MARKER
        + b",[`set`,`codex`,process.env.DOPPEL_PRIMARY_APP,process.env.DOPPEL_PRIMARY_BUNDLE_ID],{detached:!0,stdio:`ignore`}).unref()}catch{}"
        + event
        + b".preventDefault()}}),"
    )


def patched_queued_open_url_handler(match: re.Match[bytes]) -> bytes:
    route = match.group("route")
    return (
        match.group("prefix")
        + b";if("
        + route
        + b".kind===`connectorOAuthCallback`&&process.env."
        + RESTORE_PATCH_MARKER
        + b"&&process.env.DOPPEL_PRIMARY_APP&&process.env.DOPPEL_PRIMARY_BUNDLE_ID)try{"
        + b'require("node:child_process").spawn(process.env.'
        + RESTORE_PATCH_MARKER
        + b",[`set`,`codex`,process.env.DOPPEL_PRIMARY_APP,process.env.DOPPEL_PRIMARY_BUNDLE_ID],{detached:!0,stdio:`ignore`}).unref()}catch{};"
        + match.group("suffix")
    )


def patched_drained_open_url_handler(match: re.Match[bytes]) -> bytes:
    route = match.group("route")
    return (
        match.group("prefix")
        + b";if("
        + route
        + b".kind===`connectorOAuthCallback`&&process.env."
        + RESTORE_PATCH_MARKER
        + b"&&process.env.DOPPEL_PRIMARY_APP&&process.env.DOPPEL_PRIMARY_BUNDLE_ID)try{"
        + b'require("node:child_process").spawn(process.env.'
        + RESTORE_PATCH_MARKER
        + b",[`set`,`codex`,process.env.DOPPEL_PRIMARY_APP,process.env.DOPPEL_PRIMARY_BUNDLE_ID],{detached:!0,stdio:`ignore`}).unref()}catch{};"
        + match.group("suffix")
    )


def patched_inline_open_url_handler(match: re.Match[bytes]) -> bytes:
    route = match.group("route")
    return (
        match.group("prefix")
        + b";if("
        + route
        + b".kind===`connectorOAuthCallback`&&process.env."
        + RESTORE_PATCH_MARKER
        + b"&&process.env.DOPPEL_PRIMARY_APP&&process.env.DOPPEL_PRIMARY_BUNDLE_ID)try{"
        + b'require("node:child_process").spawn(process.env.'
        + RESTORE_PATCH_MARKER
        + b",[`set`,`codex`,process.env.DOPPEL_PRIMARY_APP,process.env.DOPPEL_PRIMARY_BUNDLE_ID],{detached:!0,stdio:`ignore`}).unref()}catch{};"
        + match.group("suffix")
    )


def patched_sourced_open_url_handler(match: re.Match[bytes]) -> bytes:
    # Links opened inside the app never took codex:// from the primary, so only
    # the ones macOS delivered hand it back.
    return (
        match.group("prefix")
        + b"if(`os`==="
        + match.group("source")
        + b"&&"
        + match.group("entry")
        + b"?.route?.kind===`connectorOAuthCallback`&&process.env."
        + RESTORE_PATCH_MARKER
        + b"&&process.env.DOPPEL_PRIMARY_APP&&process.env.DOPPEL_PRIMARY_BUNDLE_ID)try{"
        + b'require("node:child_process").spawn(process.env.'
        + RESTORE_PATCH_MARKER
        + b",[`set`,`codex`,process.env.DOPPEL_PRIMARY_APP,process.env.DOPPEL_PRIMARY_BUNDLE_ID],{detached:!0,stdio:`ignore`}).unref()}catch{};"
        + match.group("suffix")
    )


def locate_restore_member(archive: Archive) -> tuple[Member, bytes, bool]:
    patched: list[tuple[Member, bytes]] = []
    unpatched: list[tuple[Member, bytes, str, re.Match[bytes]]] = []
    for member in members(archive):
        if not member.path.endswith(".js") or member.size == 0:
            continue
        data = read_member(archive, member)
        if RESTORE_PATCH_MARKER in data:
            if data.count(RESTORE_PATCH_MARKER) != 2 or data.count(
                RESTORE_SPAWN_MARKER
            ) != 1:
                raise PatchError(
                    f"the OAuth handler restoration patch is malformed in {member.path}"
                )
            patched.append((member, data))
            continue
        handler_matches = [
            ("legacy", match) for match in OPEN_URL_HANDLER.finditer(data)
        ] + [
            ("queued", match) for match in QUEUED_OPEN_URL_HANDLER.finditer(data)
        ] + [
            ("drained", match) for match in DRAINED_OPEN_URL_HANDLER.finditer(data)
        ] + [
            ("inline", match) for match in INLINE_OPEN_URL_HANDLER.finditer(data)
        ] + [
            ("sourced", match) for match in SOURCED_OPEN_URL_HANDLER.finditer(data)
        ]
        if not handler_matches:
            continue
        if len(handler_matches) != 1:
            raise PatchError(
                f"the callback restoration target is ambiguous in {member.path}"
            )
        handler_kind, handler_match = handler_matches[0]
        unpatched.append((member, data, handler_kind, handler_match))
    if patched and unpatched:
        raise PatchError("the archive contains both patched and unpatched callback restorers")
    if len(patched) == 1:
        return patched[0][0], patched[0][1], True
    if len(unpatched) == 1:
        member, data, handler_kind, match = unpatched[0]
        if handler_kind == "legacy":
            replacement = patched_open_url_handler(match)
        elif handler_kind == "queued":
            replacement = patched_queued_open_url_handler(match)
        elif handler_kind == "inline":
            replacement = patched_inline_open_url_handler(match)
        elif handler_kind == "sourced":
            replacement = patched_sourced_open_url_handler(match)
        else:
            replacement = patched_drained_open_url_handler(match)
        return member, data[: match.start()] + replacement + data[match.end() :], False
    count = len(patched) + len(unpatched)
    if count == 0:
        raise PatchError("the packaged app no longer contains the expected open-url handler")
    raise PatchError(f"found {count} callback restoration members; refusing an ambiguous patch")


# Every ChatGPT copy runs Work Louder's driver for the Codex Micro / Creator
# Micro pad and opens it over HID on its own. Ownership is only arbitrated
# between windows of one app, so with clones running every press (push-to-talk
# included) reaches every copy at once. The stock app cannot be patched, so
# clones leave the pad to it unless DOPPEL_CODEX_MICRO=1 opts one in. The
# service's ``start`` is the single place that opens HID; marking it stopped
# also makes ``updateLighting`` a no-op.
MICRO_PATCH_MARKER = b"process.env.DOPPEL_CODEX_MICRO"
MICRO_SERVICE_NEIGHBOUR = b"CodexMicroService"
MICRO_START = re.compile(
    rb"start\(\)\{if\((?:this\.lifecycleState!==[`\"']started[`\"']|[`\"']started[`\"']!==this\.lifecycleState)\)\{"
)
MICRO_GATE = (
    b"if(" + MICRO_PATCH_MARKER + b"!==`1`){this.lifecycleState=`stopped`;return}"
)
MICRO_PATCHED_START = re.compile(
    rb"start\(\)\{" + re.escape(MICRO_GATE) + rb"if\("
    rb"(?:this\.lifecycleState!==[`\"']started[`\"']|[`\"']started[`\"']!==this\.lifecycleState)\)\{"
)


def patched_micro_start(data: bytes) -> bytes:
    return MICRO_START.sub(lambda match: b"start(){" + MICRO_GATE + match.group(0)[len(b"start(){"):], data)


# Each Bluetooth channel of the pad enumerates as its own device whose product
# name ends in "#<channel>". The macOS discovery addon reports only the HID
# path, so the owner looks the name up through the node-hid copy the device kit
# already ships and keeps to DOPPEL_MICRO_CHANNEL, leaving the other channels
# to another app. USB always passes, and a failed lookup keeps every device.
MICRO_CHANNEL_MARKER = b"process.env.DOPPEL_MICRO_CHANNEL"
MICRO_DISCOVERY = re.compile(
    rb"this\.findDevices=([A-Za-z_$][\w$]*)\.findDevices\?\?([A-Za-z_$][\w$]*),")
MICRO_PATCHED_DISCOVERY = (
    rb"this.findDevices=\1.findDevices??(async()=>{let d=await \2(),c=" + MICRO_CHANNEL_MARKER +
    rb";if(c==null)return d;try{let m=require(`node:module`),"
    rb"r=m.createRequire(m.createRequire(m.createRequire(__filename).resolve(`@worklouder/device-kit-oai`))"
    rb".resolve(`@worklouder/wl-device-kit`)),"
    rb"n=new Map((await r(`node-hid`).devicesAsync()).map(x=>[x.path,x.product]));"
    rb"return d.filter(x=>x.isUsbConnection||String(n.get(x.portPath)??``).endsWith(`#`+c))}"
    rb"catch{return d}}),"
)


def patched_micro_discovery(member: Member, data: bytes) -> tuple[bytes, bool]:
    """Return the service with its discovery kept to one channel, and whether it already was."""
    if data.count(MICRO_CHANNEL_MARKER) == 1:
        return data, True
    if MICRO_CHANNEL_MARKER in data:
        raise PatchError(f"the Codex Micro channel gate is ambiguous in {member.path}")
    sites = len(MICRO_DISCOVERY.findall(data))
    if sites == 0:
        # A reshaped discovery only costs the owner its channel choice.
        print(f"patch-deep-link: warning: Codex Micro discovery not found in {member.path}; "
              "the pad owner will use every channel", file=sys.stderr)
        return data, True
    if sites > 1:
        raise PatchError(f"the Codex Micro discovery is ambiguous in {member.path}")
    return MICRO_DISCOVERY.sub(MICRO_PATCHED_DISCOVERY, data), False


def locate_micro_member(archive: Archive) -> tuple[Member, bytes, bool] | None:
    """Return the Micro service member, or None when the build has no pad support."""
    found: list[tuple[Member, bytes, bool]] = []
    for member in members(archive):
        if not member.path.endswith(".js") or member.size == 0:
            continue
        data = read_member(archive, member)
        if MICRO_SERVICE_NEIGHBOUR not in data or b"@worklouder/device-kit-oai" not in data:
            continue
        if data.count(MICRO_PATCH_MARKER) == 1 and len(MICRO_PATCHED_START.findall(data)) == 1:
            data, channel_patched = patched_micro_discovery(member, data)
            found.append((member, data, channel_patched))
        elif MICRO_PATCH_MARKER not in data and len(MICRO_START.findall(data)) == 1:
            data, _ = patched_micro_discovery(member, patched_micro_start(data))
            found.append((member, data, False))
        elif MICRO_PATCH_MARKER not in data and not MICRO_START.search(data):
            # A reshaped service only costs the pad its single owner; failing
            # here would leave every clone unbuildable after a vendor update.
            print(f"patch-deep-link: warning: Codex Micro start not found in {member.path}; "
                  "clones will share the pad", file=sys.stderr)
        else:
            raise PatchError(f"the Codex Micro service start is ambiguous in {member.path}")
    if len(found) > 1:
        raise PatchError(f"found {len(found)} Codex Micro services; refusing an ambiguous patch")
    return found[0] if found else None


# Codex installs its 1.6 GB workspace runtime under ~/.cache/codex-runtimes
# whatever CODEX_HOME or profile it runs with, and the version it wants comes
# from a per-account Statsig layer. Two clones signed in to different accounts
# therefore reinstall over each other on every hourly update check. Clones take
# the root from DOPPEL_CODEX_RUNTIMES_ROOT instead. Only the bare root
# expression is matched: the bundled-plugin copy beneath it stays in the real
# home, because the Codex CLI trusts the openai-primary-runtime marketplace
# only at $HOME/.cache/codex-runtimes/codex-primary-runtime/plugins.
RUNTIME_ROOT_PREFIX = b"(process.env.DOPPEL_CODEX_RUNTIMES_ROOT||"
RUNTIME_ROOT_SITES = 4
UNPATCHED_RUNTIME_ROOT = re.compile(
    rb"(?<![A-Za-z0-9_$.])(?<!DOPPEL_CODEX_RUNTIMES_ROOT\|\|)"
    rb"(?:[A-Za-z_$][A-Za-z0-9_$]*\.default|[A-Za-z_$][A-Za-z0-9_$]*\(\))\.join\("
    rb"(?:[A-Za-z_$][A-Za-z0-9_$]*\.default|[A-Za-z_$][A-Za-z0-9_$]*\(\))\.homedir\(\),"
    rb"(?:`\.cache`,`codex-runtimes`|\"\.cache\",\"codex-runtimes\")\)"
)


def patched_runtime_roots(data: bytes) -> bytes:
    return UNPATCHED_RUNTIME_ROOT.sub(lambda match: RUNTIME_ROOT_PREFIX + match.group(0) + b")", data)


def runtime_root_members(archive: Archive) -> tuple[list[tuple[Member, bytes, bool]], int]:
    """Return every member that computes the runtime root, and the site count."""
    found: list[tuple[Member, bytes, bool]] = []
    sites = 0
    for member in members(archive):
        if not member.path.endswith(".js") or member.size == 0:
            continue
        data = read_member(archive, member)
        if b"`codex-runtimes`" not in data and b'"codex-runtimes"' not in data:
            continue
        patched = data.count(RUNTIME_ROOT_PREFIX)
        unpatched = len(UNPATCHED_RUNTIME_ROOT.findall(data))
        if patched + unpatched:
            sites += patched + unpatched
            found.append((member, data, unpatched == 0))
    return found, sites


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def refresh_member_integrity(entry: dict[str, Any], data: bytes) -> None:
    integrity = entry.get("integrity")
    if not isinstance(integrity, dict) or integrity.get("algorithm") != "SHA256":
        raise PatchError("the protocol member lacks the expected SHA256 integrity metadata")
    block_size = integrity.get("blockSize")
    if not isinstance(block_size, int) or block_size <= 0:
        raise PatchError("the protocol member has an invalid integrity block size")
    integrity["hash"] = digest(data)
    integrity["blocks"] = [digest(data[index : index + block_size]) for index in range(0, len(data), block_size)]


def encode_header(header: dict[str, Any]) -> tuple[bytes, bytes]:
    header_json = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    padding = b"\0" * ((-len(header_json)) % 4)
    header_payload_size = 4 + len(header_json) + len(padding)
    header_pickle_size = 4 + header_payload_size
    prefix = struct.pack(
        "<IIII", 4, header_pickle_size, header_payload_size, len(header_json)
    )
    return prefix + header_json + padding, header_json


def copy_exact(source: Any, destination: Any, count: int) -> None:
    remaining = count
    while remaining:
        chunk = source.read(min(1024 * 1024, remaining))
        if not chunk:
            raise PatchError("the ASAR data ended while it was being rewritten")
        destination.write(chunk)
        remaining -= len(chunk)


def rewrite_archive(archive: Archive, member: Member, new_data: bytes) -> None:
    all_members = list(members(archive))
    delta = len(new_data) - member.size
    member.entry["size"] = len(new_data)
    refresh_member_integrity(member.entry, new_data)
    for other in all_members:
        if other.entry is member.entry:
            continue
        if other.offset > member.offset:
            other.entry["offset"] = str(other.offset + delta)

    encoded_header, header_json = encode_header(archive.header)
    original_mode = stat.S_IMODE(archive.path.stat().st_mode)
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w+b", prefix=f".{archive.path.name}.", dir=archive.path.parent, delete=False
        ) as destination, archive.path.open("rb") as source:
            temporary_path = Path(destination.name)
            destination.write(encoded_header)
            source.seek(archive.data_offset)
            copy_exact(source, destination, member.offset)
            destination.write(new_data)
            source.seek(archive.data_offset + member.offset + member.size)
            copy_exact(
                source,
                destination,
                archive.size - (archive.data_offset + member.offset + member.size),
            )
            destination.flush()
            os.fsync(destination.fileno())
        os.chmod(temporary_path, original_mode)
        os.replace(temporary_path, archive.path)
        temporary_path = None
    finally:
        if temporary_path is not None:
            temporary_path.unlink(missing_ok=True)

    # Force serialization before replacing the archive; the caller reloads it
    # and behaviorally verifies every required patch afterwards.
    digest(header_json)


def verify_member_integrity(entry: dict[str, Any], data: bytes) -> None:
    integrity = entry.get("integrity")
    if not isinstance(integrity, dict) or integrity.get("algorithm") != "SHA256":
        raise PatchError("the patched member lacks SHA256 integrity metadata")
    block_size = integrity.get("blockSize")
    expected_blocks = integrity.get("blocks")
    if not isinstance(block_size, int) or block_size <= 0 or not isinstance(expected_blocks, list):
        raise PatchError("the patched member integrity metadata is invalid")
    actual_blocks = [digest(data[index : index + block_size]) for index in range(0, len(data), block_size)]
    if integrity.get("hash") != digest(data) or expected_blocks != actual_blocks:
        raise PatchError("the patched member integrity hashes do not match its contents")


def patch(path: Path) -> str:
    archive = read_archive(path)
    member, data, already_patched = locate_protocol_member(archive)
    if not already_patched:
        rewrite_archive(archive, member, data)

    archive = read_archive(path)
    member, data, already_patched = locate_oauth_member(archive)
    if not already_patched:
        rewrite_archive(archive, member, data)

    archive = read_archive(path)
    member, data, already_patched = locate_restore_member(archive)
    if not already_patched:
        rewrite_archive(archive, member, data)

    archive = read_archive(path)
    micro = locate_micro_member(archive)
    if micro is not None and not micro[2]:
        rewrite_archive(archive, micro[0], micro[1])

    # Rewriting one member moves every later offset, so reread between members.
    while True:
        archive = read_archive(path)
        pending = [found for found in runtime_root_members(archive)[0] if not found[2]]
        if not pending:
            break
        rewrite_archive(archive, pending[0][0], patched_runtime_roots(pending[0][1]))
    return verify(path)


def verify(path: Path) -> str:
    archive = read_archive(path)
    member, data, already_patched = locate_protocol_member(archive)
    if not already_patched:
        raise PatchError("the archive still uses the shared codex:// protocol")
    verify_member_integrity(member.entry, data)

    oauth_member, oauth_data, oauth_patched = locate_oauth_member(archive)
    if not oauth_patched:
        raise PatchError("the OAuth callback does not claim codex:// on demand")
    verify_member_integrity(oauth_member.entry, oauth_data)

    restore_member, restore_data, restore_patched = locate_restore_member(archive)
    if not restore_patched:
        raise PatchError("the OAuth callback does not restore primary codex:// ownership")
    verify_member_integrity(restore_member.entry, restore_data)

    micro = locate_micro_member(archive)
    if micro is not None:
        if not micro[2]:
            raise PatchError("the clone lacks its Codex Micro owner or channel gate")
        verify_member_integrity(micro[0].entry, micro[1])

    runtime_members, runtime_sites = runtime_root_members(archive)
    # Fewer sites than expected means one moved shape and would keep reading
    # the shared cache while the installer writes the private one. None at all
    # only costs clones their private runtime, so that warns instead of
    # leaving every clone unbuildable after a vendor update.
    if 0 < runtime_sites < RUNTIME_ROOT_SITES:
        raise PatchError(f"found {runtime_sites} of {RUNTIME_ROOT_SITES} Codex runtime roots; "
                         "refusing a partial patch")
    if runtime_sites == 0:
        print("patch-deep-link: warning: no Codex runtime root found; "
              "clones will share ~/.cache/codex-runtimes", file=sys.stderr)
    for member, data, runtime_patched in runtime_members:
        if not runtime_patched:
            raise PatchError("the clone still installs its Codex runtime in the shared home cache")
        verify_member_integrity(member.entry, data)
    return digest(archive.header_json)


def patch_integrity_digest(framework: Path, source_info: Path, clone_info: Path) -> bool:
    """Keep Electron's enabled framework digest in sync with the patched ASAR.

    Electron's __asar_integrity slot hashes sorted path/algorithm/hash strings:
    https://github.com/electron/electron/blob/main/shell/common/asar/integrity_digest.mm
    Older frameworks have no slot. Validate every active slot before writing.
    """
    def info_digest(path: Path) -> bytes:
        with path.open("rb") as file:
            integrity = plistlib.load(file)["ElectronAsarIntegrity"]
        hasher = hashlib.sha256()
        for name, entry in sorted(integrity.items()):
            if (not isinstance(name, str) or entry.get("algorithm") != "SHA256"
                    or not re.fullmatch(r"[0-9a-f]{64}", entry.get("hash", ""))):
                raise PatchError("invalid Electron ASAR integrity dictionary")
            hasher.update((name + entry["algorithm"] + entry["hash"]).encode("utf-8"))
        return hasher.digest()

    source_digest, clone_digest = info_digest(source_info), info_digest(clone_info)
    sentinel = b"AGbevlPCksUGKNL8TSn7wGmJEuJsXb2A"
    with framework.open("r+b") as file, mmap.mmap(file.fileno(), 0) as binary:
        offsets = []
        offset = binary.find(sentinel)
        while offset != -1:
            slot = offset + len(sentinel)
            if slot + 34 > len(binary):
                raise PatchError("truncated Electron ASAR integrity slot")
            used, version = binary[slot:slot + 2]
            if used not in (0, 1) or (used and version != 1):
                raise PatchError("unsupported Electron ASAR integrity slot")
            if used:
                current = binary[slot + 2:slot + 34]
                if current not in (source_digest, clone_digest):
                    raise PatchError("Electron framework digest does not match the source plist")
                if current != clone_digest:
                    offsets.append(slot + 2)
            offset = binary.find(sentinel, slot + 34)
        for offset in offsets:
            binary[offset:offset + 32] = clone_digest
        binary.flush()
    return bool(offsets)


CLAUDE_BOOTSTRAP = (
    b'"use strict";globalThis.doppelClaude=require(process.resourcesPath+'
    b'"/Doppel/claude-profile.cjs").install(require("electron"),'
    b'JSON.parse(require("node:fs").readFileSync(process.resourcesPath+'
    b'"/Doppel/claude.json","utf8")));'
)
CLAUDE_AUTH = re.compile(
    rb'(async function [\w$]+\(e,t\)\{)(let n=t\.logPrefix\?\?"\[Auth\]",r=new URL\(e\);)'
)
CLAUDE_AUTH_MARKER = b't=globalThis.doppelClaude.prepareLogin(t);'
CLAUDE_UPDATE_MARKER = b'(true/*Doppel: updates managed*/)'
CLAUDE_UPDATE = re.compile(rb'(?<![\w$.])[\w$]+(?:\.[\w$]+)*\(\)\.autoUpdate\.disabled\b')
# Check the branches that stop a download check, a manual check, and a
# staged restart. Extra policy reads (for example in telemetry) are harmless.
_CLAUDE_MANAGED_IF = rb'(?<![\w$.])if\(' + re.escape(CLAUDE_UPDATE_MARKER) + rb'\)'
_CLAUDE_LOGGER = rb'[\w$]+(?:\.[\w$]+)*'
CLAUDE_UPDATER_GUARDS = {
    'download check': re.compile(
        _CLAUDE_MANAGED_IF + rb'return ' + _CLAUDE_LOGGER
        + rb'\("\[updater\] Skipping update check: auto-updates disabled by enterprise policy"\)'
    ),
    'manual check': re.compile(
        _CLAUDE_MANAGED_IF + rb'\{' + _CLAUDE_LOGGER
        + rb'\("\[updater\] manual check skipped: enterprise policy"\);return\}'
    ),
    'staged restart': re.compile(
        _CLAUDE_MANAGED_IF + rb'\{' + _CLAUDE_LOGGER
        + rb'\("auto-updates disabled by enterprise policy"\);return\}'
    ),
}


def claude_updater_guards(data: bytes) -> set[str]:
    return {name for name, pattern in CLAUDE_UPDATER_GUARDS.items() if pattern.search(data)}


def require_claude_updater_guards(guards: set[str], update_sites: int) -> None:
    missing = CLAUDE_UPDATER_GUARDS.keys() - guards
    if missing:
        raise PatchError(
            f'Claude updater patch is missing guards for {", ".join(sorted(missing))} '
            f'({update_sites} recognized updater policy reads)'
        )


def verify_claude(path: Path) -> str:
    archive = read_archive(path)
    counts = [0, 0, 0]
    guards: set[str] = set()
    for member in members(archive):
        if not member.path.startswith('.vite/build/index') or not member.path.endswith('.js'):
            continue
        data = read_member(archive, member)
        if CLAUDE_UPDATE.search(data):
            raise PatchError('Claude still has unpatched updater controls')
        found = [data.count(marker) for marker in
                 (CLAUDE_BOOTSTRAP, CLAUDE_AUTH_MARKER, CLAUDE_UPDATE_MARKER)]
        if any(found):
            verify_member_integrity(member.entry, data)
        if found[2]:
            guards.update(claude_updater_guards(data))
        counts = [total + value for total, value in zip(counts, found)]
    if counts[:2] != [1, 1]:
        raise PatchError('Claude profile or authentication patch is incomplete')
    require_claude_updater_guards(guards, counts[2])
    return digest(archive.header_json)


def patch_claude(path: Path) -> str:
    archive = read_archive(path)
    replacements = []
    auth_sites = update_sites = bootstrap_sites = 0
    guards: set[str] = set()
    for member in members(archive):
        if not member.path.startswith('.vite/build/index') or not member.path.endswith('.js'):
            continue
        original = read_member(archive, member)
        if CLAUDE_BOOTSTRAP in original:
            return verify_claude(path)
        data = original
        if member.path == '.vite/build/index.pre.js':
            data = CLAUDE_BOOTSTRAP + data
            bootstrap_sites += 1
        data, count = CLAUDE_AUTH.subn(rb'\1' + CLAUDE_AUTH_MARKER + rb'\2', data)
        auth_sites += count
        data, count = CLAUDE_UPDATE.subn(CLAUDE_UPDATE_MARKER, data)
        update_sites += count
        if count:
            guards.update(claude_updater_guards(data))
        if data != original:
            verify_member_integrity(member.entry, original)
            replacements.append((member.path, data))
    # Fail closed when the vendor changes the control points we have qualified.
    if (bootstrap_sites, auth_sites) != (1, 1):
        raise PatchError('This Claude build has unsupported profile or authentication controls')
    require_claude_updater_guards(guards, update_sites)
    for name, data in replacements:
        archive = read_archive(path)
        member = next(item for item in members(archive) if item.path == name)
        rewrite_archive(archive, member, data)
    return verify_claude(path)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", choices=("chatgpt", "claude"), default="chatgpt")
    parser.add_argument("mode", choices=("patch", "verify", "integrity"))
    parser.add_argument("archive", type=Path)
    parser.add_argument("source_info", type=Path, nargs="?")
    parser.add_argument("clone_info", type=Path, nargs="?")
    arguments = parser.parse_args()
    if arguments.mode == "integrity":
        if arguments.source_info is None or arguments.clone_info is None:
            parser.error("integrity requires framework, source plist and clone plist")
    elif arguments.source_info is not None or arguments.clone_info is not None:
        parser.error("patch/verify accept only an archive")
    if not arguments.archive.is_file():
        parser.error(f"archive does not exist: {arguments.archive}")
    try:
        if arguments.mode == "integrity":
            changed = patch_integrity_digest(arguments.archive, arguments.source_info, arguments.clone_info)
            print("updated" if changed else "unchanged")
            return 0
        patch_app, verify_app = (patch_claude, verify_claude) if arguments.app == 'claude' else (patch, verify)
        header_hash = patch_app(arguments.archive) if arguments.mode == "patch" else verify_app(arguments.archive)
    except (OSError, PatchError) as error:
        print(f"patch-deep-link: {error}", file=sys.stderr)
        return 1
    print(header_hash)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
