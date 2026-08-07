#!/bin/sh
set -eu

# Keep the suite hermetic: never load a developer's real user init file.
export KMACS_INIT=""

cd "$(dirname "$0")"
test_tmp=$(mktemp -d)
socket_path=$test_tmp/session.sock
capability_map=$test_tmp/capabilities
server_log=$test_tmp/server.log
server_pid=
watcher_pid=

cleanup() {
    if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    if [ -n "$watcher_pid" ] && kill -0 "$watcher_pid" 2>/dev/null; then
        kill "$watcher_pid" 2>/dev/null || true
        wait "$watcher_pid" 2>/dev/null || true
    fi
    for path in "$socket_path" "$capability_map" "$server_log" \
                "$test_tmp/editor.json" "$test_tmp/observer.json" \
                "$test_tmp/watcher.out" "$test_tmp/ghost-watcher.out" \
                "$test_tmp/split.json" "$test_tmp/typed.txt" \
                "$test_tmp/wide.json" "$test_tmp/wide.txt" \
                "$test_tmp/binary.json" "$test_tmp/binary.dat"; do
        [ ! -e "$path" ] || rm "$path"
    done
    rmdir "$test_tmp" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

printf '%s\n' 'viewer editor' 'observer readonly' 'watcher readonly' \
    'ghost-watcher readonly' 'external editor' 'stop editor' \
    'session-editor editor' 'splitter editor' 'typist editor' \
    'wide editor' 'binary editor' \
    >"$capability_map"
bin/kmacs-core --server kmacs.scm '' "$socket_path" "$capability_map" \
    >"$server_log" 2>&1 &
server_pid=$!
attempt=0
while [ ! -S "$socket_path" ] && [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
test -S "$socket_path"

./kmacs-view.py --client viewer --keys-json '["i","H","i","escape"]' \
    "$socket_path" >"$test_tmp/editor.json"
./kmacs-view.py --client observer --keys-json '[]' \
    "$socket_path" >"$test_tmp/observer.json"

python3 - "$test_tmp/editor.json" "$test_tmp/observer.json" <<'PY'
import json
import sys

editor = json.load(open(sys.argv[1]))
observer = json.load(open(sys.argv[2]))
assert editor["text"] == "Hi", editor
assert editor["mode"] == "normal", editor
assert editor["version"] == 2, editor
assert editor["selections"] == [[2, 2]], editor
assert editor["client"] == "viewer", editor
assert editor["profile"] == "editor", editor
assert observer["text"] == "Hi", observer
assert observer["version"] == 2, observer
assert observer["client"] == "observer", observer
assert observer["profile"] == "readonly", observer
# Both profiles get the face serial and can fetch the table behind it: a
# CONFINED client still has to be able to paint, and the viewer would have
# raised on `(render-faces)` above if the grant were missing.
assert editor["faceSerial"] == 0, editor
assert observer["faceSerial"] == 0, observer
assert "faces" not in editor, "the face table must not ride on every frame"
PY

./kmacs-view.py --client watcher --watch-once "$socket_path" \
    >"$test_tmp/watcher.out" &
watcher_pid=$!
attempt=0
while ! grep -q '^READY$' "$test_tmp/watcher.out" 2>/dev/null && \
      [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
grep -q '^READY$' "$test_tmp/watcher.out"
./kmacs-client.py --client external "$socket_path" \
    '(begin (set-selections (list (list 2 2))) (insert-text "!") (core-buffer-text))' \
    >/dev/null
wait "$watcher_pid"
watcher_pid=

python3 - "$test_tmp/watcher.out" <<'PY'
import json
import sys

lines = open(sys.argv[1]).read().splitlines()
assert lines[0] == "READY"
state = json.loads(lines[1])
assert state["text"] == "Hi!"
assert state["version"] == 3
assert state["client"] == "watcher"
assert state["profile"] == "readonly"
PY

./kmacs-view.py --client ghost-watcher --watch-once "$socket_path" \
    >"$test_tmp/ghost-watcher.out" &
watcher_pid=$!
attempt=0
while ! grep -q '^READY$' "$test_tmp/ghost-watcher.out" 2>/dev/null && \
      [ "$attempt" -lt 100 ]; do
    sleep 0.01
    attempt=$((attempt + 1))
done
grep -q '^READY$' "$test_tmp/ghost-watcher.out"
./kmacs-client.py --client observer "$socket_path" \
    '(propose-edits "greeting" "observer" (list (list 0 2 "HELLO")))' \
    >/dev/null
wait "$watcher_pid"
watcher_pid=

python3 - "$test_tmp/ghost-watcher.out" <<'PY'
import json
import sys

lines = open(sys.argv[1]).read().splitlines()
assert lines[0] == "READY"
state = json.loads(lines[1])
assert state["text"] == "Hi!"
assert state["version"] == 3
assert state["proposals"] == [{
    "name": "greeting", "author": "observer", "start": 0, "end": 2,
    "text": "HELLO", "conflict": False,
}]
PY

python3 - ./kmacs-view.py <<'PY'
import contextlib
import importlib.util
import io
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[1])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)
base = {"text": "one\ntwo\nthree", "selections": [], "proposals": [], "mode": "normal",
        "buffer": "*scratch*", "modified": False, "version": 1,
        "client": "viewer", "profile": "editor"}
changed = dict(base, text="one\nTWO\nthree", version=2)
output = io.StringIO()
with contextlib.redirect_stdout(output):
    viewer.paint(changed, base)
damage = output.getvalue()
# A frame ends by putting the caret on the selection, which here is offset 0.
# That trailing move is not part of the repaint, so it is split off before the
# damage assertions below.
assert damage.endswith("\x1b[1;1H"), damage
damage = damage[:-len("\x1b[1;1H")]
assert "\x1b[2J" not in damage
assert "\x1b[2;1H" in damage and "TWO" in damage
assert "\x1b[1;1H" not in damage and "\x1b[3;1H" not in damage
assert "\x1b[4;1H" in damage

ghost = dict(base, proposals=[{"name": "p", "author": "agent", "start": 4,
                              "end": 7, "text": "TWO", "conflict": False}])
rows = viewer.styled_rows(ghost)
assert rows[1] == "\x1b[2;36mTWO\x1b[0m"
assert ghost["text"] == base["text"]

conflict = dict(base, proposals=[{"name": "p", "author": "agent", "start": 4,
                                 "end": 4, "text": "MINE", "conflict": True}])
rows = viewer.styled_rows(conflict)
assert "\x1b[2;31mMINE\x1b[0mtwo" == rows[1]

hinted = dict(base, inlayHints=[{"offset": 3, "label": ": str", "kind": 2}])
rows = viewer.styled_rows(hinted)
assert rows[0] == "one\x1b[2;35m: str\x1b[0m"
assert hinted["text"] == base["text"]

multiline = dict(base, proposals=[{"name": "p", "author": "agent", "start": 4,
                                  "end": 7, "text": "TWO\nMORE", "conflict": False}])
rows = viewer.styled_rows(multiline)
assert rows[1] == "\x1b[2;36mTWO\x1b[0m"
assert rows[2].startswith("\x1b[2;36mMORE\x1b[0m")

# An approval waiting behind a dismissed prompt is the thing an editor must not
# lose track of, so it is a standing mark on the status line rather than a
# message that scrolls away.
status = viewer.ANSI.sub("", viewer.screen_rows(base, None, (60, 6),
                                                viewer.Viewports())[-1])
assert status.endswith("(editor)"), status
status = viewer.ANSI.sub("", viewer.screen_rows(dict(base, approvals=2), None,
                                                (60, 6), viewer.Viewports())[-1])
assert status.endswith("\u29d7 2 waiting"), status

# The gutter is a mark column plus an optional number column, and each is only
# paid for when something asked for it: a buffer with no marks and no numbers
# keeps every column it had.
lined = dict(base, text="one\ntwo\nthree\nfour", textStart=0, textLine=0)
marks = [[0, "added"], [2, "modified"], [3, "deleted"]]
strip = lambda model: [viewer.ANSI.sub("", row) for row in
                       viewer.screen_rows(model, None, (40, 7), viewer.Viewports())][:4]
assert strip(lined) == ["one", "two", "three", "four"], strip(lined)
assert strip(dict(lined, lineNumbers=True)) == \
    ["1 one", "2 two", "3 three", "4 four"], strip(dict(lined, lineNumbers=True))
assert strip(dict(lined, gutter=marks)) == \
    ["\u2502 one", "  two", "\u2502 three", "\u2581 four"], strip(dict(lined, gutter=marks))
assert strip(dict(lined, gutter=marks, lineNumbers=True)) == \
    ["\u25021 one", " 2 two", "\u25023 three", "\u25814 four"], \
    strip(dict(lined, gutter=marks, lineNumbers=True))

# which-key: as many columns of "key command" as fit, dimmed, below the buffer.
# Keys only -- a leader has twenty bindings and the screen has room for the
# keys; `space ?` is still there for the documentation.
hinted = dict(base, mode="git-leader", hints=[["s", "git-status"],
                                              ["d", "git-diff-unstaged"],
                                              ["D", "git-diff-staged"],
                                              ["l", "git-log"]])
rows = [viewer.ANSI.sub("", row) for row in
        viewer.screen_rows(hinted, None, (78, 12), viewer.Viewports())]
assert rows[-2] == "s git-status         d git-diff-unstaged  D git-diff-staged", rows
assert rows[-1] == "l git-log", rows

completion = dict(base, completion={"items": ["apple", "maple"],
                                    "index": 1, "query": "ap"})
rows = viewer.screen_rows(completion)
assert rows[-2] == "\x1b[2m  apple\x1b[0m"
assert rows[-1] == "\x1b[7m> maple\x1b[0m"

syntax = dict(base, text="int main", highlights=[
    {"start": 0, "end": 3, "face": "type", "capture": "type"},
    {"start": 4, "end": 8, "face": "function", "capture": "function"}],
    selections=[])
rows = viewer.styled_rows(syntax)
assert rows == ["\x1b[36mint\x1b[0m \x1b[1;34mmain\x1b[0m"]

# Where several spans cover a byte the NARROWEST wins. Sorted order would give
# the widest, which is exactly backwards: a TODO inside a comment, or a search
# match inside a string, is the more specific thing to say and is the reason
# the decoration was asked for at all.
nested = dict(base, text="int x; // TODO fix", selections=[], highlights=[
    {"start": 0, "end": 3, "face": "type", "capture": "type"},
    {"start": 7, "end": 18, "face": "comment", "capture": "comment"},
    {"start": 10, "end": 14, "face": "warning", "capture": "todo"}])
row = viewer.styled_rows(nested)[0]
assert "\x1b[1;33mTODO\x1b[0m" in row, row
assert row.startswith("\x1b[36mint\x1b[0m"), row

selected_syntax = dict(syntax, selections=[[4, 8]])
rows = viewer.styled_rows(selected_syntax)
assert rows == ["\x1b[36mint\x1b[0m \x1b[7mmain\x1b[0m"]

# Split layout: each window gets its own header, the active one highlighted and
# the others dimmed, and every window paints through the same styling path so
# selections and syntax behave identically inside a split. Windows arrive with
# FRACTIONAL rectangles, which the viewer maps onto its own cell grid, so the
# size is pinned here rather than read from whatever terminal runs the suite.
SIZE = (20, 7)          # 20 columns, 6 body rows above the status line


def windows(*rectangles):
    fields = [{"buffer": "a.c", "version": 2, "modified": True,
               "text": "int a;", "selections": [], "highlights": []},
              {"buffer": "b.c", "version": 1, "modified": False,
               "text": "int b;", "selections": [[0, 3]], "highlights": []}]
    return {"active": 1, "windows": [dict(window, **rectangle)
                                     for window, rectangle in zip(fields, rectangles)]}


# stacked: b.c starts halfway down, both windows full width
stacked = windows({"x": 0, "y": 0, "width": 1, "height": 0.5},
                  {"x": 0, "y": 0.5, "width": 1, "height": 0.5})
rows = viewer.screen_rows(base, stacked, SIZE)
assert len(rows) == 7, rows
assert rows[0].startswith("\x1b[2m") and "a.c [+] v2" in rows[0], rows[0]
assert rows[1].startswith("int a;"), rows[1]
assert rows[3].startswith("\x1b[7m") and "b.c v1" in rows[3], rows[3]
assert rows[4].startswith("\x1b[7mint\x1b[0m b;"), rows[4]
assert "2 windows" in rows[-1], rows[-1]
# every body row is exactly as wide as the terminal, so nothing bleeds sideways
for row in rows[:-1]:
    assert viewer.visible_length(row) == 20, (row, viewer.visible_length(row))

# beside: the same two windows share every row, each taking half the width
beside = windows({"x": 0, "y": 0, "width": 0.5, "height": 1},
                 {"x": 0.5, "y": 0, "width": 0.5, "height": 1})
rows = viewer.screen_rows(base, beside, SIZE)
assert len(rows) == 7, rows
assert "a.c [+]" in rows[0] and "b.c" in rows[0], rows[0]
assert rows[1].startswith("int a;"), rows[1]
assert "\x1b[7mint\x1b[0m b;" in rows[1], rows[1]
# the second column starts at column 10, not wherever the first text ended
assert viewer.visible_length(rows[1].split("\x1b[7mint")[0]) == 10, rows[1]
for row in rows[:-1]:
    assert viewer.visible_length(row) == 20, (row, viewer.visible_length(row))

# styles must never be cut mid-sequence when a window is clipped to its column
narrow = windows({"x": 0, "y": 0, "width": 0.5, "height": 1},
                 {"x": 0.5, "y": 0, "width": 0.5, "height": 1})
rows = viewer.screen_rows(base, narrow, (8, 4))
for row in rows:
    assert "\x1b[" not in row.replace("\x1b[0m", "").replace("\x1b[7m", "") \
        .replace("\x1b[2m", ""), row

# a client with one window must render exactly as before splits existed
assert viewer.screen_rows(base) == viewer.screen_rows(base, None)

# The viewport. A buffer longer than the terminal has to be clipped to what
# fits, with the cursor kept on screen; without this the viewer paints every
# line of the file and the terminal simply scrolls the cursor away.
long_text = "\n".join(f"line {number}" for number in range(1, 501))
long_lines = long_text.split("\n")


def line_offset(number):
    return sum(len(line) + 1 for line in long_lines[:number - 1])


def at_line(number):
    return dict(base, text=long_text, buffer="big.txt", textStart=0,
                selections=[[line_offset(number), line_offset(number)]])


def visible(rows):
    return [viewer.ANSI.sub("", row) for row in rows[:-1]]


viewports = viewer.Viewports()
SCREEN = (40, 10)               # 9 body rows above the status line


def show(number):
    return visible(viewer.screen_rows(at_line(number), None, SCREEN, viewports))


rows = show(1)
assert len(rows) == 9, rows
assert rows[0] == "line 1" and rows[-1] == "line 9", rows

# a long jump recentres, rather than leaving the cursor on the bottom row with
# no context after it
rows = show(300)
assert rows[0] == "line 296" and rows[-1] == "line 304", rows

# ...and then the view HOLDS STILL while the cursor moves inside it, because
# recentring on every keystroke would make the screen lurch
assert show(301) == rows, show(301)
assert show(302) == rows, show(302)

# it scrolls only once the cursor comes within the margin of an edge
assert show(306)[0] == "line 300", show(306)
assert show(295)[0] == "line 293", show(295)

# the cursor is on screen at every one of those positions
for number in (1, 150, 300, 301, 306, 295, 500, 1):
    assert f"line {number}" in show(number), (number, show(number))

# clamped at both ends: no scrolling past the start or the end of the buffer
assert show(1)[0] == "line 1", show(1)
assert show(500)[-1] == "line 500", show(500)

# the caret lands on the selection, in the window's own coordinates
viewer.screen_rows(at_line(300), None, SCREEN, viewports)
assert viewports.cursor == (4, 0), viewports.cursor

# a short buffer is not padded out, so the status line stays under the text
assert len(viewer.screen_rows(base, None, SCREEN, viewer.Viewports())) == 4

# the trailer -- diagnostics, completions, a picker, an open prompt -- must not
# be pushed off the bottom by a long buffer
noisy = dict(at_line(300), prompt={"label": "eval", "text": "(+ 1 2)"},
             diagnostics=[{"line": 3, "character": 1, "message": "bad",
                           "severity": 1}])
rows = viewer.screen_rows(noisy, None, SCREEN, viewer.Viewports())
# 7 body + status + diagnostic + prompt: exactly the 10 rows the screen has
assert len(rows) == 10, rows
assert "bad" in rows[-2] and "eval" in rows[-1], rows[-2:]
assert "line 300" in "\n".join(visible(rows)), rows

# Key decoding. A terminal sends escape SEQUENCES for the keys that are not
# characters, and the old loop split them into their bytes: Up arrow became
# escape, "[", "A", which left insert mode and then ran two unrelated commands.
for data, expected in [
        (b"\x1b[A", ["up"]), (b"\x1b[B", ["down"]),
        (b"\x1b[C", ["right"]), (b"\x1b[D", ["left"]),
        (b"\x1b[H", ["home"]), (b"\x1b[1~", ["home"]),
        (b"\x1bOF", ["end"]),                       # SS3, application mode
        (b"\x1b[3~", ["delete"]),
        (b"\x1b[5~\x1b[6~", ["pageup", "pagedown"]),
        (b"\r", ["ret"]), (b"\n", ["ret"]),
        (b"\x7f", ["backspace"]), (b"\x08", ["backspace"]),
        (b"\t", ["tab"]),
        (b"\x1bi", ["escape", "i"]),                # escape then an ordinary key
        (b"\x1b[Aab", ["up", "a", "b"]),            # a sequence followed by text
        ("hé世".encode(), ["h", "é", "世"]),
        (b"\x1b[999Z", []),                         # unknown: dropped, not typed
]:
    keys, rest = viewer.decode_keys(data)
    assert keys == expected, (data, keys, expected)
    assert rest == b"", (data, rest)

# A key press can arrive split across reads -- an escape sequence is several
# bytes and a character up to four -- so a partial tail is held rather than
# decoded into nonsense.
for data in (b"\x1b[A", "世".encode()):
    for split in range(1, len(data)):
        first, held = viewer.decode_keys(data[:split])
        assert first == [], (data, split, first)
        rest, tail = viewer.decode_keys(held + data[split:])
        assert len(rest) == 1 and tail == b"", (data, split, rest, tail)

# escape alone is only decided once nothing follows, which the idle flush does
keys, held = viewer.decode_keys(b"\x1b")
assert keys == [] and held == b"\x1b", (keys, held)
flushed, _tail = viewer.decode_keys(held + b"\0")
assert flushed[0] == "escape", flushed

# Mouse reports. SGR encoding is requested because the older fixed-width one
# cannot express a column past 223, which any ordinary terminal exceeds.
for data, expected in [
        (b"\x1b[<0;11;6M", [("press", 10, 5)]),
        (b"\x1b[<0;11;6m", [("release", 10, 5)]),
        (b"\x1b[<32;15;6M", [("drag", 14, 5)]),
        (b"\x1b[<64;11;6M", [("wheel-up", 10, 5)]),
        (b"\x1b[<65;11;6M", [("wheel-down", 10, 5)]),
        (b"\x1b[<2;11;6M", []),                      # right button: ignored
        (b"\x1b[<0;11;6Mab", [("press", 10, 5), "a", "b"]),
]:
    keys, rest = viewer.decode_keys(data)
    assert keys == expected, (data, keys, expected)
    assert rest == b"", (data, rest)

# Turning a screen cell into a buffer offset needs the wrap width, the gutter
# and where the viewport scrolled to -- all of which only the viewer knows. The
# property that has to hold is that it inverts the layout exactly: clicking
# where the caret is drawn must resolve to the offset the caret is at, in every
# layout mode.
pointer_text = "alpha\nbeta\ngamma delta\nlast"
pointer_base = dict(base, text=pointer_text, textStart=0, textLine=0,
                    buffer="pointer.txt")
for numbers in (False, True):
    for wrap in (True, False):
        for offset in range(len(pointer_text.encode()) + 1):
            pointers = viewer.Viewports()
            viewer.screen_rows(dict(pointer_base, selections=[[offset, offset]],
                                    lineNumbers=numbers, wrap=wrap),
                               None, (24, 10), pointers)
            row, column = pointers.cursor
            resolved = viewer.resolve_cell(pointers.frame, row, column)
            assert resolved == (0, offset), (numbers, wrap, offset, resolved)

# clicking past the end of a line lands at the line's end, not the next line
pointers = viewer.Viewports()
viewer.screen_rows(dict(pointer_base, wrap=True), None, (24, 10), pointers)
assert viewer.resolve_cell(pointers.frame, 0, 20) == (0, 5), \
    viewer.resolve_cell(pointers.frame, 0, 20)

# the same holds once the viewport has scrolled, and across a wrapped line
tall_lines = [f"line {n}" for n in range(1, 60)]
tall_lines[30] = "L" + "o" * 200 + "ng"
tall_text = "\n".join(tall_lines)
tall_starts, running = [], 0
for line in tall_lines:
    tall_starts.append(running)
    running += len(line) + 1
scrolled = viewer.Viewports()
for target in (0, 5, 20, 30, 31, 40, 58):
    offset = tall_starts[target] + min(3, len(tall_lines[target]))
    viewer.screen_rows(dict(base, text=tall_text, buffer="tall.txt", textStart=0,
                            textLine=0, lineNumbers=True, wrap=True,
                            selections=[[offset, offset]]),
                       None, (30, 12), scrolled)
    row, column = scrolled.cursor
    assert viewer.resolve_cell(scrolled.frame, row, column) == (0, offset), \
        (target, offset, viewer.resolve_cell(scrolled.frame, row, column))

# in a split a click names the window it landed in, and window headers and the
# status line resolve to nothing rather than to a stray offset
split_pair = {"active": 0, "wrap": True, "windows": [
    {"buffer": "a", "version": 1, "modified": False, "textStart": 0,
     "textLine": 0, "text": "one\ntwo\nthree", "selections": [[0, 0]],
     "highlights": [], "x": 0, "y": 0, "width": 1, "height": 0.5},
    {"buffer": "b", "version": 1, "modified": False, "textStart": 100,
     "textLine": 0, "text": "four\nfive\nsix", "selections": [[0, 0]],
     "highlights": [], "x": 0, "y": 0.5, "width": 1, "height": 0.5}]}
clicks = viewer.Viewports()
rows = viewer.screen_rows(base, split_pair, (20, 13), clicks)
assert viewer.resolve_cell(clicks.frame, 0, 1) is None      # a window header
assert viewer.resolve_cell(clicks.frame, 6, 1) is None      # the other header
assert viewer.resolve_cell(clicks.frame, 12, 1) is None     # the status line
assert viewer.resolve_cell(clicks.frame, 1, 1) == (0, 1), "upper window"
# the lower window's offsets carry its own textStart
assert viewer.resolve_cell(clicks.frame, 7, 1) == (1, 101), "lower window"
assert viewer.resolve_cell(clicks.frame, 9, 1) == (1, 111), "lower window"

# the render radius is sized from the terminal rather than fixed, since a frame
# costs what it carries
assert viewer.render_radius((80, 24)) == 7680, viewer.render_radius((80, 24))
# A terminal whose window size was never set reports 0x0 WITHOUT raising, which
# is worse than not answering: the body clips to one row and every cell below
# it resolves to nothing, so clicks stop working. A fresh pty does exactly this.
saved_size = viewer.os.get_terminal_size
viewer.os.get_terminal_size = lambda *a: type("s", (), {"columns": 0, "lines": 0})()
assert viewer.terminal_size() == viewer.FALLBACK_SIZE, viewer.terminal_size()
viewer.os.get_terminal_size = saved_size
assert viewer.render_radius((20, 5)) == viewer.MINIMUM_RADIUS
assert viewer.render_radius((400, 200)) == viewer.MAXIMUM_RADIUS

# Line numbers. The gutter carries ABSOLUTE numbers, so it is built from the
# line of the slice start plus how far the viewport has scrolled into it.
numbers = viewer.Viewports()
rows = visible(viewer.screen_rows(dict(at_line(300), lineNumbers=True),
                                  None, SCREEN, numbers))
assert rows[0] == "296 line 296", rows[0]
assert rows[-1] == "304 line 304", rows[-1]
# the caret moves right by the width of the gutter it now sits behind
assert numbers.cursor == (4, 4), numbers.cursor

# a slice that does not start at byte zero still numbers correctly, which is
# the whole reason the editor sends the line of the slice start
shifted = dict(at_line(300), lineNumbers=True, textLine=1000)
rows = visible(viewer.screen_rows(shifted, None, SCREEN, viewer.Viewports()))
assert rows[0] == "1296 line 296", rows[0]

# the gutter is sized to the widest number SHOWN, not to the buffer
rows = visible(viewer.screen_rows(dict(at_line(1), lineNumbers=True),
                                  None, SCREEN, viewer.Viewports()))
assert rows[0] == "1 line 1", rows[0]

# Recentring. The serial is editor policy; acting on it is viewer geometry.
# Each serial must fire exactly once, or a frame rendered twice would recentre
# twice and the view could never be scrolled away from centre.
serials = viewer.Viewports()
for number in range(300, 308):
    viewer.screen_rows(at_line(number), None, SCREEN, serials)
walked = visible(viewer.screen_rows(at_line(307), None, SCREEN, serials))
assert walked[0] == "line 301", walked[0]      # cursor 2 rows off the bottom
centred = visible(viewer.screen_rows(dict(at_line(307), recenterSerial=1),
                                     None, SCREEN, serials))
assert centred[0] == "line 303", centred[0]    # cursor back in the middle
again = visible(viewer.screen_rows(dict(at_line(307), recenterSerial=1),
                                   None, SCREEN, serials))
assert again == centred, again
# ...and walking on from there scrolls normally again
assert visible(viewer.screen_rows(dict(at_line(310), recenterSerial=1),
                                  None, SCREEN, serials))[0] == "line 304"

# Soft wrap. A row wider than the terminal used to run off the edge, and in
# the single-window path nothing clipped it at all -- the terminal wrapped it
# itself and shifted every row below, which the row-addressed damage repaint
# cannot survive. Wrapping is the default; turning it off truncates instead.
long_line = "The quick brown fox jumps over the lazy dog and keeps on running"
wrapped = dict(base, text="short\n" + long_line + "\ntail", textStart=0,
               textLine=0, selections=[[6, 6]], buffer="wrap.txt")

rows = visible(viewer.screen_rows(wrapped, None, (24, 10), viewer.Viewports()))
assert rows[0] == "short", rows
assert rows[1] == long_line[:24], rows[1]
assert rows[2] == long_line[24:48], rows[2]
assert "tail" in rows, rows

# whatever the mode, no row may be wider than the screen
for wrap in (True, False):
    for numbers in (False, True):
        rows = viewer.screen_rows(dict(wrapped, wrap=wrap, lineNumbers=numbers),
                                  None, (24, 10), viewer.Viewports())
        for row in rows[:-1]:
            assert viewer.visible_length(row) <= 24, (wrap, numbers, row)

# off, the same line is truncated rather than continued
rows = visible(viewer.screen_rows(dict(wrapped, wrap=False), None, (24, 10),
                                  viewer.Viewports()))
assert rows[1] == long_line[:24], rows[1]
assert rows[2] == "tail", rows[2]

# a style spanning a break is reopened on the continuation, so a selection does
# not stop halfway across the screen
selected = dict(wrapped, selections=[[6, 6 + 40]])
rows = viewer.screen_rows(selected, None, (24, 10), viewer.Viewports())
assert rows[1].startswith("\x1b[7m"), rows[1]
assert rows[2].startswith("\x1b[7m"), rows[2]

# the caret follows the text onto the row it wrapped to
carets = viewer.Viewports()
viewer.screen_rows(dict(wrapped, selections=[[6 + 50, 6 + 50]]), None, (24, 10),
                   carets)
assert carets.cursor == (3, 50 % 24), carets.cursor

# with line numbers, only the row a line STARTS on is numbered -- that is what
# makes a wrapped line read as one line -- and the text wraps to what is left
numbers = viewer.Viewports()
rows = visible(viewer.screen_rows(dict(wrapped, lineNumbers=True), None,
                                  (24, 10), numbers))
assert rows[0] == " 1 short", rows[0]
assert rows[1] == " 2 " + long_line[:21], rows[1]
assert rows[2] == "   " + long_line[21:42], rows[2]
assert numbers.cursor == (1, 3), numbers.cursor

# A single line can wrap to more rows than the window is tall, so scrolling has
# to happen in SCREEN rows: anchoring only to logical lines would make the
# bottom of such a line unreachable and could leave the cursor off screen.
monster = dict(base, text="before\n" + "".join(f"{n % 10}" for n in range(400))
                          + "\nafter",
               textStart=0, textLine=0, buffer="monster.txt")
tall = viewer.Viewports()
for offset in (7, 27, 107, 207, 400, 406):
    rows = viewer.screen_rows(dict(monster, selections=[[offset, offset]]),
                              None, (20, 6), tall)
    row, column = tall.cursor
    assert 0 <= row < len(rows) - 1, (offset, tall.cursor, len(rows))
    assert 0 <= column < 20, (offset, tall.cursor)

# in a split each window scrolls on its own, so two views of one file can sit
# at different places in it
pair = {"active": 0, "windows": [
    {"buffer": "big.txt", "version": 1, "modified": False, "textStart": 0,
     "text": long_text, "highlights": [], "x": 0, "y": 0,
     "width": 1, "height": 0.5,
     "selections": [[line_offset(10), line_offset(10)]]},
    {"buffer": "big.txt", "version": 1, "modified": False, "textStart": 0,
     "text": long_text, "highlights": [], "x": 0, "y": 0.5,
     "width": 1, "height": 0.5,
     "selections": [[line_offset(400), line_offset(400)]]}]}
rows = visible(viewer.screen_rows(base, pair, (40, 13), viewer.Viewports()))
assert "line 10" in "\n".join(rows[:6]), rows[:6]
assert "line 400" in "\n".join(rows[6:]), rows[6:]
assert "line 400" not in "\n".join(rows[:6]), rows[:6]

# Folding. The render model had no concept of a hidden region, so this is the
# one place the viewer is allowed to paint less than it was given. It is done
# by filtering ROWS, never by splicing the text, so every byte offset the
# viewer works with keeps meaning what it meant: the caret, wrapping, and a
# mouse click all still index the slice the editor sent.
outline = dict(base, text="hello\nworld\ndeep\ntail", textStart=0, textLine=0,
               buffer="outline.org", selections=[[0, 0]])
folded = dict(outline, folds=[[5, 17]])
assert visible(viewer.screen_rows(folded, None, (40, 8),
                                  viewer.Viewports()))[:2] == ["hello…", "tail"]
assert visible(viewer.screen_rows(outline, None, (40, 8),
                                  viewer.Viewports()))[:4] == \
    ["hello", "world", "deep", "tail"]

# line numbers stay ABSOLUTE across a fold: what a fold removes is rows, not
# lines, and renumbering them would misreport where you are in the file
numbered = dict(folded, lineNumbers=True)
assert visible(viewer.screen_rows(numbered, None, (40, 8),
                                  viewer.Viewports()))[:2] == ["1 hello…", "4 tail"]

# a click below a fold must land past the hidden text, not in it
assert viewer.offset_at_cell(outline["text"], 1, 0, 40, True, [[5, 17]]) == 17
assert viewer.offset_at_cell(outline["text"], 1, 2, 40, True, [[5, 17]]) == 19
assert viewer.offset_at_cell(outline["text"], 1, 0, 40, True, []) == 6

# a cursor inside a fold has no row of its own and belongs on the heading that
# swallowed it -- the alternative is a caret painted somewhere it is not
inside = viewer.Viewports()
viewer.screen_rows(dict(folded, selections=[[8, 8]]), None, (40, 8), inside)
assert inside.cursor[0] == 0, inside.cursor

# folding everything must still leave the heading, not an empty screen
assert visible(viewer.screen_rows(dict(outline, folds=[[5, 99]]), None, (40, 8),
                                  viewer.Viewports()))[:1] == ["hello…"]
PY

# A keyboard-only editing session through the real viewer, end to end: the
# whole stack (terminal keys -> Scheme dispatch -> transactions -> disk) has to
# work for an ordinary edit, not just for the individual features in isolation.
#   :edit FILE   open        j        move down a line
#   /beta ⏎      search      c ZETA   change the match
#   :write       save
# The cursor is on line 2 when the search runs, so it must land on the SECOND
# "beta" — proving search starts from the cursor, not the buffer start.
session_file=$test_tmp/session-demo.txt
printf 'alpha beta\ngamma beta\ndelta\n' > "$session_file"
session_keys=$(python3 -c '
import json, sys
path = sys.argv[1]
keys  = [":"] + list("edit " + path) + ["\r"]
keys += ["j"]
keys += ["/"] + list("beta") + ["\r"]
keys += ["c"] + list("ZETA") + ["escape"]
keys += [":"] + list("write") + ["\r"]
print(json.dumps(keys))' "$session_file")
./kmacs-view.py --client session-editor --keys-json "$session_keys" \
    "$socket_path" >/dev/null

if [ "$(cat "$session_file")" != 'alpha beta
gamma ZETA
delta' ]; then
    printf 'FAIL: keyboard-only editing session did not produce the expected file\n' >&2
    cat "$session_file" >&2
    exit 1
fi

# Splitting end to end, through the real stack rather than a fixture. A batch
# test cannot catch a missing capability grant, because batch code runs trusted;
# only a real profiled client proves the split commands are reachable. Both axes
# are exercised: ctrl-w v beside, then ctrl-w s stacking the right-hand window.
./kmacs-view.py --client splitter \
    --keys-json '["\u0017","v","\u0017","s"]' "$socket_path" >"$test_tmp/split.json"

python3 - "$test_tmp/split.json" ./kmacs-view.py <<'PY'
import importlib.util
import json
import sys

model = json.load(open(sys.argv[1]))
assert model["windowCount"] == 3, model
layout = model["_windows"]
rectangles = [(w["x"], w["y"], w["width"], w["height"]) for w in layout["windows"]]
# left half full height, right half split in two
assert rectangles == [(0.0, 0.0, 0.5, 1.0),
                      (0.5, 0.0, 0.5, 0.5),
                      (0.5, 0.5, 0.5, 0.5)], rectangles

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[2])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)
rows = viewer.screen_rows(model, layout, (40, 9))
assert "3 windows" in rows[-1], rows[-1]
visible = [viewer.ANSI.sub("", row) for row in rows]
# the third window's header sits halfway down and in the right-hand column, so
# the left 20 cells of that row belong to the (blank) tail of the first window
assert visible[0].index("*scratch*") == 0, visible[0]
assert visible[4].index("*scratch*") == 20, visible[4]
for row in visible[:-1]:
    assert len(row) == 40, (row, len(row))
PY

# --- how wide a character is ---------------------------------------------------
# Every geometry function counted ONE COLUMN PER CHARACTER, and three kinds of
# text make that wrong: a CJK ideograph occupies two cells, a combining mark
# occupies none, and a tab occupies however many it takes to reach the next
# stop. Wrapping, clipping, the split-window grid and the cell the mouse
# resolves to were all off by the difference.

python3 - ./kmacs-view.py <<'CELLS'
import importlib.util
import random
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[1])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)

