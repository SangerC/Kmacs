#!/usr/bin/env python3
"""Minimal terminal viewer for a live Phase 2 Kmacs session."""

import argparse
import json
import os
import re
import select
import signal
import socket
import sys
import termios
import unicodedata
import tty


def scheme_string(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


# s7 writes a string back with its OWN escaping, which is neither JSON nor a
# Python literal: bytes 0x00-0x1f and 0x7f-0x9f come back as `\xNN;`, byte 0x0a
# comes back as a real newline, and every other byte is raw. `ast.literal_eval`
# read `\x9f;` as codepoint U+009F followed by a semicolon, and a raw byte
# above 0x7f made the frame invalid UTF-8 before that -- so the viewer died
# with a UnicodeDecodeError on any file containing Cyrillic, Hebrew, an arrow,
# most emoji, or a CJK character whose encoding happens to carry a byte in
# 0x80-0x9f. `一` and `→` both do.
#
# The reply is BYTES, so it is decoded as bytes and only turned into text once
# the escaping is gone.
SCHEME_ESCAPE = re.compile(rb"\\x([0-9a-fA-F]+);|\\(.)", re.S)
SCHEME_SIMPLE = {b"n": b"\n", b"t": b"\t", b"r": b"\r", b"b": b"\x08",
                 b"f": b"\x0c", b"\\": b"\\", b'"': b'"'}


def scheme_bytes(raw):
    """The bytes of a scheme string the session wrote back."""
    if len(raw) < 2 or not raw.startswith(b'"') or not raw.endswith(b'"'):
        raise ValueError(f"not a scheme string: {raw[:60]!r}")

    def replace(match):
        if match.group(1) is not None:
            return bytes([int(match.group(1), 16) & 0xFF])
        return SCHEME_SIMPLE.get(match.group(2), match.group(2))

    return SCHEME_ESCAPE.sub(replace, raw[1:-1])


def scheme_json(raw):
    """A JSON model the session returned as a scheme string.

    Decoded with `replace` rather than strictly: a buffer holding bytes that
    are not UTF-8 -- an image opened by mistake -- must render as something
    rather than take the viewer down with it.
    """
    return json.loads(scheme_bytes(raw).decode("utf-8", "replace"))


class Session:
    def __init__(self, path, name):
        self.socket = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.socket.connect(path)
        assert self.request("HELLO", name) == b"#t"

    def read_exact(self, count):
        output = bytearray()
        while len(output) < count:
            chunk = self.socket.recv(count - len(output))
            if not chunk:
                raise RuntimeError("session closed")
            output.extend(chunk)
        return bytes(output)

    def request(self, kind, text):
        payload = text.encode()
        self.socket.sendall(f"{kind} {len(payload)}\n".encode() + payload)
        while True:
            response, result = self.read_frame()
            if response == "EVENT":
                continue
            if response != "OK":
                raise RuntimeError(result.decode("utf-8", "replace"))
            return result

    def read_frame(self):
        header = bytearray()
        while not header.endswith(b"\n"):
            header.extend(self.read_exact(1))
        response, length = header[:-1].decode().split(" ", 1)
        return response, self.read_exact(int(length))

    def watch_versions(self):
        return self.request("WATCH", "version")

    def evaluate(self, expression):
        return self.request("EVAL", expression)

    def close(self):
        self.socket.close()


# A frame costs what it carries: the editor escapes the slice and serialises a
# syntax-highlight span for every token in it, so asking for more than can be
# shown is paid for on every keystroke and then thrown away. On a 458 KB C
# buffer a 32 KiB radius cost 28ms a frame for ~5800 spans, against 3ms for
# 4 KiB. Ask for a few screens either side of the cursor instead -- enough that
# scrolling and wrapping have context, without paying for a thousand lines of
# it. The viewer is the only side that knows how large it is.
MINIMUM_RADIUS = 4096
MAXIMUM_RADIUS = 32768


def render_radius(size=None):
    columns, lines = size or terminal_size()
    return max(MINIMUM_RADIUS, min(MAXIMUM_RADIUS, columns * lines * 4))


def state(session):
    radius = render_radius()
    model = scheme_json(session.evaluate(f"(render-view-window {radius})"))
    # the faces travel behind a serial, so the table costs a round trip when it
    # changes and nothing on the frames in between
    THEME.refresh(session, model.get("faceSerial"))
    # only a split client pays for the second round trip
    if model.get("windowCount", 1) > 1:
        model["_windows"] = scheme_json(
            session.evaluate(f"(render-windows {radius})"))
    return model


def content_state(model):
    """Return fields relevant to a watched buffer/view, excluding roster churn."""
    return {key: value for key, value in model.items() if key != "activity"}


def send_key(session, key):
    session.evaluate(f"(handle-key {scheme_string(key)})")


def send_mouse(session, event, offset, window=None):
    """Report a resolved pointer event; the editor decides what it means."""
    if window is not None:
        session.evaluate(f"(activate-window {window})")
    session.evaluate(f"(handle-mouse {scheme_string(event)} {offset})")


# What a terminal sends for the keys that are not characters. Both the CSI
# (\x1b[) and SS3 (\x1bO) forms appear in the wild for arrows and Home/End,
# depending on whether the terminal is in application cursor mode.
CSI_KEYS = {
    "A": "up", "B": "down", "C": "right", "D": "left",
    "H": "home", "F": "end",
    "1~": "home", "4~": "end", "3~": "delete",
    "5~": "pageup", "6~": "pagedown",
    "7~": "home", "8~": "end",
}
CONTROL_KEYS = {"\r": "ret", "\n": "ret", "\t": "tab",
                "\x7f": "backspace", "\x08": "backspace"}


def decode_keys(pending):
    """Split a byte string into key names, keeping any incomplete tail.

    Returns (keys, remainder). A key press can arrive split across reads -- an
    escape sequence is several bytes and a multibyte character is up to four --
    so anything that might still be growing is handed back rather than decoded
    into nonsense. Escape alone is only reported once nothing follows it, which
    is why the caller passes a flush at idle.
    """
    keys = []
    index = 0
    while index < len(pending):
        byte = pending[index:index + 1]
        if byte == b"\x1b":
            rest = pending[index + 1:]
            if not rest:
                break                       # might be the start of a sequence
            if rest[:1] in (b"[", b"O"):
                # parameters and intermediates, then one final byte
                cursor = 1
                while cursor < len(rest) and rest[cursor:cursor + 1] in b"0123456789;?<>":
                    cursor += 1
                if cursor >= len(rest):
                    break                   # sequence still arriving
                body = rest[1:cursor + 1].decode("ascii", "replace")
                # a mouse report is a tuple, not a key name; the caller tells
                # them apart by type rather than by parsing again
                pointer = mouse_event(body) if body.startswith("<") else None
                name = (CSI_KEYS.get(body)
                        or CSI_KEYS.get(body.lstrip("0123456789;?")))
                if pointer:
                    keys.append(pointer)
                elif name:
                    keys.append(name)
                # an unrecognised sequence is dropped rather than typed
                index += 1 + cursor + 1
                continue
            keys.append("escape")           # escape then an ordinary key
            index += 1
            continue
        if byte in (b"\r", b"\n", b"\t", b"\x7f", b"\x08"):
            keys.append(CONTROL_KEYS[byte.decode("latin-1")])
            index += 1
            continue
        length = utf8_length(pending[index])
        if index + length > len(pending):
            break                           # character still arriving
        keys.append(pending[index:index + length].decode("utf-8", "replace"))
        index += length
    return keys, pending[index:]


# SGR mouse reporting (\x1b[<b;col;rowM). Requested rather than the older
# fixed-width encoding because that one cannot express a column past 223, which
# any ordinary terminal exceeds.
MOUSE_ON = "\x1b[?1002h\x1b[?1006h"     # button events, including drag
MOUSE_OFF = "\x1b[?1006l\x1b[?1002l"
MOUSE_PATTERN = re.compile(r"<(\d+);(\d+);(\d+)([Mm])")


def mouse_event(body):
    """Name the event in an SGR mouse report, or None to ignore it."""
    match = MOUSE_PATTERN.fullmatch(body)
    if not match:
        return None
    button, column, row, final = match.groups()
    button = int(button)
    if button & 64:                     # wheel
        return ("wheel-down" if button & 1 else "wheel-up",
                int(column) - 1, int(row) - 1)
    if final == "m":
        return ("release", int(column) - 1, int(row) - 1)
    if button & 32:                     # motion with a button held
        return ("drag", int(column) - 1, int(row) - 1)
    if button & 3 == 0:                 # left button only
        return ("press", int(column) - 1, int(row) - 1)
    return None


def fold_skip(folds, index):
    """Where a fold starting at this newline resumes, or None.

    A fold is (start, end) where `start` is the last byte still painted, so it
    is the newline ending the visible line. Jumping the walk to `end` is all
    that folding costs the cell arithmetic: the row still advances by one,
    because the hidden lines occupy no rows.
    """
    for start, end in folds:
        if start == index and end > index:
            return end
    return None


def walk_line(encoded, start, stop, width, wrap):
    """Where each character of one logical line lands, as (offset, sub, column).

    THE shared walk. Everything that maps between a byte and a cell goes
    through it, because the two directions disagreeing is the whole class of
    bug this replaced: a caret one cell off, a click resolving to the wrong
    character, a wrapped row counted twice.

    It mirrors `expand_tabs` followed by `wrap_styled` exactly, and the two
    subtleties are both there. A tab's width is measured from the LINE, not
    from the wrapped row, because expansion happens before wrapping does -- and
    for the same reason the spaces it becomes CAN be split by a wrap, while a
    wide character never is. A final position is yielded so an offset at the
    end of a line has a cell.
    """
    index = start
    line_column = row_column = sub = 0
    while index < stop:
        size = utf8_length(encoded[index])
        character = visible(encoded[index:index + size].decode(errors="replace"))
        yield index, sub, row_column
        if character == "\t":
            for _ in range(TAB_WIDTH - (line_column % TAB_WIDTH)):
                if wrap and width > 0 and row_column + 1 > width:
                    sub += 1
                    row_column = 0
                row_column += 1
                line_column += 1
        else:
            cells = cell_width(character) if character else 0
            if wrap and width > 0 and cells and row_column + cells > width:
                sub += 1
                row_column = 0
            row_column += cells
            line_column += cells
        index += size
    yield stop, sub, row_column


def line_bounds(encoded, start, folds):
    """Where the line beginning at `start` ends, and where the next one begins.

    A fold is (start, end) with `start` the newline ending the visible line, so
    the next line resumes at `end` -- the rows the fold hides simply never
    happen, which is why folding costs the cell arithmetic nothing else.
    """
    newline = encoded.find(b"\n", start)
    if newline < 0:
        return len(encoded), len(encoded)
    resume = fold_skip(folds, newline)
    return newline, (newline + 1 if resume is None else resume)


def offset_at_cell(text, target_row, target_column, width, wrap, folds=()):
    """Byte offset of a screen cell within a rendered slice.

    The inverse of `walk_line`, and it uses the same walk rather than a second
    copy of the rules. Only the viewer knows the wrap width and the gutter, so
    only the viewer can do this. Clicking past the end of a line lands at the
    line's end.
    """
    encoded = text.encode()
    start = 0
    row = 0
    while True:
        stop, next_start = line_bounds(encoded, start, folds)
        last_sub = 0
        for offset, sub, column in walk_line(encoded, start, stop, width, wrap):
            last_sub = sub
            if row + sub > target_row:
                return offset
            if row + sub == target_row and column >= target_column:
                return offset
        # Past the end of the row that was clicked: the line's END, which is
        # not the next line's start -- clicking in the blank beyond `alpha`
        # must put the caret after the `a`, not on the `b` below it.
        if row + last_sub >= target_row or stop >= len(encoded):
            return stop
        row += last_sub + 1
        start = next_start


def resolve_cell(frame, row, column):
    """Which window a screen cell is in, and the buffer offset under it."""
    for window in frame:
        top = window["y"] + window["header"]
        if not (top <= row < window["y"] + window["height"]):
            continue
        if not (window["x"] <= column < window["x"] + window["width"]):
            continue
        visual = window["top"] + (row - top)
        inside = column - window["x"] - window["gutter"]
        offset = offset_at_cell(window["text"], visual, max(0, inside),
                                window["content"], window["wrap"],
                                window.get("folds", ()))
        return window["window"], window["start"] + offset
    return None


def utf8_length(lead):
    if lead < 0x80:
        return 1
    if lead >= 0xF0:
        return 4
    if lead >= 0xE0:
        return 3
    if lead >= 0xC0:
        return 2
    return 1                                # stray continuation byte


# --- faces ------------------------------------------------------------------
# What a face looks like is the editor's to decide (scm/faces.scm); all that is
# left here is turning an attribute set into SGR. The vocabulary is deliberately
# not terminal-shaped -- "magenta", 244, "#7a3fbe", bold/dim/italic/underline/
# reverse -- so that a viewer which is not a terminal can map the same theme to
# whatever it draws with.

RESET = "\x1b[0m"

COLOUR_CODES = {"black": 0, "red": 1, "green": 2, "yellow": 3,
                "blue": 4, "magenta": 5, "cyan": 6, "white": 7}


def colour_codes(colour, base):
    """SGR parameters for one colour, with `base` 30 for text or 40 for ground."""
    if isinstance(colour, bool) or colour is None:
        return []
    if isinstance(colour, int):                     # 256-colour palette index
        return [str(base + 8), "5", str(colour)]
    if colour == "default":
        return [str(base + 9)]
    if colour.startswith("#") and len(colour) == 7:
        return [str(base + 8), "2",
                str(int(colour[1:3], 16)), str(int(colour[3:5], 16)),
                str(int(colour[5:7], 16))]
    if colour.startswith("bright-"):
        code = COLOUR_CODES.get(colour[7:])
        return [] if code is None else [str(base + 60 + code)]
    code = COLOUR_CODES.get(colour)
    return [] if code is None else [str(base + code)]


FLAG_CODES = (("bold", "1"), ("dim", "2"), ("italic", "3"),
              ("underline", "4"), ("reverse", "7"))


def sgr(attributes):
    codes = [code for flag, code in FLAG_CODES if attributes.get(flag)]
    codes += colour_codes(attributes.get("fg"), 30)
    codes += colour_codes(attributes.get("bg"), 40)
    return f"\x1b[{';'.join(codes)}m" if codes else ""


# The same table scm/faces.scm starts from, kept here so the viewer paints
# something sensible before it has asked -- and so a viewer newer than the image
# it connects to still has a look for a face that image never heard of.
DEFAULT_FACES = {
    "keyword": {"fg": "magenta"}, "type": {"fg": "cyan"},
    "string": {"fg": "green"}, "value": {"fg": "yellow"},
    "comment": {"dim": True}, "meta": {"fg": "blue"},
    "function": {"fg": "blue", "bold": True},
    # faces for decorations rather than syntax: things the editor wants to
    # point at, which a grammar has no word for
    "match": {"fg": "black", "bg": "yellow"},
    "warning": {"fg": "yellow", "bold": True},
    "error": {"fg": "red", "bold": True}, "hint": {"underline": True},
    "selection": {"reverse": True}, "caret": {"reverse": True},
    "proposal": {"fg": "cyan", "dim": True},
    "conflict": {"fg": "red", "dim": True},
    "inlay": {"fg": "magenta", "dim": True}, "fold": {"dim": True},
    "line-number": {"dim": True}, "gutter-added": {"fg": "green"},
    "gutter-modified": {"fg": "yellow"}, "gutter-deleted": {"fg": "red"},
    "window-active": {"reverse": True}, "window-inactive": {"dim": True},
    "status": {"reverse": True}, "status-approvals": {"fg": "yellow"},
    "diagnostic-error": {"fg": "red"}, "diagnostic-warning": {"fg": "yellow"},
    "diagnostic-info": {"fg": "cyan"},
    "completion-selected": {"reverse": True}, "completion-item": {"dim": True},
    "picker-selected": {"reverse": True}, "picker-query": {"bold": True},
    "picker-count": {"dim": True}, "prompt-label": {"bold": True},
    "which-key": {"dim": True}}


class Theme:
    """The face table, re-fetched only when the editor says it moved.

    A frame is sent on every keystroke and the faces change once a session, so
    they travel on their own round trip behind `faceSerial` -- the same
    arrangement as `recenterSerial` and the window list.
    """

    def __init__(self):
        self.serial = None
        self.styles = {name: sgr(attributes)
                       for name, attributes in DEFAULT_FACES.items()}

    def style(self, name):
        """The SGR prefix for a face; empty for one nobody has an opinion about.

        An unknown face paints plainly rather than raising: a plugin may emit a
        face this viewer has never heard of, and unstyled text is the readable
        failure.
        """
        return self.styles.get(name, "")

    def refresh(self, session, serial):
        if serial is None or serial == self.serial:
            return
        table = scheme_json(session.evaluate("(render-faces)"))
        styles = dict(DEFAULT_FACES)
        styles.update(table["faces"])
        self.styles = {name: sgr(attributes) for name, attributes in styles.items()}
        self.serial = table["serial"]


THEME = Theme()


def style(name):
    return THEME.style(name)


# --- control bytes ------------------------------------------------------------
# A file is DATA. The viewer painted the bytes it was handed straight at the
# terminal, so a file containing an escape sequence was a file that could drive
# it: \x1b]0;...\x07 rewrote the window title, \x1b]8;; drew a clickable link
# to wherever it liked, \x1b[2J cleared the screen, and a bare \r overprinted a
# line so what you read was not what was there. None of that needs a hostile
# file to matter -- grep output, a compile buffer, a tmux capture, an agent's
# message and an LSP diagnostic all arrive through the same channel.
#
# Each control byte becomes ONE codepoint from Unicode's Control Pictures
# block, and the single-cell part is not cosmetic: every geometry function here
# -- wrapping, clipping, and the cell-to-offset mapping a mouse click uses --
# counts one column per character, so a two-character substitution like ^G
# would have moved the caret away from the byte under it.
#
# Tab and newline are left alone. Newline is the row separator; tab is the one
# control byte that occurs in ordinary source, and rendering every indent as a
# glyph would make a Makefile unreadable. Tab is also the one this file already
# measures wrongly -- see the note on visible_length.
CONTROL_PICTURES = {byte: chr(0x2400 + byte) for byte in range(32)}
CONTROL_PICTURES[0x7F] = "\u2421"
del CONTROL_PICTURES[0x0A], CONTROL_PICTURES[0x09]

CONTROL_PATTERN = re.compile(r"[\x00-\x08\x0b-\x1f\x7f]")
CONTROL_PATTERN_LINES = re.compile(r"[\x00-\x09\x0b-\x1f\x7f]")


def visible(text, keep_newlines=True):
    """Text with every control byte replaced by a one-cell visible glyph."""
    pattern = CONTROL_PATTERN if keep_newlines else CONTROL_PATTERN_LINES
    if not pattern.search(text):
        return text
    return pattern.sub(
        lambda match: CONTROL_PICTURES.get(ord(match.group()), "\u2426"), text)


def label(text):
    """A single-line label: controls AND newlines become visible glyphs.

    A buffer name, a diagnostic message or a picker entry is painted inside a
    row, so a newline in one would break the row apart and shift everything
    below it -- which is the same injection as an escape sequence, one layer up.
    """
    return visible(str(text), keep_newlines=False).replace("\n", "\u240a")


def styled_source(encoded, start, end, ranges, highlights=()):
    boundaries = {start, end}
    for left, right in ranges:
        if left < end and right > start:
            boundaries.update((max(start, left), min(end, right)))
    for highlight in highlights:
        left, right = highlight["start"], highlight["end"]
        if left < end and right > start:
            boundaries.update((max(start, left), min(end, right)))
    points = sorted(boundaries)
    pieces = []
    for left, right in zip(points, points[1:]):
        piece = visible(encoded[left:right].decode(errors="replace"))
        selected = any(a <= left and right <= b for a, b in ranges)
        # The NARROWEST span covering this piece wins. Sorted order would give
        # the widest, which is exactly backwards: a TODO inside a comment, or a
        # search match inside a string, is the more specific thing to say and
        # is the reason the decoration was asked for at all.
        covering = [item for item in highlights
                    if item["start"] <= left and right <= item["end"]]
        highlight = (min(covering, key=lambda item: item["end"] - item["start"])
                     if covering else None)
        painted = style("selection") if selected else (
            style(highlight["face"]) if highlight else "")
        if painted:
            pieces.append(painted + piece.replace("\n", RESET + "\n" + painted)
                          + RESET)
        else:
            pieces.append(piece)
    return "".join(pieces)


def styled_rows(model):
    encoded = model["text"].encode()
    ranges = sorted((min(a, b), max(a, b)) for a, b in model["selections"] if a != b)
    overlays = sorted(model.get("proposals", []),
                      key=lambda item: (item["start"], item["end"], item["name"]))
    overlays += [{"start": item["offset"], "end": item["offset"],
                  "text": item["label"], "name": "", "conflict": False,
                  "inlay": True} for item in model.get("inlayHints", [])]
    overlays.sort(key=lambda item: (item["start"], item["end"], item["name"]))
    highlights = sorted(model.get("highlights", []),
                        key=lambda item: (item["start"], item["end"], item["face"]))
    pieces = []
    cursor = 0
    for overlay in overlays:
        start, end = overlay["start"], overlay["end"]
        if not (0 <= start <= end <= len(encoded)) or start < cursor:
            continue
        pieces.append(styled_source(encoded, cursor, start, ranges, highlights))
        painted = style("inlay" if overlay.get("inlay") else
                        "conflict" if overlay.get("conflict") else "proposal")
        pieces.append(painted + visible(overlay["text"]).replace(
            "\n", RESET + "\n" + painted) + RESET)
        cursor = end
    pieces.append(styled_source(encoded, cursor, len(encoded), ranges, highlights))
    # Per ROW, because a tab stop is counted from the start of the line and the
    # pieces above were cut at highlight boundaries, which are not line starts.
    return [expand_tabs(row) for row in "".join(pieces).split("\n")]


# how many picker rows to paint; a fuzzy list can be thousands of entries
PICKER_ROWS = 12


# Terminal size when there is no tty (headless runs); a real viewer overrides
# this from the terminal itself.
FALLBACK_SIZE = (80, 24)

ANSI = re.compile(r"\x1b\[[0-9;]*m")


def terminal_size():
    """The terminal's size, or a usable default.

    A terminal whose window size was never set reports 0x0 rather than raising
    -- a fresh pty does exactly this -- and a zero size is worse than no size:
    the body gets clipped to a single row and every cell below it resolves to
    nothing. A degenerate answer is therefore treated as no answer.
    """
    try:
        size = os.get_terminal_size()
        if size.columns > 0 and size.lines > 0:
            return size.columns, size.lines
    except OSError:
        pass
    return FALLBACK_SIZE


# --- how wide a character is --------------------------------------------------
# Every geometry function here used to count ONE COLUMN PER CHARACTER, and
# three kinds of text make that wrong: a CJK ideograph occupies two cells, a
# combining mark occupies none, and a tab occupies however many it takes to
# reach the next tab stop. Wrapping, clipping, the split-window grid and the
# cell the mouse resolves to were all off by the difference, so a line with any
# of them put the caret somewhere other than under the byte it named.
#
# One rule, in one place, used by all of them: `advance` says which column you
# are in after painting a character. Anything that disagrees with it disagrees
# with everything else.

TAB_WIDTH = 8

_WIDTH_CACHE = {}


def cell_width(character):
    """Cells one character occupies: 0 for a combining mark, 2 for wide."""
    code = ord(character)
    if code < 0x7F:                         # the overwhelming majority
        return 1
    cached = _WIDTH_CACHE.get(character)
    if cached is None:
        category = unicodedata.category(character)
        if category in ("Mn", "Me", "Cf") or unicodedata.combining(character):
            cached = 0
        elif unicodedata.east_asian_width(character) in ("W", "F"):
            cached = 2
        else:
            cached = 1
        _WIDTH_CACHE[character] = cached
    return cached


def advance(column, character):
    """The column the caret is in after painting `character` at `column`."""
    if character == "\t":
        return column + TAB_WIDTH - (column % TAB_WIDTH)
    return column + cell_width(character)


def expand_tabs(text):
    """Tabs to spaces, so the terminal's own tab stops never get a say.

    They must not: a tab is expanded against the terminal's ABSOLUTE columns,
    while a window in a split starts at an arbitrary x, so the same row painted
    at x=0 and at x=20 would land its text in different places. Expanding here
    makes a row mean the same thing wherever it is put. Escapes are stepped
    over without counting, since they occupy no columns.
    """
    if "\t" not in text:
        return text
    out, column, index = [], 0, 0
    while index < len(text):
        match = ANSI.match(text, index)
        if match:
            out.append(match.group())
            index = match.end()
            continue
        character = text[index]
        if character == "\t":
            filled = TAB_WIDTH - (column % TAB_WIDTH)
            out.append(" " * filled)
            column += filled
        else:
            out.append(character)
            column = advance(column, character)
        index += 1
    return "".join(out)


def visible_length(text):
    """Width on screen: styling sequences occupy no columns."""
    stripped = ANSI.sub("", text)
    # Fast path only where every character is one cell. A tab is excluded even
    # though it is ASCII: expansion happens before anything measures, but a
    # fast path that quietly disagrees with `advance` is what this whole
    # function exists to stop.
    if stripped.isascii() and "\t" not in stripped:
        return len(stripped)
    column = 0
    for character in stripped:
        column = advance(column, character)
    return column


def clip_pad(text, width):
    """Trim to `width` visible columns and pad out, keeping styles intact.

    Truncating a styled string naively can cut through an escape sequence or
    leave a colour switched on, so escapes are copied without being counted and
    a reset is appended. A character that would straddle the edge is dropped
    rather than half-drawn, and the cell it would have used is padded -- half a
    wide character is a cell the terminal fills with whatever it likes.
    """
    out = []
    shown = 0
    index = 0
    while index < len(text):
        match = ANSI.match(text, index)
        if match:
            out.append(match.group())
            index = match.end()
            continue
        after = advance(shown, text[index])
        if after > width:
            break
        out.append(text[index])
        shown = after
        index += 1
    out.append("\x1b[0m")
    if shown < width:
        out.append(" " * (width - shown))
    return "".join(out)


def clip_row(text, width):
    """Trim to `width` visible columns, leaving a row that already fits alone.

    Unlike clip_pad this does not pad: each row is written after an erase-line,
    so trailing blanks would be wasted output, and leaving short rows untouched
    keeps the damage diff comparing like with like.
    """
    return text if visible_length(text) <= width else clip_pad(text, width)


def wrap_styled(text, width):
    """Break a styled row into segments of at most `width` visible columns.

    Styling has to survive the break: escapes are copied without being counted,
    and whatever style is still open at a break is reopened at the start of the
    next segment, so a selection or a syntax colour spanning a wrap does not
    stop halfway across the screen. A character that will not fit in what is
    left starts the next segment instead of straddling the edge.
    """
    if width <= 0 or visible_length(text) <= width:
        return [text]
    segments, current, shown, open_style = [], [], 0, ""
    index = 0
    while index < len(text):
        match = ANSI.match(text, index)
        if match:
            code = match.group()
            open_style = "" if code == RESET else open_style + code
            current.append(code)
            index = match.end()
            continue
        after = advance(shown, text[index])
        if after > width:
            segments.append("".join(current) + RESET)
            current = [open_style] if open_style else []
            shown = 0
            after = advance(0, text[index])
        current.append(text[index])
        shown = after
        index += 1
    segments.append("".join(current))
    return segments


# How many rows to keep between the cursor and the edge of the viewport, so
# that moving down a line shows what is coming rather than pinning the cursor
# to the last row.
SCROLL_MARGIN = 2


def row_starts(text):
    """Byte offset of each row's first byte, within the rendered slice."""
    starts = [0]
    for index, byte in enumerate(text.encode()):
        if byte == 0x0A:
            starts.append(index + 1)
    return starts


# What replaces a folded subtree on its heading's row. Dim, and a single
# character, because it has to fit on a line that is already as long as its
# author made it.
FOLD_GLYPH = "…"


def fold_marker():
    return style("fold") + FOLD_GLYPH + RESET


def fold_layout(starts, folds):
    """Which logical lines a fold hides, and which carry the marker.

    Folding is applied at LINE granularity — the row list is filtered, the text
    is not spliced. That keeps every byte offset the viewer works with (wrap,
    the caret, a mouse click) meaning what it meant before, which byte-level
    elision would not: it would need a coordinate mapping threaded through all
    of them. An outline fold is whole lines anyway.
    """
    hidden, marked = set(), set()
    for start, end in folds:
        if end <= start:
            continue
        head = 0
        for index, line_start in enumerate(starts):
            if line_start <= start:
                head = index
            else:
                break
        marked.add(head)
        for index, line_start in enumerate(starts):
            if start < line_start < end:
                hidden.add(index)
    # a fold nested inside another one has no row to mark
    return hidden, marked - hidden


def gutter_marks(model):
    """The model's gutter marks as {absolute line: kind}."""
    return {line: kind for line, kind in model.get("gutter") or []}


def cursor_offset(model):
    """The byte the editor centred its slice on, local to that slice.

    The editor slices around the FIRST range's start, so the viewer keeps that
    same byte on screen; anything else and the two could disagree about what
    the user is looking at.
    """
    selections = model.get("selections") or [[0, 0]]
    return selections[0][0]


def cursor_cell(text, offset, width=0, wrap=False):
    """Logical line, wrap sub-row and column of a byte offset within a slice.

    Columns are counted in CELLS through the same `advance` the painting side
    uses -- a caret placed by counting characters lands in the wrong place on
    any line holding a tab, a CJK ideograph or a combining mark.

    The sub-row is WALKED rather than divided out of the column. Dividing
    assumes every wrapped row holds exactly `width` cells, and one does not
    when a wide character would have straddled the edge and started the next
    row instead: from that point on, every caret on the line was a cell out.
    """
    encoded = text.encode()
    offset = max(0, min(offset, len(encoded)))
    row = encoded[:offset].count(b"\n")
    line_start = encoded.rfind(b"\n", 0, offset) + 1
    line_stop = encoded.find(b"\n", line_start)
    if line_stop < 0:
        line_stop = len(encoded)
    sub = column = 0
    for at, sub, column in walk_line(encoded, line_start, line_stop, width, wrap):
        if at >= offset:
            break
    return row, sub, column


class Viewports:
    """Remembered scroll position per window.

    Recentring on every keystroke would make the screen lurch whenever the
    cursor moves, so a viewport holds still until the cursor comes within
    SCROLL_MARGIN of an edge. The remembered position is the ABSOLUTE byte
    offset of the top line rather than a row index, because the slice the
    editor sends is cursor-centred and therefore slides underneath us — a row
    index would mean something different on the next frame.
    """

    def __init__(self):
        self.tops = {}
        # where the caret belongs on screen, filled in while rows are built
        self.cursor = None
        # last recentre serial acted on, per window
        self.recentered = {}
        # geometry of the frame just painted, so a click can be resolved
        self.frame = []

    def recenter_requested(self, key, serial):
        """True once per new serial from the editor.

        Where a window has scrolled to is the viewer's state, but which key
        means "recentre" is editor policy, so the editor bumps a serial and the
        viewer acts on each one exactly once.
        """
        if serial is None or self.recentered.get(key) == serial:
            return False
        self.recentered[key] = serial
        return True

    def logical_top(self, key, starts, text_start, fallback):
        """Which logical line the remembered position names, and how far in.

        The position is remembered as an ABSOLUTE byte offset plus a wrap
        sub-row, never a row index: the slice the editor sends is cursor-centred
        and slides underneath us, so a row index would mean something different
        on the next frame.
        """
        remembered = self.tops.get(key)
        if remembered is None or remembered[0] < starts[0] + text_start:
            return fallback, 0
        offset, sub = remembered
        line = 0
        for index, start in enumerate(starts):
            if start + text_start > offset:
                break
            line = index
        return line, sub

    def clip(self, key, rows, text, text_start, cursor, height, width,
             recenter=False, wrap=True, first_line=None, folds=(), marks=None):
        """Lay a slice out into at most `height` screen rows.

        Returns the painted rows, the gutter width, and where the caret goes
        within them. Wrapping means a logical line can occupy several screen
        rows, so scrolling is decided in VISUAL rows while what is remembered
        stays anchored to the buffer.
        """
        if recenter:
            self.tops.pop(key, None)
        starts = row_starts(text)
        hidden, marked = fold_layout(starts, folds)
        line = max(0, min(len(rows) - 1, cursor_cell(text, cursor)[0]))

        # The gutter has to be sized before wrapping, because it is what the
        # text has to fit beside -- so it is sized to the largest number that
        # could appear: a screenful on from wherever the viewport starts.
        # The mark column is one cell and is only paid for when something asked
        # for it, so a buffer with no marks keeps every column it had.
        marks = marks or {}
        numbers = 0
        if first_line is not None:
            previous, _sub = self.logical_top(key, starts, text_start, line)
            numbers = len(str(first_line + previous + height))
        gutter = (numbers + 1 if (numbers or marks) else 0) + (1 if marks else 0)
        content = max(1, width - gutter)

        # screen rows, each remembering the logical line it came from. Line
        # numbers stay ABSOLUTE across a fold because the index travels with
        # the row: what a fold removes is rows, never the count.
        visual, first_of = [], {}
        for index, row in enumerate(rows):
            if index in hidden:
                continue
            first_of[index] = len(visual)
            if index in marked:
                row = row + fold_marker()
            pieces = wrap_styled(row, content) if wrap else [clip_row(row, content)]
            visual.extend((index, piece) for piece in pieces)
        if not visual:                      # everything folded away
            visual = [(0, "")]
            first_of = {0: 0}

        # A cursor inside a fold has no row of its own; it belongs on the
        # heading that swallowed it, which is the nearest line still painted.
        def visible_line(index):
            while index > 0 and index not in first_of:
                index -= 1
            return index if index in first_of else min(first_of)

        line = visible_line(line)
        _line, sub, column = cursor_cell(text, cursor, content, wrap)
        here = min(first_of[line] + sub, len(visual) - 1)
        # A line that exactly fills the row leaves the caret one past the last
        # cell, which is where a terminal would clamp it anyway.
        caret = min(column, content - 1)

        if height >= len(visual):
            top = 0
        else:
            start_line, start_sub = self.logical_top(key, starts, text_start,
                                                     line - height // 2)
            top = min(first_of.get(visible_line(max(0, start_line)), 0) + start_sub,
                      len(visual) - 1)
            # A cursor that has landed more than a screenful away did not walk
            # there, it jumped -- to a search hit, a definition, a mark -- so
            # recentre rather than scrolling it just far enough to be visible
            # at the very bottom, where there is no context after it.
            if not (top - height <= here < top + 2 * height):
                top = here - height // 2
            margin = min(SCROLL_MARGIN, max(0, (height - 1) // 2))
            top = min(top, here - margin)
            top = max(top, here - height + 1 + margin)
            top = max(0, min(top, len(visual) - height))

        shown = visual[top:top + height]
        top_line = shown[0][0] if shown else 0
        self.tops[key] = (starts[top_line] + text_start, top - first_of[top_line])
        painted = [piece for _line, piece in shown]
        if first_line is not None or marks:
            painted = gutter_rows(shown, first_line or 0, numbers, marks)
        return painted, gutter, max(0, here - top), caret, top, content


VIEWPORTS = Viewports()


# What a changed line looks like beside the text. A bar rather than +/-/~
# because the colour already says which, and a bar reads as a margin instead
# of as content someone typed.
GUTTER_GLYPHS = {"added": "\u2502", "modified": "\u2502", "deleted": "\u2581"}


def gutter_mark(kind):
    glyph = GUTTER_GLYPHS.get(kind)
    return " " if glyph is None else style(f"gutter-{kind}") + glyph + RESET


def gutter_rows(shown, first_line, width, marks):
    """Prefix each screen row with its mark column and absolute line number.

    Only the row a logical line STARTS on is numbered or marked; the rows it
    wrapped onto are blank in the gutter, which is what makes a wrapped line
    read as one line rather than several.
    """
    rows, previous = [], None
    for line, piece in shown:
        first = line != previous
        numbered = str(first_line + line + 1) if (first and width) else ""
        mark = gutter_mark(marks.get(first_line + line)) if first else " "
        number = (style("line-number") + f"{numbered:>{width}}" + RESET) if width else ""
        rows.append(f"{mark if marks else ''}{number} {piece}"
                    if (marks or width) else piece)
        previous = line
    return rows


def window_cells(window, columns, rows):
    """Map a window's fractional rectangle onto character cells."""
    x = int(round(window.get("x", 0) * columns))
    y = int(round(window.get("y", 0) * rows))
    width = max(1, int(round(window.get("width", 1) * columns)))
    height = max(2, int(round(window.get("height", 1) * rows)))
    width = min(width, columns - x)
    height = min(height, rows - y)
    return x, y, width, height


def split_rows(model, windows, size=None, viewports=None):
    """Composite the windows into a grid.

    Each window paints through the same styling path as a single view, so
    selections and syntax behave identically inside a split. Only the client's
    own status line is global; window headers carry the per-window state.
    """
    viewports = VIEWPORTS if viewports is None else viewports
    viewports.frame = []
    columns, lines = size or terminal_size()
    body_rows = max(2, lines - 1)          # last line is the client status
    grid = [[] for _ in range(body_rows)]
    for index, window in enumerate(windows["windows"]):
        x, y, width, height = window_cells(window, columns, body_rows)
        active = index == windows["active"]
        marker = " [+]" if window.get("modified") else ""
        # the basename, because a window header is narrow: two windows on files
        # in the same directory would otherwise show identical clipped paths
        header = (f"{label(os.path.basename(window['buffer']))}{marker}"
                  f" v{window['version']}")
        header_style = style("window-active" if active else "window-inactive")
        painted = [header_style + clip_pad(header, width) + RESET]
        body = styled_rows({"text": window["text"],
                            "selections": window.get("selections", []),
                            "highlights": window.get("highlights", []),
                            "proposals": [], "inlayHints": []})
        # each window scrolls on its own, so two views of one file can sit at
        # different places in it
        key = (index, window["buffer"])
        body, gutter, caret_row, caret_column, top, content = viewports.clip(
            key, body, window["text"], window.get("textStart", 0),
            cursor_offset(window), max(1, height - 1), width,
            viewports.recenter_requested(key, windows.get("recenterSerial")),
            windows.get("wrap", True),
            window.get("textLine", 0) if windows.get("lineNumbers") else None,
            window.get("folds", []), gutter_marks(window))
        viewports.frame.append(
            {"window": index, "x": x, "y": y, "width": width, "height": height,
             "header": 1, "gutter": gutter, "top": top, "content": content,
             "text": window["text"], "start": window.get("textStart", 0),
             "wrap": windows.get("wrap", True),
             "folds": window.get("folds", [])})
        painted += body
        if active:
            viewports.cursor = (y + 1 + caret_row,
                                x + min(gutter + caret_column, width - 1))
        for offset in range(height):
            row = y + offset
            if row >= body_rows:
                break
            piece = painted[offset] if offset < len(painted) else ""
            grid[row].append((x, clip_pad(piece, width)))
    rows = []
    for cells in grid:
        cells.sort(key=lambda cell: cell[0])
        line = ""
        for x, piece in cells:
            if visible_length(line) < x:
                line += " " * (x - visible_length(line))
            line += piece
        rows.append(line)
    status = (f"[{label(model['mode'])}] {label(model['client'])}"
              f" ({label(model['profile'])})"
              f"  {len(windows['windows'])} windows")
    rows.append(style("status") + status + RESET)
    return rows


def screen_rows(model, windows=None, size=None, viewports=None):
    if windows and len(windows.get("windows", [])) > 1:
        return split_rows(model, windows, size, viewports)
    viewports = VIEWPORTS if viewports is None else viewports
    marker = " [+]" if model.get("modified") else ""
    diagnostics = model.get("diagnostics", [])
    status = (f"[{label(model['mode'])}] {label(model['buffer'])}{marker}"
              f" v{model['version']} "
              f"{label(model['client'])} ({label(model['profile'])})")
    if diagnostics:
        status += f"  ⚠ {len(diagnostics)}"
    # An approval waiting behind a dismissed prompt is the thing an editor must
    # not lose track of, so it is a standing mark on the status line rather than
    # a message that scrolls away. space P answers whatever is in the queue.
    approvals = model.get("approvals", 0)
    if approvals:
        status += (f"  {style('status-approvals')}⧗ {approvals} waiting"
                   f"{RESET}{style('status')}")
    # Everything below the buffer is built first, because it is what the body
    # has to fit around: a file longer than the terminal must not push the
    # status line, the diagnostics or an open prompt off the bottom.
    trailer = []
    # each diagnostic gets its own line below the status, colored by severity
    severity_face = {1: "diagnostic-error", 2: "diagnostic-warning"}
    for diagnostic in diagnostics:
        painted = style(severity_face.get(diagnostic["severity"], "diagnostic-info"))
        trailer.append(f"{painted}{diagnostic['line'] + 1}:{diagnostic['character'] + 1} "
                       f"{label(diagnostic['message'])}{RESET}")
    completion = model.get("completion")
    if completion:
        for index, item in enumerate(completion["items"]):
            marker = "> " if index == completion["index"] else "  "
            painted = style("completion-selected" if index == completion["index"]
                            else "completion-item")
            trailer.append(f"{painted}{marker}{label(item)}{RESET}")
    # which-key: the bindings of the prefix you are stuck in, in as many columns
    # as fit. Keys only, not documentation -- a leader has twenty bindings and
    # the screen has room for the keys; `space ?` is still there for the prose.
    hints = model.get("hints") or []
    if hints:
        labelled = [f"{label(key)} {label(command)}" for key, command in hints]
        widest = max(len(item) for item in labelled) + 2
        columns_available = max(1, (size or terminal_size())[0] // widest)
        for index in range(0, len(labelled), columns_available):
            row = labelled[index:index + columns_available]
            trailer.append(style("which-key")
                           + "".join(item.ljust(widest) for item in row).rstrip()
                           + RESET)
    # the picker is a menu with an optional fuzzy query line; without painting
    # it the terminal user cannot see what a picker is offering at all
    picker = model.get("picker")
    if picker:
        query = picker.get("query", "")
        trailer.append(f"{style('picker-query')}>{RESET} {label(query)}"
                       f"{style('caret')} {RESET}"
                       f"  {style('picker-count')}({len(picker['items'])}){RESET}")
        for index, item in enumerate(picker["items"][:PICKER_ROWS]):
            marker = "> " if index == picker["index"] else "  "
            painted = style("picker-selected") if index == picker["index"] else ""
            trailer.append(f"{painted}{marker}{label(item)}{RESET}")
    # the prompt is an input line with a visible caret, painted last so it sits
    # closest to where the user is typing
    prompt = model.get("prompt")
    if prompt:
        trailer.append(f"{style('prompt-label')}{label(prompt['label'])}:{RESET} "
                       f"{label(prompt['text'])}{style('caret')} {RESET}")
    columns, lines = size or terminal_size()
    budget = max(1, lines - 1 - len(trailer))
    key = (0, model["buffer"])
    body, gutter, caret_row, caret_column, top, content = viewports.clip(
        key, styled_rows(model), model["text"], model.get("textStart", 0),
        cursor_offset(model), budget, columns,
        viewports.recenter_requested(key, model.get("recenterSerial")),
        model.get("wrap", True),
        model.get("textLine", 0) if model.get("lineNumbers") else None,
        model.get("folds", []), gutter_marks(model))
    viewports.frame = [
        {"window": 0, "x": 0, "y": 0, "width": columns, "height": len(body),
         "header": 0, "gutter": gutter, "top": top, "content": content,
         "text": model["text"], "start": model.get("textStart", 0),
         "wrap": model.get("wrap", True), "folds": model.get("folds", [])}]
    viewports.cursor = (caret_row, gutter + caret_column)
    return body + [style("status") + status + RESET] + trailer


def paint_rows(rows, old_rows=None, cursor=None):
    """Write only the rows that changed, then put the caret on the selection.

    The caret move goes last so it survives the repaint; without it the
    terminal leaves the caret wherever the final row ended, which in raw mode
    is simply the wrong place to be looking.
    """
    output = ["\x1b[2J"] if old_rows is None else []
    old_rows = old_rows or []
    for index in range(max(len(rows), len(old_rows))):
        row = rows[index] if index < len(rows) else ""
        old_row = old_rows[index] if index < len(old_rows) else None
        if row != old_row:
            output.append(f"\x1b[{index + 1};1H\x1b[2K{row}")
    if cursor is not None:
        output.append(f"\x1b[{cursor[0] + 1};{cursor[1] + 1}H")
    sys.stdout.write("".join(output))
    sys.stdout.flush()


def paint(model, previous=None):
    """Paint a frame, diffing against `previous`.

    A viewport remembers where it scrolled to, so recomputing the previous
    frame here would read state that has since moved on; `interactive` keeps
    the rows it actually painted instead. This form stays for callers that
    have only the two models. The old frame is rebuilt FIRST, while the
    remembered scroll position still belongs to it, and the new frame second so
    that the state left behind is the one now on screen.
    """
    old_rows = (screen_rows(previous, previous.get("_windows"))
                if previous is not None else None)
    rows = screen_rows(model, model.get("_windows"))
    paint_rows(rows, old_rows, VIEWPORTS.cursor)


# How long to wait for the rest of an escape sequence before deciding the user
# pressed Escape on its own. Long enough for a key's bytes to arrive together,
# short enough that Escape does not feel sticky.
ESCAPE_TIMEOUT = 0.05


def interactive(session):
    descriptor = sys.stdin.fileno()
    previous = termios.tcgetattr(descriptor)
    pending = b""
    resized = []
    signal.signal(signal.SIGWINCH, lambda *_ignored: resized.append(True))
    try:
        tty.setraw(descriptor)
        sys.stdout.write(MOUSE_ON)
        sys.stdout.flush()
        session.watch_versions()
        model = state(session)
        rows = screen_rows(model, model.get("_windows"))
        paint_rows(rows, None, VIEWPORTS.cursor)
        while True:
            # a partial escape sequence is the only thing worth waiting on
            timeout = ESCAPE_TIMEOUT if pending else None
            try:
                readable, _, _ = select.select(
                    [descriptor, session.socket], [], [], timeout)
            except InterruptedError:
                readable = []               # a resize interrupted the wait
            if resized:
                resized.clear()
                # the frame is sized from the terminal, so a resize needs a
                # full repaint rather than a diff against the old geometry
                model = state(session)
                rows = screen_rows(model, model.get("_windows"))
                paint_rows(rows, None, VIEWPORTS.cursor)
                continue
            if session.socket in readable:
                response, _version = session.read_frame()
                if response == "EVENT":
                    model = state(session)
                    rows, previous_rows = (
                        screen_rows(model, model.get("_windows")), rows)
                    paint_rows(rows, previous_rows, VIEWPORTS.cursor)
                continue
            if descriptor in readable:
                data = os.read(descriptor, 64)
                if not data:
                    break
                pending += data
                keys, pending = decode_keys(pending)
            elif pending:
                # nothing more came: whatever is held is complete after all
                keys, pending = decode_keys(pending + b"\0")
                keys = [key for key in keys if key != "\0"]
            else:
                continue
            if not keys:
                continue
            if "\x03" in keys:
                return
            for key in keys:
                if isinstance(key, tuple):
                    event, column, row = key
                    resolved = resolve_cell(VIEWPORTS.frame, row, column)
                    if resolved is None:
                        continue        # the status line, or outside any window
                    window, offset = resolved
                    # only a click changes window; a drag must not jump away
                    send_mouse(session, event, offset,
                               window if event == "press" and window else None)
                else:
                    send_key(session, key)
            model = state(session)
            rows, previous_rows = screen_rows(model, model.get("_windows")), rows
            paint_rows(rows, previous_rows, VIEWPORTS.cursor)
    finally:
        termios.tcsetattr(descriptor, termios.TCSADRAIN, previous)
        # mouse reporting must be switched off, or the shell inherits a
        # terminal that emits escape sequences whenever the pointer moves
        sys.stdout.write(MOUSE_OFF + "\x1b[0m\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("socket")
    parser.add_argument("--client", default=f"view-{os.getpid()}")
    parser.add_argument("--keys-json", help="headless JSON key array")
    parser.add_argument("--watch-once", action="store_true",
                        help="announce readiness, print state after one external edit")
    arguments = parser.parse_args()
    session = Session(arguments.socket, arguments.client)
    try:
        if arguments.watch_once:
            session.watch_versions()
            model = state(session)
            print("READY", flush=True)
            while True:
                response, _version = session.read_frame()
                if response == "EVENT":
                    next_model = state(session)
                    if content_state(next_model) != content_state(model):
                        print(json.dumps(next_model, ensure_ascii=False))
                        break
                    model = next_model
        elif arguments.keys_json is not None:
            for key in json.loads(arguments.keys_json):
                send_key(session, key)
            print(json.dumps(state(session), ensure_ascii=False))
        else:
            interactive(session)
    finally:
        session.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
