#!/usr/bin/env python3
"""Enforce repository architectural, UI, packaging, release, and l10n invariants.

Converts mechanically checkable rules from AGENTS.md and
Documents/Daemon-XPC-Architecture.md into a fast, zero-dependency gate run by
`make check`.

Usage: check-repo-invariants.py [repo_root]

Exit 0 when clean, 65 on an invariant violation, 66 on bad usage or missing
required files.
"""

from __future__ import annotations

import json
import plistlib
import re
import sys
from pathlib import Path

SWIFT_SOURCE_DIRS = (
    "Inspector",
    "Inspectord",
    "InspectorCLI",
    "InspectorClient",
    "Shared",
)

FORBIDDEN_SPAWN_TOOLS = ("ps", "pgrep", "top", "killall", "pkill", "uicache")

# Matches calls to external-process spawning APIs (excluding member accesses
# like `UIButton(type: .system)` or `model.system`).
SPAWN_CALL_RE = re.compile(
    r"(?<![.\w])(?:Process|NSTask|posix_spawnp?|popen|system)\s*\("
)

# Matches a string literal that invokes one of the forbidden tools either as
# the whole string, as a path suffix (`/.../tool`), at the start of a shell
# command, or after a shell command separator (`;`, `|`, `&&`, `||`, `$(`, `` ` ``).
_TOOLS_ALT = "|".join(FORBIDDEN_SPAWN_TOOLS)
FORBIDDEN_TOOL_LITERAL_RE = re.compile(
    rf"(?:^|(?:;|&&|\|\||\||`|\$\()\s*)(?:(?:sudo|env)\s+)?"
    rf"(?:/[^\s\"']*/)?(?:{_TOOLS_ALT})(?=\s|$|;|&&|\|\||\||`|\))"
)

AVAILABLE_27_1_RE = re.compile(r"#available\s*\([^)]*\biOS\s+27\.1\b")
CAN_IMPORT_27_1_RE = re.compile(
    r"canImport\s*\(\s*UIKit\s*,\s*_version\s*:\s*9127\.0\.85\s*\)"
)
IF_DIRECTIVE_RE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")

CUSTOM_VIEW_BAR_ITEM_RE = re.compile(
    r"UIBarButtonItem\s*\(\s*customView\s*:\s*([A-Za-z_]\w*|\$?\w+)"
)
AXIS_VERTICAL_RE = re.compile(r"\baxisBehavior\s*=\s*\.verticalPreferred\b")
PREFERRING_VERTICAL_RE = re.compile(r"\.preferringVerticalBar\s*\(\s*\)")
MENU_REPRESENTATION_RE = re.compile(r"\bmenuRepresentation\s*=")

SYMMETRIC_SAFE_AREA_RE = re.compile(
    r"\b(?:bounds|frame)\.width\s*-\s*"
    r"(?:[^\n;]*\bsafeAreaInsets\b[^\n;]*\*\s*2\b"
    r"|[^\n;]*\b2\s*\*[^\n;]*\bsafeAreaInsets\b)"
)

SCENE_RESET_RE = re.compile(
    r"\b(?:clearSavedSceneState|SceneRestorationReset\s*\.\s*removeSavedState)\s*\("
)
UI_APP_MAIN_RE = re.compile(r"\bUIApplicationMain\s*\(")

DAEMON_FORBIDDEN_IMPORTS_RE = re.compile(
    r"^\s*(?:@\w+\s+)*import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"(UIKit|SwiftUI|ArgumentParser)\b",
    re.MULTILINE,
)
CLIENT_FORBIDDEN_IMPORT_RE = re.compile(
    r"^\s*(?:@\w+\s+)*import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?"
    r"Inspectord\b",
    re.MULTILINE,
)
DAEMON_PRIVATE_SYMBOLS_RE = re.compile(
    r"\b(ProcessSampler|DetailSampler|NetworkSampler|PeerAuthenticator)\b"
)

MKDIR_P_RE = re.compile(r"\bmkdir\b[^\n;|&]*(?:^|\s)-[A-Za-z]*p\b")
STRING_LOCALIZED_RE = re.compile(
    r'String\s*\(\s*localized\s*:\s*"((?:[^"\\\n]|\\.)*)"\s*(?:,|\))'
)
SWIFT_STRING_LITERAL_RE = re.compile(r'"((?:[^"\\\n]|\\.)*)"')