assert viewer.cell_width("a") == 1
assert viewer.cell_width("一") == 2 and viewer.cell_width("\U0001f389") == 2
assert viewer.cell_width("́") == 0            # combining acute
assert viewer.cell_width("é") == 1 and viewer.cell_width("Д") == 1

# Tabs are expanded to SPACES rather than left for the terminal, because a tab
# stop is counted from the terminal's absolute columns while a window in a
# split starts at an arbitrary x -- the same row painted at x=0 and at x=20
# would otherwise land its text in different places.
assert viewer.expand_tabs("a\tb") == "a       b"
assert viewer.expand_tabs("\tx") == "        x"
assert viewer.expand_tabs("abcdefg\tx") == "abcdefg x"
assert viewer.expand_tabs("\x1b[31ma\tb\x1b[0m") == "\x1b[31ma       b\x1b[0m"
assert "\t" not in "".join(viewer.styled_rows(
    {"text": "a\tb", "selections": [], "proposals": []}))

assert viewer.visible_length("一二") == 4
assert viewer.visible_length("é") == 1
assert viewer.visible_length("a\tb") == 9

# Neither clipping nor wrapping may split a wide character: half of one is a
# cell the terminal fills with whatever it likes.
assert viewer.ANSI.sub("", viewer.clip_pad("一二三", 3)) == "一 "
assert [viewer.ANSI.sub("", piece) for piece in viewer.wrap_styled("一二三", 3)] \
    == ["一", "二", "三"]

