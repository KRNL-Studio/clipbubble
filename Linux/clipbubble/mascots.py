"""Tile artwork shared with the shell. Keep existing custom art and MCP names."""
import json
import os
import re
import shutil
from pathlib import Path

from .store import DIR, sha

FOLDER = DIR / "mascots"
SETTINGS = DIR / "settings.json"
FRAMES = DIR / "cache" / "mascot"
MARK = Path(__file__).with_name("mark.svg")
BUILTINS = [{"id": "krnl", "name": "ClipBubble", "kind": "mark"}]


class MascotError(Exception):
    pass


def hex_rgb(s):
    t = (s or "").strip().lstrip("#")
    if not re.fullmatch(r"[0-9a-fA-F]{6}", t):
        return None
    v = int(t, 16)
    return ((v >> 16) & 255) / 255, ((v >> 8) & 255) / 255, (v & 255) / 255


def custom():
    out = []
    for p in sorted(FOLDER.glob("*.json")) if FOLDER.exists() else []:
        try:
            out.append(json.loads(p.read_text()))
        except (OSError, ValueError):
            pass
    return sorted(out, key=lambda m: m.get("name", "").lower())


def all_():
    return BUILTINS + custom()


def settings():
    try:
        values = json.loads(SETTINGS.read_text())
        return values if isinstance(values, dict) else {}
    except (OSError, ValueError):
        return {}


def active_id():
    mid = settings().get("mascot", "krnl")
    return mid if mid == "krnl" or any(m.get("id") == mid for m in custom()) else "krnl"


def active():
    mid = active_id()
    return next((m for m in all_() if m["id"] == mid), BUILTINS[0])


def set_active(mid):
    DIR.mkdir(parents=True, exist_ok=True)
    values = settings()
    values["mascot"] = mid
    tmp = SETTINGS.with_suffix(f".{os.getpid()}.tmp")
    tmp.write_text(json.dumps(values))
    tmp.replace(SETTINGS)


def path_of(f):
    return f if f.startswith("/") else str(FOLDER / f)


def add(name, kind, color=None, states=None):
    """Saves a custom mascot. For images each state is a file path or inline SVG; files are copied in."""
    states = states or {}
    if kind not in ("blob", "emoji", "image"):
        raise MascotError("kind must be blob, emoji or image")
    if kind == "blob" and not hex_rgb(color):
        raise MascotError("blob needs color as a hex like #FF6AD5")
    if kind != "blob" and not (states.get("idle") or "").strip():
        raise MascotError(f"{kind} needs an idle value")
    FOLDER.mkdir(parents=True, exist_ok=True)
    base = re.sub(r"-+", "-", "".join(c if c.isalnum() else "-" for c in name.lower())).strip("-") or "mascot"
    taken = {m["id"] for m in all_()}
    mid, n = base, 2
    while mid in taken:
        mid, n = f"{base}-{n}", n + 1
    m = {"id": mid, "name": name, "kind": kind}
    if kind == "blob":
        m["color"] = color
    copied = []
    try:
        for state in ("idle", "hover", "active"):
            value = (states.get(state) or "").strip()
            if not value:
                continue
            if kind == "image":
                if value.startswith("<svg") or value.startswith("<?xml"):
                    f = f"{mid}-{state}.svg"
                    (FOLDER / f).write_text(value)
                else:
                    src = Path(os.path.expanduser(value))
                    f = f"{mid}-{state}{src.suffix.lower()}"
                    try:
                        shutil.copyfile(src, FOLDER / f)
                    except OSError:
                        raise MascotError(f"couldn't read the {state} image at {src}")
                copied.append(FOLDER / f)
                value = f
            m[state] = value
        (FOLDER / f"{mid}.json").write_text(json.dumps(m, indent=1, sort_keys=True))
    except Exception:
        for p in copied:
            p.unlink(missing_ok=True)
        raise
    return m


def remove(mid):
    m = next((m for m in custom() if m["id"] == mid), None)
    if not m:
        return False
    was_active = active_id() == mid
    files = {mid + ".json"}
    if m.get("kind") == "image":
        files |= {m[k] for k in ("idle", "hover", "active") if m.get(k) and not m[k].startswith("/")}
    for f in files:
        (FOLDER / os.path.basename(f)).unlink(missing_ok=True)
    if was_active:
        set_active("krnl")
    return True


def frames(m=None):
    """File paths or text for the shell. It falls back to idle for static artwork."""
    m = m or active()
    kind = m.get("kind")
    if kind == "image":
        idle = m.get("idle")
        out = {k: path_of(m[k]) for k in ("idle", "hover", "active") if m.get(k)}
        return out if idle else {}
    if kind == "emoji":
        return {mood: "text:" + (m.get(mood) or (m.get("hover") if mood == "active" else None) or m.get("idle") or "C")
                for mood in ("idle", "hover", "active")}
    if kind == "blob" and (rgb := hex_rgb(m.get("color"))):
        # Custom colors tint the paper. Keep the wire visible on very dark tints.
        color = "#" + m["color"].strip().lstrip("#").upper()
        r, g, b = (c / 12.92 if c <= 0.04045 else ((c + 0.055) / 1.055) ** 2.4 for c in rgb)
        ink = "#FFFFFF" if 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.2 else "#161411"
        svg = MARK.read_text().replace("#161411", ink).replace("#FF5010", color)
        FRAMES.mkdir(parents=True, exist_ok=True)
        path = FRAMES / f"{sha(svg)[:16]}.svg"
        if not path.exists():
            tmp = path.with_suffix(f".{os.getpid()}.tmp")
            tmp.write_text(svg)
            tmp.replace(path)
        return {"idle": str(path)}
    return {"idle": str(MARK)}