SHARED_FUNC_RE = re.compile(
    r"(?:^|[;{}]\s*)"
    r"(?P<mods>(?:(?:@\w+(?:\([^)]*\))?|\b(?:public|internal|private|fileprivate|static|class|mutating|nonmutating|override|final|async)\b)\s+)*)"
    r"func\s+(?P<name>[A-Za-z_]\w*)\s*(?:<[^>]*>)?\s*\((?P<params>[^)]*)\)",
    re.MULTILINE,
)
SHARED_STATIC_BINDING_RE = re.compile(
    r"(?:^|[;{}]\s*)"
    r"(?P<mods>(?:(?:public|internal|private|fileprivate)\s+)*)"
    r"static\s+(?:let|var)\s+(?P<rest>[^\n;{}]+)",
    re.MULTILINE,
)
SHARED_ENUM_RE = re.compile(
    r"(?:^|[;{}]\s*)"
    r"(?P<mods>(?:(?:public|internal|private|fileprivate|indirect)\s+)*)"
    r"enum\s+(?P<name>[A-Za-z_]\w*)\b[^{;\n]*",
    re.MULTILINE,
)
CLI_COMMAND_RE = re.compile(
    r"\bstruct\s+(?P<name>[A-Za-z_]\w*)\s*:\s*[^{;\n]*\bAsyncParsableCommand\b[^{;\n]*"
)
ENCODABLE_STRUCT_RE = re.compile(
    r"\bstruct\s+(?P<name>[A-Za-z_]\w*)\s*:\s*[^{;\n]*\b(?:Encodable|Codable)\b[^{;\n]*"
)
CODING_KEYS_ENUM_RE = re.compile(
    r"\benum\s+CodingKeys\s*:\s*[^{;\n]*\bCodingKey\b[^{;\n]*"
)
LIST_JSON_REQUIRED_FIELDS = ("pid", "ppid", "uid", "threads", "residentBytes", "name")


def strip_swift(text: str, *, blank_strings: bool = False) -> str:
    """Blank Swift comments (and optionally string bodies), keeping line numbers."""
    out: list[str] = []
    i, n, block_depth = 0, len(text), 0
    while i < n:
        if block_depth:
            if text.startswith("/*", i):
                block_depth += 1
                out.append("  ")
                i += 2
            elif text.startswith("*/", i):
                block_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            continue

        if text.startswith("//", i):
            end = text.find("\n", i)
            end = n if end < 0 else end
            out.append(" " * (end - i))
            i = end
        elif text.startswith("/*", i):
            block_depth = 1
            out.append("  ")
            i += 2
        elif text.startswith('"""', i):
            end = text.find('"""', i + 3)
            end = n if end < 0 else end + 3
            chunk = text[i:end]
            if blank_strings:
                out.append("".join("\n" if c == "\n" else " " for c in chunk))
            else:
                out.append(chunk)
            i = end
        elif text[i] == '"':
            start = i
            i += 1
            while i < n and text[i] != '"':
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                else:
                    i += 1
            if i < n:
                i += 1
            chunk = text[start:i]
            if blank_strings:
                out.append("".join("\n" if c == "\n" else " " for c in chunk))
            else:
                out.append(chunk)
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def strip_shell_comments(text: str) -> str:
    """Remove shell `#` comments outside quotes while preserving line numbers."""
    lines: list[str] = []
    for line in text.splitlines():
        in_single = False
        in_double = False
        escaped = False
        cut = len(line)
        for idx, ch in enumerate(line):
            if escaped:
                escaped = False
                continue
            if ch == "\\" and not in_single:
                escaped = True
                continue
            if ch == "'" and not in_double:
                in_single = not in_single
                continue
            if ch == '"' and not in_single:
                in_double = not in_double
                continue
            if ch == "#" and not in_single and not in_double:
                if idx == 0 or line[idx - 1].isspace():
                    cut = idx
                    break
        lines.append(line[:cut])
    return "\n".join(lines)