# THE property, and the reason the walk is shared rather than written twice:
# the cell a byte offset paints at must map back to that byte offset, in every
# layout mode, for text mixing all three hard cases.
alphabet = list("abc \t") + ["一", "二", "é", "→", "\U0001f389", "Д", "́", "\n"]
random.seed(3)
checked = 0
for _ in range(120):
    text = "".join(random.choice(alphabet) for _ in range(random.randint(1, 50)))
    encoded = text.encode()
    rows = viewer.styled_rows({"text": text, "selections": [], "proposals": []})
    for width in (10, 20):
        for wrap in (False, True):
            for offset in range(len(encoded) + 1):
                if offset < len(encoded) and 0x80 <= encoded[offset] < 0xC0:
                    continue            # not a character boundary
                before = encoded[:offset].decode(errors="replace")
                if before and viewer.cell_width(before[-1]) == 0:
                    continue            # a zero-width mark shares its cell
                line, sub, column = viewer.cursor_cell(text, offset, width, wrap)
                visual = sum((len(viewer.wrap_styled(rows[index], width)) if wrap
                              else 1) for index in range(line)) + sub
                back = viewer.offset_at_cell(text, visual, column, width, wrap)
                assert back == offset, (text, width, wrap, offset, visual,
                                        column, back)
                checked += 1
assert checked > 10000, checked
CELLS

# --- text that is not ASCII ----------------------------------------------------
# The viewer used to die with a UnicodeDecodeError on ordinary files. s7 writes
# a string back with its OWN escaping: bytes 0x00-0x1f and 0x7f-0x9f come back
# as \xNN;, byte 0x0a comes back as a real newline, and everything else raw.
# That is neither valid UTF-8 nor a Python literal, and `ast.literal_eval` read
# \x9f; as codepoint U+009F followed by a semicolon.
#
# The set it broke on is not exotic. A character breaks it when its UTF-8
# encoding carries any byte in 0x80-0x9f, which covers Cyrillic, Hebrew, the
# arrow →, most emoji, and CJK characters like 一. So this goes end to end
# through the real session rather than through a fixture.
wide_file=$test_tmp/wide.txt
printf 'Cyrillic \320\224\320\276\320\274\n' > "$wide_file"
printf 'Hebrew \327\251\327\234\327\225\327\235\n' >> "$wide_file"
printf 'arrow \342\206\222 done\n' >> "$wide_file"
printf 'CJK \344\270\200\344\272\214\n' >> "$wide_file"
printf 'emoji \360\237\216\211\n' >> "$wide_file"
printf 'accents caf\303\251\n' >> "$wide_file"