def decode_swift_literal(raw: str) -> str | None:
    """Decode a Swift single-line string literal; return None if interpolated."""
    out: list[str] = []
    i, n = 0, len(raw)
    while i < n:
        ch = raw[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        if i + 1 >= n:
            return None
        nxt = raw[i + 1]
        if nxt == "(":
            return None
        simple = {
            "\\": "\\",
            '"': '"',
            "'": "'",
            "n": "\n",
            "r": "\r",
            "t": "\t",
            "0": "\0",
        }
        if nxt in simple:
            out.append(simple[nxt])
            i += 2
        elif nxt == "u" and i + 2 < n and raw[i + 2] == "{":
            close = raw.find("}", i + 3)
            if close < 0:
                return None
            try:
                out.append(chr(int(raw[i + 3 : close], 16)))
            except ValueError:
                return None
            i = close + 1
        else:
            out.append(nxt)
            i += 2
    return "".join(out)


def swift_files(root: Path, dirs: tuple[str, ...] = SWIFT_SOURCE_DIRS) -> list[Path]:
    found: list[Path] = []
    for rel in dirs:
        base = root / rel
        if base.is_dir():
            found.extend(sorted(base.rglob("*.swift")))
    return found


def rel_path(root: Path, path: Path) -> str:
    try:
        return str(path.relative_to(root))
    except ValueError:
        return str(path)


def line_at(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


def split_top_level(text: str, sep: str = ",") -> list[str]:
    """Split text on `sep` only when outside (), [], {}, and generic <>."""
    parts: list[str] = []
    depth_paren = depth_bracket = depth_brace = depth_angle = 0
    start = 0
    n = len(text)
    for i, ch in enumerate(text):
        if ch == "(":
            depth_paren += 1
        elif ch == ")":
            depth_paren = max(0, depth_paren - 1)
        elif ch == "[":
            depth_bracket += 1
        elif ch == "]":
            depth_bracket = max(0, depth_bracket - 1)
        elif ch == "{":
            depth_brace += 1
        elif ch == "}":
            depth_brace = max(0, depth_brace - 1)
        elif ch == "<":
            prev_ch = text[i - 1] if i > 0 else ""
            next_ch = text[i + 1] if i + 1 < n else ""
            if (prev_ch.isalnum() or prev_ch == "_") and (next_ch.isalnum() or next_ch in "_[("):
                depth_angle += 1
        elif ch == ">" and depth_angle > 0:
            prev_ch = text[i - 1] if i > 0 else ""
            if prev_ch not in ("-", ">", "="):
                depth_angle -= 1
        elif (
            ch == sep
            and depth_paren == 0
            and depth_bracket == 0
            and depth_brace == 0
            and depth_angle == 0
        ):
            parts.append(text[start:i])
            start = i + 1
    parts.append(text[start:])
    return parts


def extract_braced_blocks(
    code: str, header_re: re.Pattern[str]
) -> list[tuple[re.Match[str], int, int]]:
    """Find matches of header_re followed by '{ ... }' and return (match, body_start, body_end)."""
    blocks: list[tuple[re.Match[str], int, int]] = []
    n = len(code)
    for match in header_re.finditer(code):
        brace_open = code.find("{", match.end())
        if brace_open < 0:
            continue
        between = code[match.end() : brace_open]
        if ";" in between or "}" in between:
            continue
        depth = 0
        i = brace_open
        while i < n:
            if code[i] == "{":
                depth += 1
            elif code[i] == "}":
                depth -= 1
                if depth == 0:
                    blocks.append((match, brace_open + 1, i))
                    break
            i += 1
    return blocks


def top_level_statements(body: str) -> list[tuple[int, str]]:
    """Return (offset, statement) pairs at brace depth 0 of a Swift type body."""
    statements: list[tuple[int, str]] = []
    depth = 0
    buf: list[str] = []
    stmt_start = 0
    for idx, ch in enumerate(body):
        if ch == "{":
            if depth == 0:
                buf.append("{")
            depth += 1
        elif ch == "}":
            depth = max(0, depth - 1)
            if depth == 0:
                buf.append("}")
                stmt = "".join(buf).strip()
                if stmt:
                    statements.append((stmt_start, stmt))
                buf = []
                stmt_start = idx + 1
        elif depth == 0:
            if ch in ("\n", ";"):
                stmt = "".join(buf).strip()
                if stmt:
                    statements.append((stmt_start, stmt))
                buf = []
                stmt_start = idx + 1
            else:
                if not buf and ch.isspace():
                    stmt_start = idx + 1
                else:
                    buf.append(ch)
    stmt = "".join(buf).strip()
    if stmt:
        statements.append((stmt_start, stmt))
    return statements


# 1. No hardcoded /var/jb install prefix in Swift sources.
def check_no_hardcoded_var_jb(root: Path) -> list[str]:
    violations: list[str] = []
    for path in swift_files(root):
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=False)
        for match in re.finditer(r"/var/jb(?=/|[\s\"'\\]|$)", code):
            line = line_at(code, match.start())
            violations.append(
                f"{rel_path(root, path)}:{line}: hardcoded '/var/jb' prefix in Swift source "
                "(derive bootstrap root dynamically via proc_pidpath)"
            )
    return violations


# 2. No spawning external process-inspection / UI tools in Swift sources.
def check_no_external_tool_spawns(root: Path) -> list[str]:
    violations: list[str] = []
    for path in swift_files(root):
        raw = path.read_text(encoding="utf-8", errors="replace")
        no_comments = strip_swift(raw, blank_strings=False)
        code_only = strip_swift(raw, blank_strings=True)
        no_comment_lines = no_comments.splitlines()
        seen_lines: set[int] = set()
        for spawn in SPAWN_CALL_RE.finditer(code_only):
            spawn_line = line_at(code_only, spawn.start())
            lo = max(0, spawn_line - 16)
            hi = min(len(no_comment_lines), spawn_line + 16)
            window = "\n".join(no_comment_lines[lo:hi])
            for lit in SWIFT_STRING_LITERAL_RE.finditer(window):
                decoded = decode_swift_literal(lit.group(1))
                candidate = decoded if decoded is not None else lit.group(1)
                tool_match = FORBIDDEN_TOOL_LITERAL_RE.search(candidate.strip())
                if tool_match and spawn_line not in seen_lines:
                    seen_lines.add(spawn_line)
                    violations.append(
                        f"{rel_path(root, path)}:{spawn_line}: spawning external tool "
                        f"({candidate!r}) is forbidden; use Inspector's own daemon/CLI"
                    )
    return violations


# 3. Every #available(iOS 27.1 must be inside #if canImport(UIKit, _version: 9127.0.85).
def check_ios_27_1_sdk_gate(root: Path) -> list[str]:
    violations: list[str] = []
    for path in swift_files(root):
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
        stack: list[str] = []
        for lineno, line in enumerate(code.splitlines(), start=1):
            directive = IF_DIRECTIVE_RE.match(line)
            if directive:
                kind, expr = directive.group(1), directive.group(2).strip()
                if kind == "if":
                    stack.append(expr)
                elif kind == "elseif":
                    if stack:
                        stack[-1] = expr
                    else:
                        stack.append(expr)
                elif kind == "else":
                    if stack:
                        stack[-1] = ""
                elif kind == "endif":
                    if stack:
                        stack.pop()
                continue
            if AVAILABLE_27_1_RE.search(line):
                if not any(CAN_IMPORT_27_1_RE.search(cond) for cond in stack):
                    violations.append(
                        f"{rel_path(root, path)}:{lineno}: '#available(iOS 27.1, *)' must be "
                        "enclosed by '#if canImport(UIKit, _version: 9127.0.85)'"
                    )
    return violations


# 4. UIBarButtonItem(customView:) vertical bar & menuRepresentation rule.
def check_custom_bar_button_items(root: Path) -> list[str]:
    violations: list[str] = []
    inspector_files = swift_files(root, ("Inspector",))
    sources: dict[Path, str] = {
        path: strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
        for path in inspector_files
    }

    helper_sets_axis = any(
        "func preferringVerticalBar" in text and AXIS_VERTICAL_RE.search(text)
        for text in sources.values()
    )
    any_custom_view = False
    any_menu_representation = any(MENU_REPRESENTATION_RE.search(text) for text in sources.values())
    any_axis_vertical = any(AXIS_VERTICAL_RE.search(text) for text in sources.values())

    for path, code in sources.items():
        matches = list(CUSTOM_VIEW_BAR_ITEM_RE.finditer(code))
        if not matches:
            continue
        any_custom_view = True
        has_axis_in_file = bool(AXIS_VERTICAL_RE.search(code)) or (
            helper_sets_axis and bool(PREFERRING_VERTICAL_RE.search(code))
        )
        has_menu_in_file = bool(MENU_REPRESENTATION_RE.search(code))

        if not has_axis_in_file:
            line = line_at(code, matches[0].start())
            violations.append(
                f"{rel_path(root, path)}:{line}: UIBarButtonItem(customView:) must configure "
                "'axisBehavior = .verticalPreferred' (directly or via '.preferringVerticalBar()')"
            )

        for match in matches:
            arg_name = match.group(1)
            # Non-interactive activity spinners have no action to mirror in menuRepresentation.
            is_spinner = bool(
                re.search(
                    rf"\b(?:let|var)\s+{re.escape(arg_name)}\b[^\n=]*=\s*UIActivityIndicatorView\b",
                    code,
                )
            )
            if not is_spinner and not has_menu_in_file:
                line = line_at(code, match.start())
                violations.append(
                    f"{rel_path(root, path)}:{line}: interactive UIBarButtonItem(customView: "
                    f"{arg_name}) must configure 'menuRepresentation'"
                )

    if any_custom_view and not any_axis_vertical:
        violations.append(
            "Inspector/: UIBarButtonItem(customView:) exists but 'axisBehavior = .verticalPreferred' "
            "is not configured anywhere in Inspector/"
        )
    if any_custom_view and not any_menu_representation:
        violations.append(
            "Inspector/: UIBarButtonItem(customView:) exists but 'menuRepresentation' "
            "is not configured anywhere in Inspector/"
        )
    return violations


# 5. No symmetric safe-area width subtraction in Inspector/.
def check_no_symmetric_safe_area_subtraction(root: Path) -> list[str]:
    violations: list[str] = []
    for path in swift_files(root, ("Inspector",)):
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
        for match in SYMMETRIC_SAFE_AREA_RE.finditer(code):
            line = line_at(code, match.start())
            violations.append(
                f"{rel_path(root, path)}:{line}: symmetric safe-area subtraction "
                "('width - ... safeAreaInsets * 2') breaks asymmetric bars; subtract left and right separately"
            )
    return violations


# 6. Inspector/main.swift must reset saved scene state before UIApplicationMain.
def check_main_scene_restoration_reset(root: Path) -> list[str]:
    main_swift = root / "Inspector" / "main.swift"
    if not main_swift.is_file():
        return ["Inspector/main.swift is missing"]
    code = strip_swift(main_swift.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
    app_main = UI_APP_MAIN_RE.search(code)
    reset_call = SCENE_RESET_RE.search(code)
    if app_main is None:
        return ["Inspector/main.swift: missing UIApplicationMain(...) call"]
    if reset_call is None:
        return [
            "Inspector/main.swift: must clear saved scene state "
            "(SceneRestorationReset.removeSavedState / clearSavedSceneState) before UIApplicationMain"
        ]
    if reset_call.start() >= app_main.start():
        return [
            f"Inspector/main.swift:{line_at(code, reset_call.start())}: scene restoration reset "
            f"must run before UIApplicationMain (line {line_at(code, app_main.start())})"
        ]
    return []


# 7. Target boundary isolation.
def check_target_boundaries(root: Path) -> list[str]:
    violations: list[str] = []
    for path in swift_files(root, ("Inspectord",)):
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
        for match in DAEMON_FORBIDDEN_IMPORTS_RE.finditer(code):
            line = line_at(code, match.start())
            violations.append(
                f"{rel_path(root, path)}:{line}: Inspectord must not import {match.group(1)}"
            )

    for path in swift_files(root, ("Inspector", "InspectorCLI")):
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
        for match in CLIENT_FORBIDDEN_IMPORT_RE.finditer(code):
            line = line_at(code, match.start())
            violations.append(
                f"{rel_path(root, path)}:{line}: userland target must not import Inspectord"
            )
        for match in DAEMON_PRIVATE_SYMBOLS_RE.finditer(code):
            line = line_at(code, match.start())
            violations.append(
                f"{rel_path(root, path)}:{line}: userland target must not reference private daemon "
                f"symbol '{match.group(1)}'"
            )
    return violations


# 8. Packaging invariants (DEBIAN hooks + LaunchDaemon plist).
def check_packaging_invariants(root: Path) -> list[str]:
    violations: list[str] = []
    debian_dir = root / "Packaging" / "DEBIAN"

    postinst = debian_dir / "postinst"
    if not postinst.is_file():
        violations.append("Packaging/DEBIAN/postinst is missing")
    else:
        body = strip_shell_comments(postinst.read_text(encoding="utf-8", errors="replace"))
        for lineno, line in enumerate(body.splitlines(), start=1):
            if MKDIR_P_RE.search(line):
                violations.append(
                    f"Packaging/DEBIAN/postinst:{lineno}: must not use 'mkdir -p' as root "
                    "(creates parent directories owned by root instead of mobile)"
                )
        if "/var/mobile/Documents/wiki.qaq.Inspector" not in body:
            violations.append(
                "Packaging/DEBIAN/postinst: must prepare '/var/mobile/Documents/wiki.qaq.Inspector'"
            )
        if not re.search(r"\bchown\b", body):
            violations.append("Packaging/DEBIAN/postinst: must hand created directories to mobile with 'chown'")
        if not re.search(r"(?:^|\s)-L(?:\s|$)", body):
            violations.append("Packaging/DEBIAN/postinst: must guard against symlinks with '-L'")

    for hook_name in ("postinst", "prerm", "postrm"):
        hook = debian_dir / hook_name
        if not hook.is_file():
            violations.append(f"Packaging/DEBIAN/{hook_name} is missing")
            continue
        body = strip_shell_comments(hook.read_text(encoding="utf-8", errors="replace"))
        for domain in ("system/", "user/501/", "gui/501/"):
            pattern = re.compile(rf"\bbootout\b[^\n]*{re.escape(domain)}")
            if not pattern.search(body):
                violations.append(
                    f"Packaging/DEBIAN/{hook_name}: must boot out '{domain}' domain"
                )

    plist_path = root / "Packaging" / "wiki.qaq.inspectord.plist"
    if not plist_path.is_file():
        violations.append("Packaging/wiki.qaq.inspectord.plist is missing")
    else:
        try:
            with plist_path.open("rb") as handle:
                plist = plistlib.load(handle)
        except Exception as error:
            violations.append(f"Packaging/wiki.qaq.inspectord.plist: failed to parse: {error}")
            return violations
        if not isinstance(plist, dict):
            violations.append("Packaging/wiki.qaq.inspectord.plist: root must be a dictionary")
            return violations

        if plist.get("UserName") != "root":
            violations.append(
                f"Packaging/wiki.qaq.inspectord.plist: UserName must be 'root', got {plist.get('UserName')!r}"
            )
        umask = plist.get("Umask")
        if isinstance(umask, bool) or umask != 63:
            violations.append(
                f"Packaging/wiki.qaq.inspectord.plist: Umask must be 63 (077), got {umask!r}"
            )
        env = plist.get("EnvironmentVariables")
        if not isinstance(env, dict) or env.get("DISABLE_TWEAKS") != "1":
            violations.append(
                "Packaging/wiki.qaq.inspectord.plist: EnvironmentVariables.DISABLE_TWEAKS must be '1'"
            )
        mach = plist.get("MachServices")
        if (
            not isinstance(mach, dict)
            or list(mach.keys()) != ["wiki.qaq.inspector.service"]
            or mach.get("wiki.qaq.inspector.service") is not True
        ):
            violations.append(
                "Packaging/wiki.qaq.inspectord.plist: MachServices must be "
                "{'wiki.qaq.inspector.service': True}"
            )
        for forbidden_key in ("RunAtLoad", "KeepAlive"):
            if forbidden_key in plist:
                violations.append(
                    f"Packaging/wiki.qaq.inspectord.plist: must not set '{forbidden_key}' "
                    "(daemon must launch on demand only)"
                )
    return violations


# 9. Release / Pages invariants.
def check_release_and_pages(root: Path) -> list[str]:
    violations: list[str] = []
    release_yml = root / ".github" / "workflows" / "release.yml"
    if not release_yml.is_file():
        violations.append(".github/workflows/release.yml is missing")
    else:
        text = release_yml.read_text(encoding="utf-8", errors="replace")
        if not re.search(r'^name:\s*(?:"Release"|\'Release\'|Release)\s*(?:#.*)?$', text, re.MULTILINE):
            violations.append(
                ".github/workflows/release.yml: must declare 'name: Release' to match pages.yml workflow_run"
            )

    for rel in ("Documents/Site/index.html", "Documents/Site/icon.png"):
        target = root / rel
        if not target.is_file() or target.stat().st_size == 0:
            violations.append(f"{rel} must exist and be non-empty")
    return violations


# 10. Localization catalog integrity.
def check_localization_catalog(root: Path) -> list[str]:
    violations: list[str] = []
    catalog_path = root / "Inspector" / "Resources" / "Localizable.xcstrings"
    if not catalog_path.is_file():
        return ["Inspector/Resources/Localizable.xcstrings is missing"]

    try:
        catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, OSError) as error:
        return [f"Inspector/Resources/Localizable.xcstrings: failed to parse: {error}"]

    strings = catalog.get("strings")
    if not isinstance(strings, dict):
        return ["Inspector/Resources/Localizable.xcstrings: missing top-level 'strings' object"]

    bad_state = [
        (key, entry.get("extractionState") if isinstance(entry, dict) else None)
        for key, entry in strings.items()
        if not isinstance(entry, dict) or entry.get("extractionState") != "manual"
    ]
    for key, state in bad_state[:20]:
        violations.append(
            f"Inspector/Resources/Localizable.xcstrings: key {key!r} has extractionState={state!r} "
            "(every key must be 'manual')"
        )
    if len(bad_state) > 20:
        violations.append(
            f"Inspector/Resources/Localizable.xcstrings: ... and {len(bad_state) - 20} more keys "
            "without extractionState='manual'"
        )

    for path in swift_files(root, ("Inspector",)):
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=False)
        for match in STRING_LOCALIZED_RE.finditer(code):
            key = decode_swift_literal(match.group(1))
            if key is None:
                continue  # interpolated literal; catalog keys use format specifiers
            if key not in strings:
                line = line_at(code, match.start())
                violations.append(
                    f"{rel_path(root, path)}:{line}: String(localized: {key!r}) is missing from "
                    "Inspector/Resources/Localizable.xcstrings"
                )
    return violations