wide_keys=$(python3 -c '
import json, sys
print(json.dumps([":"] + list("edit " + sys.argv[1]) + ["\r"]))' "$wide_file")
./kmacs-view.py --client wide --keys-json "$wide_keys" "$socket_path" \
    >"$test_tmp/wide.json"

python3 - "$test_tmp/wide.json" "$wide_file" ./kmacs-view.py <<'WIDE'
import importlib.util
import json
import sys

model = json.load(open(sys.argv[1]))
on_disk = open(sys.argv[2], encoding="utf-8").read()
# byte for byte, not merely "did not crash"
assert model["text"] == on_disk, (model["text"], on_disk)

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[3])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)

# the decoder itself, on the shapes s7 actually emits
assert viewer.scheme_bytes(b'"abc"') == b"abc"
assert viewer.scheme_bytes(b'"\\x9f;"') == b"\x9f"
assert viewer.scheme_bytes(b'"\xf0\\x9f;\\x8e;\\x89;"') == "\U0001f389".encode()
assert viewer.scheme_bytes(b'"a\\\\b"') == b"a\\b"
assert viewer.scheme_bytes(b'"a\\"b"') == b'a"b'
assert viewer.scheme_bytes(b'"a\nb"') == b"a\nb"
# an escaped backslash must not start a hex escape
assert viewer.scheme_bytes(b'"\\\\x41;"') == b"\\x41;"

rows = viewer.screen_rows(model, None, (80, 24))
painted = "".join(rows)
for word in ("Дом", "שלום", "→", "一二", "🎉", "café"):
    assert word in painted, (word, painted[:200])
WIDE

# A buffer holding bytes that are not UTF-8 at all -- an image opened by
# mistake -- must render as something rather than take the viewer down.
binary_file=$test_tmp/binary.dat
python3 -c '
import sys
open(sys.argv[1], "wb").write(bytes(range(256)) * 3)' "$binary_file"
binary_keys=$(python3 -c '
import json, sys
print(json.dumps([":"] + list("edit " + sys.argv[1]) + ["\r"]))' "$binary_file")
./kmacs-view.py --client binary --keys-json "$binary_keys" "$socket_path" \
    >"$test_tmp/binary.json"

python3 - "$test_tmp/binary.json" ./kmacs-view.py <<'BINARY'
import importlib.util
import json
import sys

model = json.load(open(sys.argv[1]))
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[2])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)
painted = "".join(viewer.screen_rows(model, None, (80, 24)))
# every byte below 0x20 in that file is a control byte, and none of them may
# reach the terminal as itself
for control in ("\x1b]", "\x07", "\r", "\x00", "\x08"):
    assert control not in painted, (control, painted[:200])
assert "␀" in painted and "␛" in painted, painted[:200]
BINARY

# --- a file is data, not a command --------------------------------------------
# The viewer painted the bytes it was handed straight at the terminal, so
# CONTENT could drive it: an escape sequence in a file rewrote the window
# title, drew a clickable link, cleared the screen, or overprinted a line with
# \r so what you read was not what was there. It does not take a hostile file
# for that to matter -- grep output, a compile buffer, a tmux capture, an
# agent's proposal and a language server's diagnostic all arrive the same way.

python3 - ./kmacs-view.py <<'CONTROLS'
import importlib.util
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[1])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)