# 11. Every non-private function, static member, and enum case in Shared/ must be exercised in DataLayerHarness.
def check_shared_harness_coverage(root: Path) -> list[str]:
    violations: list[str] = []
    harness_path = root / "Tests" / "DataLayerHarness.swift"
    if not harness_path.is_file():
        return ["Tests/DataLayerHarness.swift is missing"]

    harness_code = strip_swift(
        harness_path.read_text(encoding="utf-8", errors="replace"),
        blank_strings=True,
    )

    for path in swift_files(root, ("Shared",)):
        code = strip_swift(
            path.read_text(encoding="utf-8", errors="replace"),
            blank_strings=True,
        )
        rel = rel_path(root, path)

        # Non-private functions in Shared/ must be called in DataLayerHarness.
        seen_funcs: set[str] = set()
        for match in SHARED_FUNC_RE.finditer(code):
            mods = match.group("mods") or ""
            if re.search(r"\b(?:private|fileprivate)\b", mods):
                continue
            name = match.group("name")
            params = match.group("params") or ""
            if (name == "encode" and "Encoder" in params) or (
                name == "hash" and "Hasher" in params
            ):
                continue
            if name in seen_funcs:
                continue
            seen_funcs.add(name)
            if not re.search(rf"\b{re.escape(name)}\s*(?:<[^>]*>)?\s*\(", harness_code):
                line = line_at(code, match.start("name"))
                violations.append(
                    f"{rel}:{line}: non-private function '{name}' in Shared/ is not exercised in "
                    "Tests/DataLayerHarness.swift"
                )

        # Non-private static let/var members in Shared/ must be referenced in DataLayerHarness.
        for match in SHARED_STATIC_BINDING_RE.finditer(code):
            mods = match.group("mods") or ""
            if re.search(r"\b(?:private|fileprivate)\b", mods):
                continue
            rest = match.group("rest")
            line = line_at(code, match.start("rest"))
            for item in split_top_level(rest, ","):
                ident_match = re.match(r"^\s*([A-Za-z_]\w*)\b", item)
                if not ident_match:
                    continue
                ident = ident_match.group(1)
                if not re.search(rf"\.{re.escape(ident)}\b", harness_code):
                    violations.append(
                        f"{rel}:{line}: static member '{ident}' in Shared/ is not referenced in "
                        "Tests/DataLayerHarness.swift"
                    )

        # Non-private enum cases in Shared/ (excluding CodingKeys) must be exercised in DataLayerHarness.
        for match, body_start, body_end in extract_braced_blocks(code, SHARED_ENUM_RE):
            mods = match.group("mods") or ""
            enum_name = match.group("name")
            if enum_name == "CodingKeys" or re.search(r"\b(?:private|fileprivate)\b", mods):
                continue
            body = code[body_start:body_end]
            for stmt_offset, stmt in top_level_statements(body):
                case_match = re.match(r"^(?:indirect\s+)?case\s+(.+)$", stmt)
                if not case_match:
                    continue
                line = line_at(code, body_start + stmt_offset)
                for item in split_top_level(case_match.group(1), ","):
                    ident_match = re.match(r"^\s*([A-Za-z_]\w*)\b", item)
                    if not ident_match:
                        continue
                    case_name = ident_match.group(1)
                    if not re.search(rf"\.{re.escape(case_name)}\b", harness_code):
                        violations.append(
                            f"{rel}:{line}: enum case '{enum_name}.{case_name}' in Shared/ is not "
                            "exercised in Tests/DataLayerHarness.swift"
                        )
    return violations