# one control byte in, one CELL out: every geometry function in the viewer
# counts a column per character, so a two-character form like ^G would put the
# caret a column away from the byte under it
assert viewer.visible("a\x1bb") == "a␛b"
assert viewer.visible("\x07\x00\x7f") == "␇␀␡"
assert all(len(viewer.visible(chr(code))) == 1
           for code in list(range(9)) + list(range(11, 32)) + [127])
# newline stays: it is the row separator. tab stays: it is the one control byte
# that occurs in ordinary source, and glyphing every indent would make a
# Makefile unreadable.
assert viewer.visible("a\nb\tc") == "a\nb\tc"
# a label is painted INSIDE a row, so a newline in one is the same injection
# one layer up -- it would break the row apart and shift everything below it
assert viewer.label("a\nb") == "a␊b"
assert viewer.label("x\x1b]0;t\x07") == "x␛]0;t␇"

base = {"text": "one\ntwo", "selections": [], "proposals": [], "mode": "normal",
        "buffer": "b", "modified": False, "version": 1,
        "client": "c", "profile": "editor"}
hostile = "\x1b[2J\x1b]0;pwned\x07\x1b]8;;http://evil\x1b\\link\x1b]8;;\x1b\\\rhidden"
cases = {
    "buffer text": dict(base, text=hostile),
    "buffer name": dict(base, buffer="ok" + hostile + "\nFAKE STATUS LINE"),
    "mode": dict(base, mode="n\x1b[31m"),
    "diagnostic": dict(base, diagnostics=[{"line": 0, "character": 0,
                                           "severity": 1, "message": hostile}]),
    "picker": dict(base, picker={"items": [hostile, "c\nd"], "index": 0,
                                 "query": "q\x07"}),
    "prompt": dict(base, prompt={"label": "L\x1b[5m", "text": "t\rX"}),
    "completion": dict(base, completion={"items": [hostile], "index": 0,
                                         "query": ""}),
    "proposal": dict(base, proposals=[{"name": "p", "author": "agent",
                                       "start": 0, "end": 3, "text": hostile,
                                       "conflict": False}]),
    "inlay hint": dict(base, inlayHints=[{"offset": 3, "label": hostile,
                                          "kind": 1}]),
    "which-key": dict(base, hints=[["k\x1b[2J", "cmd\x07"]]),
}
for name, model in cases.items():
    painted = "".join(viewer.screen_rows(model, None, (80, 24)))
    for control in ("\x1b]", "\x07", "\r", "\x00", "\x08"):
        assert control not in painted, (name, control, painted[:200])
    # every escape left in the output is one the VIEWER chose: it emits CSI
    # only, so an ESC followed by anything else came from the content
    stray = [index for index, character in enumerate(painted)
             if character == "\x1b" and painted[index + 1:index + 2] != "["]
    assert not stray, (name, painted[:200])

# a newline smuggled into a one-line label must not add a row
rows = viewer.screen_rows(dict(base, buffer="a\nb\nc"), None, (80, 24))
assert len(rows) == len(viewer.screen_rows(base, None, (80, 24))), rows
CONTROLS

# --- faces --------------------------------------------------------------------
# The only thing left in the viewer that decides how something looks is the
# function turning an attribute set into SGR. What is checked here is that it
# says what the editor meant -- and that the built-in table still paints exactly
# what the hardcoded escapes used to, so adding theming changed nothing until a
# theme is asked for.

python3 - ./kmacs-view.py <<'FACES'
import importlib.util
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[1])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)

# the vocabulary, in the three forms a colour can take
assert viewer.sgr({"fg": "magenta"}) == "\x1b[35m"
assert viewer.sgr({"bg": "yellow"}) == "\x1b[43m"
assert viewer.sgr({"fg": "bright-blue"}) == "\x1b[94m"
assert viewer.sgr({"fg": 176}) == "\x1b[38;5;176m"
assert viewer.sgr({"bg": 236}) == "\x1b[48;5;236m"
assert viewer.sgr({"fg": "#7a3fbe"}) == "\x1b[38;2;122;63;190m"
assert viewer.sgr({"fg": "default"}) == "\x1b[39m"
# flags come first and in a fixed order, so two viewers agree byte for byte
assert viewer.sgr({"fg": "blue", "bold": True}) == "\x1b[1;34m"
assert viewer.sgr({"underline": True, "dim": True}) == "\x1b[2;4m"
# an empty face paints plainly rather than emitting a reset that would clear
# whatever the surrounding row had switched on
assert viewer.sgr({}) == ""
# a colour nobody has heard of is dropped, not passed through as a literal
assert viewer.sgr({"fg": "puce"}) == ""

# the built-in table is the old hardcoded dictionary, unchanged
assert viewer.style("comment") == "\x1b[2m"
assert viewer.style("function") == "\x1b[1;34m"
assert viewer.style("selection") == "\x1b[7m"
assert viewer.style("unknown-face") == ""


class FakeSession:
    """A session that answers exactly one question, and counts being asked."""

    def __init__(self, serial, faces):
        # the real session answers in BYTES, written the way s7 writes a string
        self.reply = ('{"serial": %d, "theme": "t", "faces": %s}'
                      % (serial, faces)).encode()
        self.reply = b'"' + self.reply.replace(b"\\", b"\\\\").replace(b'"', b'\\"') + b'"'
        self.asked = 0

    def evaluate(self, expression):
        assert expression == "(render-faces)", expression
        self.asked += 1
        return self.reply


theme = viewer.Theme()
session = FakeSession(4, '{"keyword": {"fg": 176}}')
theme.refresh(session, 4)
assert theme.style("keyword") == "\x1b[38;5;176m"
# a face the theme said nothing about keeps its built-in look
assert theme.style("comment") == "\x1b[2m"
# and the table is not re-fetched while the serial stands still
theme.refresh(session, 4)
theme.refresh(session, 4)
assert session.asked == 1, session.asked
theme.refresh(FakeSession(5, '{"comment": {"fg": "#404040"}}'), 5)
assert theme.style("comment") == "\x1b[38;2;64;64;64m"
# an image too old to have faces at all leaves what is there alone
theme.refresh(None, None)
assert theme.style("comment") == "\x1b[38;2;64;64;64m"

# ...and the theme reaches the painted rows, not just the table. Every channel
# that used to be a hardcoded escape is driven from it.
model = {"text": "one\ntwo", "selections": [[0, 3]], "proposals": [],
         "mode": "normal", "buffer": "b", "modified": False, "version": 1,
         "client": "c", "profile": "editor",
         "highlights": [{"start": 4, "end": 7, "face": "keyword",
                         "capture": "keyword"}]}
plain = viewer.styled_rows(model)
assert plain == ["\x1b[7mone\x1b[0m", "\x1b[35mtwo\x1b[0m"], plain
saved = viewer.THEME
try:
    viewer.THEME = viewer.Theme()
    viewer.THEME.refresh(FakeSession(1, '{"keyword": {"bold": true},'
                                        ' "selection": {"underline": true}}'), 1)
    themed = viewer.styled_rows(model)
    assert themed == ["\x1b[4mone\x1b[0m", "\x1b[1mtwo\x1b[0m"], themed
    # the margins and the chrome move with it too
    assert viewer.gutter_mark("added") == "\x1b[32m│\x1b[0m"
    viewer.THEME.styles["gutter-added"] = "\x1b[1m"
    assert viewer.gutter_mark("added") == "\x1b[1m│\x1b[0m"
    assert viewer.gutter_mark(None) == " "
    viewer.THEME.styles["fold"] = ""
    assert viewer.fold_marker() == "…\x1b[0m"
finally:
    viewer.THEME = saved
FACES

# Typing a MULTI-LINE file, end to end, and checking what reaches the disk.
# No test covered this before: the session test above types only within one
# line, so Enter writing a carriage return into the file went unnoticed, as did
# Backspace writing a raw \x7f. Both are silent corruption of the most ordinary
# thing an editor does, so this drives the real keys through the real stack and
# compares bytes.
typed_file=$test_tmp/typed.txt
: > "$typed_file"
typing_keys=$(python3 -c '
import json, sys
keys  = [":"] + list("edit " + sys.argv[1]) + ["\r"]
keys += ["i"] + list("alpha") + ["\r"] + list("beta") + ["\r"] + list("gammaX")
keys += [""]                       # backspace removes the X
keys += ["escape"] + [":"] + list("write") + ["\r"]
print(json.dumps(keys))' "$typed_file")
./kmacs-view.py --client typist --keys-json "$typing_keys" "$socket_path" >/dev/null

python3 - "$typed_file" <<'PY'
import sys

written = open(sys.argv[1], "rb").read()
assert written == b"alpha\nbeta\ngamma", written
assert b"\r" not in written, "Enter wrote a carriage return"
assert b"\x7f" not in written, "Backspace wrote a control byte"
PY

# The viewer writes only the rows that changed. That is sound exactly when a
# row's escape sequence leaves the terminal in the state a full repaint would
# have -- and the ways it can fail are invisible in the emitted bytes and loud
# on screen: a row that ends without resetting SGR colours everything painted
# after it (and `\x1b[2K` erases with the CURRENT background, so the leak
# reaches blank space too), a row wrongly judged unchanged is never corrected,
# and a shrinking frame leaves the old frame's tail behind.
#
# So the oracle is a full repaint of the same rows onto a terminal that knows
# nothing, compared after EVERY frame rather than at the end -- a leak
# accumulates, and the frame that introduced it is the only one that names it.
# Enough of a terminal is modelled to tell the two apart, which means tracking
# the SGR state per cell, because that is where these failures live.
python3 - ./kmacs-view.py <<'PAINT'
import contextlib
import importlib.util
import io
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("kmacs_view", sys.argv[1])
viewer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(viewer)


class Terminal:
    def __init__(self, width, height):
        self.width, self.height = width, height
        self.sgr = ""
        self.row = self.column = 0
        self.cells = [[(" ", "")] * width for _ in range(height)]

    def snapshot(self):
        return tuple(tuple(row) for row in self.cells)

    def feed(self, text):
        index = 0
        while index < len(text):
            if text[index] != "\x1b":
                if 0 <= self.row < self.height and self.column < self.width:
                    self.cells[self.row][self.column] = (text[index], self.sgr)
                self.column += 1
                index += 1
                continue
            assert text[index + 1] == "[", text[index:index + 8]
            end = index + 2
            while end < len(text) and text[end] not in "HJKmf":
                end += 1
            assert end < len(text), "unterminated escape"
            body, final = text[index + 2:end], text[end]
            index = end + 1
            numbers = [int(p) if p else 0 for p in body.split(";")]
            if final in "Hf":
                self.row = (numbers[0] or 1) - 1
                self.column = max(0, (numbers[1] if len(numbers) > 1 else 1) - 1)
            elif final == "J" and numbers[0] == 2:
                self.cells = [[(" ", self.sgr)] * self.width
                              for _ in range(self.height)]
            elif final == "K" and 0 <= self.row < self.height:
                # erasing uses the CURRENT state, which is what turns a missing
                # reset into a coloured blank rather than a harmless one
                self.cells[self.row] = [(" ", self.sgr)] * self.width
            elif final == "m":
                self.sgr = "" if numbers == [0] else self.sgr + body + ";"


def emitted(rows, old_rows):
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        viewer.paint_rows(rows, old_rows, None)
    return output.getvalue()


base = {"text": "one\ntwo\nthree\nfour", "selections": [[0, 3]], "proposals": [],
        "mode": "normal", "buffer": "*scratch*", "modified": False,
        "version": 1, "client": "viewer", "profile": "editor", "wrap": True,
        "textStart": 0, "textLine": 0, "windowCount": 1}
long_line = "a rather long stretch of text " * 4

# Each frame turns some overlay on or off, because the frame where one CLOSES
# is the one most likely to leave something on screen.
frames = [
    base,
    dict(base, text="one\nTWO\nthree\nfour", version=2, modified=True),
    dict(base, highlights=[{"start": 0, "end": 3, "face": "keyword",
                            "capture": "keyword"},
                           {"start": 4, "end": 7, "face": "string",
                            "capture": "string"}]),
    dict(base, mode="insert", selections=[[7, 7]]),
    dict(base, proposals=[{"name": "p", "author": "agent", "start": 4,
                           "end": 7, "text": "GHOST", "conflict": False}]),
    dict(base, proposals=[{"name": "p", "author": "agent", "start": 4,
                           "end": 7, "text": "GHOST", "conflict": True}]),
    dict(base, diagnostics=[{"line": 1, "character": 0, "severity": 1,
                             "message": "boom"}]),
    dict(base, inlayHints=[{"offset": 3, "label": ": str", "kind": 2}]),
    dict(base, lineNumbers=True, gutter=[[0, "added"], [2, "deleted"]]),
    dict(base, picker={"query": "th", "items": ["one.txt", "three.txt"],
                       "index": 1}),
    base,
    dict(base, prompt={"label": "eval:", "text": "(+ 1 2)", "cursor": 3}),
    dict(base, hints=[["f", "find"], ["b", "buffers"]]),
    dict(base, completion={"items": ["alpha", "beta"], "index": 0, "query": "a"}),
    dict(base, approvals=3),
    dict(base, text=long_line, wrap=True),
    dict(base, text=long_line, wrap=False),
    dict(base, folds=[[4, 14]]),
    dict(base, text="one"),
    dict(base, text=""),
    base,
]

for size in ((48, 12), (20, 8), (100, 30)):
    for ordering in (frames, list(reversed(frames))):
        incremental = Terminal(*size)
        viewports = viewer.Viewports()
        previous = None
        for model in ordering:
            rows = viewer.screen_rows(model, None, size, viewports)
            incremental.feed(emitted(rows, previous))
            previous = rows
            full = Terminal(*size)
            full.feed(emitted(rows, None))
            if incremental.snapshot() != full.snapshot():
                bad = next(i for i in range(size[1])
                           if incremental.cells[i] != full.cells[i])
                raise AssertionError(
                    "incremental repaint diverged at %s, row %d\n"
                    "  incremental %r\n  full        %r"
                    % (size, bad,
                       "".join(c for c, _ in incremental.cells[bad]),
                       "".join(c for c, _ in full.cells[bad])))
PAINT

./kmacs-client.py --client stop "$socket_path" '(core-stop)' >/dev/null
wait "$server_pid"
server_pid=
printf 'phase2 terminal viewer: ok\n'