def _extract_encodable_fields(body_code: str, body_no_comments: str) -> set[str]:
    """Extract JSON key names emitted by an Encodable/Codable Swift struct."""
    coding_keys_blocks = extract_braced_blocks(body_code, CODING_KEYS_ENUM_RE)
    if coding_keys_blocks:
        fields: set[str] = set()
        for _, ks, ke in coding_keys_blocks:
            for _, stmt in top_level_statements(body_no_comments[ks:ke]):
                case_match = re.match(r"^case\s+(.+)$", stmt)
                if not case_match:
                    continue
                for item in split_top_level(case_match.group(1), ","):
                    override = re.match(
                        r'^\s*([A-Za-z_]\w*)\s*=\s*"((?:[^"\\\n]|\\.)*)"', item
                    )
                    if override:
                        decoded = decode_swift_literal(override.group(2))
                        fields.add(decoded if decoded is not None else override.group(2))
                        continue
                    ident = re.match(r"^\s*([A-Za-z_]\w*)\b", item)
                    if ident:
                        fields.add(ident.group(1))
        return fields

    fields = set()
    for _, stmt in top_level_statements(body_code):
        if "{" in stmt:
            continue  # skip computed properties, nested types, functions, initializers
        prop_match = re.match(
            r"^(?:(?:@\w+(?:\([^)]*\))?|\b(?:public|internal|private|fileprivate|weak|unowned)\b)\s+)*"
            r"(let|var)\s+(.+)$",
            stmt,
        )
        if not prop_match:
            continue
        for item in split_top_level(prop_match.group(2), ","):
            ident = re.match(r"^\s*([A-Za-z_]\w*)\b", item)
            if ident:
                fields.add(ident.group(1))
    return fields


# 12. CLI JSON output contracts (full collectors for raw ProcessRecord; projected schema for `list --json`).
def check_cli_json_contracts(root: Path) -> list[str]:
    violations: list[str] = []
    cli_files = swift_files(root, ("InspectorCLI",))
    if not cli_files:
        return []

    encodable_field_sets: list[tuple[str, set[str]]] = []
    for path in cli_files + swift_files(root, ("Shared",)):
        raw = path.read_text(encoding="utf-8", errors="replace")
        no_comments = strip_swift(raw, blank_strings=False)
        code_only = strip_swift(raw, blank_strings=True)
        for match, bs, be in extract_braced_blocks(code_only, ENCODABLE_STRUCT_RE):
            fields = _extract_encodable_fields(code_only[bs:be], no_comments[bs:be])
            if fields:
                encodable_field_sets.append((match.group("name"), fields))

    for path in cli_files:
        raw = path.read_text(encoding="utf-8", errors="replace")
        no_comments = strip_swift(raw, blank_strings=False)
        code_only = strip_swift(raw, blank_strings=True)
        rel = rel_path(root, path)

        for match, bs, be in extract_braced_blocks(code_only, CLI_COMMAND_RE):
            cmd_name = match.group("name")
            cmd_line = line_at(code_only, match.start())
            body_code = code_only[bs:be]
            body_no_comments = no_comments[bs:be]

            if cmd_name == "InspectProcess":
                if re.search(r"\b(?:printJSON\s*\(|JSONEncoder\b)", body_code):
                    if not re.search(r"\bcollectors\s*:\s*\.all\b", body_code):
                        violations.append(
                            f"{rel}:{cmd_line}: InspectProcess emits raw ProcessRecord JSON and "
                            "must request 'collectors: .all'"
                        )
            elif cmd_name == "ListProcesses":
                has_json_path = bool(
                    re.search(r"\b(?:printJSON\s*\(|JSONEncoder\b)", body_code)
                    or re.search(
                        r"@(?:Flag|Option)\b[^\n]*\bjson\b",
                        body_no_comments,
                        re.IGNORECASE,
                    )
                )
                if not has_json_path:
                    continue

                for var_match in re.finditer(
                    r"\blet\s+([A-Za-z_]\w*)\s*=[^\n]*\.processes\b", body_code
                ):
                    var_name = var_match.group(1)
                    if re.search(
                        rf"\b(?:printJSON|encode)\s*\(\s*{re.escape(var_name)}\s*\)",
                        body_code,
                    ):
                        violations.append(
                            f"{rel}:{cmd_line}: ListProcesses must not pass raw ProcessRecord "
                            f"array '{var_name}' directly to JSON output; project a dedicated "
                            f"Encodable summary record with fields {LIST_JSON_REQUIRED_FIELDS}"
                        )

                required = set(LIST_JSON_REQUIRED_FIELDS)
                inline_dict_keys = {
                    lit.group(1)
                    for lit in re.finditer(r'"([A-Za-z_]\w*)"\s*:', body_no_comments)
                }
                candidates = [fields for _, fields in encodable_field_sets]
                if inline_dict_keys:
                    candidates.append(inline_dict_keys)

                if not any(required.issubset(fields) for fields in candidates):
                    best = max(
                        candidates,
                        key=lambda fields: len(required & fields),
                        default=set(),
                    )
                    missing = [k for k in LIST_JSON_REQUIRED_FIELDS if k not in best]
                    violations.append(
                        f"{rel}:{cmd_line}: ListProcesses JSON output must project an Encodable "
                        f"summary record containing fields {LIST_JSON_REQUIRED_FIELDS}; "
                        f"missing {missing}"
                    )
            elif cmd_name != "ProcessDetails":
                if re.search(r"\bprintJSON\s*\([^\n]*\bfindProcess\s*\(", body_code):
                    if not re.search(r"\bcollectors\s*:\s*\.all\b", body_code):
                        violations.append(
                            f"{rel}:{cmd_line}: {cmd_name} emits raw ProcessRecord JSON and "
                            "must request 'collectors: .all'"
                        )
    return violations


# 13. Centralize iOS 27.1 vertical-bar opt-in in InspectorMenu.swift (recurring ablation defect).
def check_single_axis_behavior_owner(root: Path) -> list[str]:
    violations: list[str] = []
    for path in swift_files(root, ("Inspector",)):
        if path.name == "InspectorMenu.swift":
            continue
        code = strip_swift(path.read_text(encoding="utf-8", errors="replace"), blank_strings=True)
        for match in AXIS_VERTICAL_RE.finditer(code):
            line = line_at(code, match.start())
            violations.append(
                f"{rel_path(root, path)}:{line}: inline 'axisBehavior = .verticalPreferred' duplicates "
                "InspectorMenu.swift; reuse '.preferringVerticalBar()' instead"
            )
    return violations


CHECKS = (
    ("hardcoded-prefix", check_no_hardcoded_var_jb),
    ("external-tools", check_no_external_tool_spawns),
    ("ios-27.1-gate", check_ios_27_1_sdk_gate),
    ("custom-bar-item", check_custom_bar_button_items),
    ("safe-area-layout", check_no_symmetric_safe_area_subtraction),
    ("scene-reset", check_main_scene_restoration_reset),
    ("target-boundary", check_target_boundaries),
    ("packaging", check_packaging_invariants),
    ("release-pages", check_release_and_pages),
    ("localization", check_localization_catalog),
    ("shared-harness-coverage", check_shared_harness_coverage),
    ("cli-json-schema", check_cli_json_contracts),
    ("single-axis-owner", check_single_axis_behavior_owner),
)


def main(argv: list[str]) -> int:
    if len(argv) > 2:
        print("usage: check-repo-invariants.py [repo_root]", file=sys.stderr)
        return 66
    root = Path(argv[1]).resolve() if len(argv) == 2 else Path(__file__).resolve().parent.parent
    if not root.is_dir():
        print(f"error: repository root does not exist: {root}", file=sys.stderr)
        return 66

    all_violations: list[tuple[str, str]] = []
    for name, fn in CHECKS:
        for message in fn(root):
            all_violations.append((name, message))

    if all_violations:
        print(
            f"error: {len(all_violations)} repository invariant violation(s) found:",
            file=sys.stderr,
        )
        for name, message in all_violations:
            print(f"    [{name}] {message}", file=sys.stderr)
        return 65

    print(f"ok: all {len(CHECKS)} repository invariant checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
