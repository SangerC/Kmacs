#!/usr/bin/env bash
# End-to-end test for the phase-1 in-process s7 embedding.
# Asserts: live eval, state persistence across invocations, scheme->kak
# command execution (kak-exec), and error containment.
set -u
here=$(cd "$(dirname "$0")" && pwd)
kak="$here/../kakoune/src/kak"
fails=0
S="kmacs-p1-$$"
tmp=$(mktemp -d)

assert_eq() {
    if [ "$2" = "$3" ]; then echo "  ok: $1 -> $3"
    else echo "  FAIL: $1: expected [$2] got [$3]"; fails=$((fails + 1)); fi
}

[ -x "$kak" ] || { echo "build first: cd kakoune/src && make"; exit 1; }

# stock scheme extensions load from here (shared-regs.scm etc.)
export KMACS_RUNTIME="$here/../kakoune/scm"

# isolate the session directory so stale sockets/registry files from prior
# runs can't pollute registry-discovery tests
export XDG_RUNTIME_DIR="$tmp/run"
mkdir -p "$XDG_RUNTIME_DIR"

"$kak" -d -s "$S" & kakpid=$!
sleep 0.7

# 1. live eval + state persistence + scheme->kak round trip
echo 's7 %{(define (double x) (* 2 x))}' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(kak-exec (string-append "echo -to-file '"$tmp"'/rt -- " (object->string (double 21))))}' | "$kak" -p "$S"
sleep 0.5
assert_eq "define + call + kak-exec round trip" "42" "$(cat "$tmp/rt" 2>/dev/null)"

# 2. scheme errors are contained (server keeps serving)
echo 's7 %{(+ 1 bogus)}' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(kak-exec "echo -to-file '"$tmp"'/alive -- yes")}' | "$kak" -p "$S"
sleep 0.5
assert_eq "server alive after scheme error" "yes" "$(cat "$tmp/alive" 2>/dev/null)"

# 3. kak-side errors surface as scheme errors, also contained
echo 's7 %{(catch #t (lambda () (kak-exec "no-such-command")) (lambda (t i) (kak-exec "echo -to-file '"$tmp"'/kerr -- caught")))}' | "$kak" -p "$S"
sleep 0.5
assert_eq "kak error becomes catchable scheme error" "caught" "$(cat "$tmp/kerr" 2>/dev/null)"

# 4. scheme-defined kak commands
echo 's7 %{(kak-define-command "greet" (lambda (who) (kak-exec (string-append "echo -to-file '"$tmp"'/greet -- hello-" who))))}' | "$kak" -p "$S"
sleep 0.3
echo 'greet world' | "$kak" -p "$S"
sleep 0.5
assert_eq "scheme-defined command" "hello-world" "$(cat "$tmp/greet" 2>/dev/null)"

# 5. hooks dispatching into scheme (needs a client + buffer)
echo 's7 %{(kak-on-hook "BufWritePost" ".*" (lambda (p) (kak-exec (string-append "echo -to-file '"$tmp"'/hook -- saw " p))))}' | "$kak" -p "$S"
sleep 0.3
"$kak" -c "$S" -ui dummy -e "edit! $tmp/words.txt" >/dev/null 2>&1 & cpid=$!
sleep 0.7
echo 'evaluate-commands -client client0 %{ execute-keys %{ialpha<ret>beta<ret>gamma<esc>} ; write }' | "$kak" -p "$S"
sleep 0.7
assert_eq "BufWritePost hook into scheme" "saw $tmp/words.txt" "$(cat "$tmp/hook" 2>/dev/null)"

# 6. programmable multicursor: split into per-line selections, transform in
# scheme (line selections include their trailing newline, hence the layout)
echo 'evaluate-commands -client client0 %{ execute-keys %{%<a-s>} ; s7 %{(kak-replace-selections (map (lambda (s) (string-append "<" s ">")) (kak-selections)))} ; execute-keys %{<esc>} ; write }' | "$kak" -p "$S"
sleep 0.7
assert_eq "kak-replace-selections over multicursor" "<alpha,><beta,><gamma,>" "$(paste -sd, "$tmp/words.txt" 2>/dev/null)"

kill "$cpid" 2>/dev/null

# 7. cross-client steering: a second connection (the "agent") makes
# client0 (the "human") display a specific file and line
seq 1 50 | sed 's/^/line-/' > "$tmp/big.txt"
"$kak" -c "$S" -ui dummy -e "rename-client human; edit! $tmp/scratch.txt" >/dev/null 2>&1 & cpid2=$!
sleep 0.7
echo 's7 %{(kak-show-location "human" "'"$tmp"'/big.txt" 42)}' | "$kak" -p "$S"
sleep 0.7
echo 'evaluate-commands -client human %{ echo -to-file '"$tmp"'/steer -- %val{bufname} %val{cursor_line} }' | "$kak" -p "$S"
sleep 0.4
assert_eq "agent steers human client to file:line" "$tmp/big.txt 42" "$(cat "$tmp/steer" 2>/dev/null)"
kill "$cpid2" 2>/dev/null

# 8. async streaming on the editor loop: editor stays responsive mid-stream
echo 's7 %{(begin (kak-exec "declare-option str-list stream") (kak-stream-lines "for i in 1 2 3; do echo tok-$i; sleep 0.6; done" (lambda (l) (kak-exec (string-append "set-option -add global stream " l)))))}' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(kak-exec (string-append "echo -to-file '"$tmp"'/mid -- " (object->string (* 6 7))))}' | "$kak" -p "$S"
sleep 0.4
assert_eq "eval answered mid-stream" "42" "$(cat "$tmp/mid" 2>/dev/null)"
case "$(cat "$tmp/mid" 2>/dev/null)$(echo 'echo -to-file '"$tmp"'/snap %opt{stream}' | "$kak" -p "$S"; sleep 0.3; cat "$tmp/snap" 2>/dev/null)" in
    *tok-3*) echo "  FAIL: stream already complete at eval time (not concurrent)"; fails=$((fails + 1)) ;;
    *)       echo "  ok: stream still in flight at eval time" ;;
esac
sleep 2
echo 'echo -to-file '"$tmp"'/final %opt{stream}' | "$kak" -p "$S"
sleep 0.4
assert_eq "stream complete in order" "tok-1 tok-2 tok-3" "$(cat "$tmp/final" 2>/dev/null)"

# 9. typed signatures: contract errors, docs, and the MCP tool projection
echo 's7 %{(catch #t (lambda () (kak-exec 42)) (lambda (t i) (call-with-output-file "'"$tmp"'/viol" (lambda (p) (display (apply format #f i) p)))))}' | "$kak" -p "$S"
sleep 0.4
assert_eq "contract violation is structured" "kak-exec: expected string for parameter cmds, got 42" "$(cat "$tmp/viol" 2>/dev/null)"
echo 's7 %{(call-with-output-file "'"$tmp"'/tools" (lambda (p) (display (kak-tool-schemas) p)))}' | "$kak" -p "$S"
sleep 0.4
schema_check=$(python3 -c "
import json
tools = json.load(open('$tmp/tools'))
names = [t['name'] for t in tools]
assert 'kak_exec' in names and 'kak_show_location' in names
assert 'kak_define_command' not in names  # tier-a-only excluded
ke = next(t for t in tools if t['name']=='kak_exec')
assert ke['inputSchema']['properties']['cmds']['type'] == 'string'
print('valid')" 2>&1)
assert_eq "MCP tool schemas project from signatures" "valid" "$schema_check"

# 10. session registry: this session announces workspace info; a second
# server discovers it
echo 's7 %{(kak-workspace-announce "{\"workspace\":\"alpha\",\"agents\":1}")}' | "$kak" -p "$S"
sleep 0.4
S2="kmacs-p1b-$$"
"$kak" -d -s "$S2" & kakpid2=$!
sleep 0.7
echo 's7 %{(call-with-output-file "'"$tmp"'/reg" (lambda (p) (display (object->string (kak-workspace-sessions)) p)))}' | "$kak" -p "$S2"
sleep 0.4
case "$(cat "$tmp/reg" 2>/dev/null)" in
    *"$S"*alpha*) echo "  ok: second server discovers announced workspace" ;;
    *) echo "  FAIL: registry discovery: [$(cat "$tmp/reg" 2>/dev/null)]"; fails=$((fails + 1)) ;;
esac
echo "kill!" | "$kak" -p "$S2"; sleep 0.3; kill "$kakpid2" 2>/dev/null

# 10b. stale registry reaping (§9.6): a .kmacs file with no live socket is a
# dead session's leftover. kak-workspace-reap removes exactly those and keeps
# live ones; announce runs it opportunistically.
sdir=$(echo 's7 %{(call-with-output-file "'"$tmp"'/sd" (lambda (p) (display (kak-session-dir) p)))}' | "$kak" -p "$S"; sleep 0.3; cat "$tmp/sd")
: > "$sdir/kmacs-ghost-$$.kmacs"   # a registry file for a session that never was
echo 's7 %{(call-with-output-file "'"$tmp"'/reap" (lambda (p) (write (kak-workspace-reap) p)))}' | "$kak" -p "$S"
sleep 0.4
if [ ! -e "$sdir/kmacs-ghost-$$.kmacs" ] && [ -e "$sdir/$S.kmacs" ]; then
    echo "  ok: reap removes the dead session's registry file, keeps the live one"
else echo "  FAIL: reap: ghost=$([ -e "$sdir/kmacs-ghost-$$.kmacs" ] && echo present || echo gone) live=$([ -e "$sdir/$S.kmacs" ] && echo present || echo gone)"; fails=$((fails + 1)); fi

# 11. shared register bank: multi-value register crosses sessions
S3="kmacs-p1c-$$"
"$kak" -d -s "$S3" & kakpid3=$!
sleep 0.7
echo 's7 %{(begin (kak-set-register "a" (list "one" "two" "three")) (kmacs--run-command "kmacs-reg-push" (list "fleet-x" "a")))}' | "$kak" -p "$S"
sleep 0.4
echo 's7 %{(begin (kak-set-register "b" (kak-shared-reg-get "fleet-x")) (call-with-output-file "'"$tmp"'/shreg" (lambda (p) (write (kak-register "b") p))))}' | "$kak" -p "$S3"
sleep 0.4
assert_eq "shared register bank across sessions" '("one" "two" "three")' "$(cat "$tmp/shreg" 2>/dev/null)"
echo "kill!" | "$kak" -p "$S3"; sleep 0.3; kill "$kakpid3" 2>/dev/null

# 12. wire fetch of the tool schemas via the scheme-defined kmacs-tools command
echo "kmacs-tools $tmp/tools2" | "$kak" -p "$S"
sleep 0.4
wire_check=$(python3 -c "
import json
tools = json.load(open('$tmp/tools2'))
names = [t['name'] for t in tools]
assert 'kak_exec' in names
assert 'kak_shared_reg_set' in names  # extension-declared sig projects too
print('valid')" 2>&1)
assert_eq "kmacs-tools wire fetch" "valid" "$wire_check"

# 13. workspace resolution chain: auto git resolve at startup, explicit
# provider blocking re-resolution, bare fallback for non-repo dirs
mkdir -p "$tmp/repo/.git" "$tmp/repo/sub" "$tmp/plain"
S4="kmacs-p1d-$$"
(cd "$tmp/repo/sub" && "$kak" -d -s "$S4") & kakpid4=$!
sleep 0.9
echo 's7 %{(call-with-output-file "'"$tmp"'/ws-git" (lambda (p) (write (list (kak-workspace-roots) (kak-workspace-meta-get "provider") (kak-workspace-resolve "'"$tmp"'/plain") (kak-workspace-roots)) p)))}' | "$kak" -p "$S4"
sleep 0.4
assert_eq "git auto-resolve + explicit blocks re-resolve" \
    '(("'"$tmp"'/repo") "git" "explicit" ("'"$tmp"'/repo"))' \
    "$(cat "$tmp/ws-git" 2>/dev/null)"
echo "kill!" | "$kak" -p "$S4"; sleep 0.3; kill "$kakpid4" 2>/dev/null
S5="kmacs-p1e-$$"
(cd "$tmp/plain" && "$kak" -d -s "$S5") & kakpid5=$!
sleep 0.9
echo 's7 %{(call-with-output-file "'"$tmp"'/ws-bare" (lambda (p) (write (list (kak-workspace-roots) (kak-workspace-meta-get "provider")) p)))}' | "$kak" -p "$S5"
sleep 0.4
assert_eq "bare fallback for non-repo dir" \
    '(("'"$tmp"'/plain") "bare")' \
    "$(cat "$tmp/ws-bare" 2>/dev/null)"
echo "kill!" | "$kak" -p "$S5"; sleep 0.3; kill "$kakpid5" 2>/dev/null

# 14. workspace model: roots, metadata, longest-prefix resolution
echo 's7 %{(begin
  (kak-workspace-set-id "task-1234")
  (kak-workspace-add-root "/w/frontend")
  (kak-workspace-add-root "/w/frontend/vendor")
  (kak-workspace-add-root "/w/backend")
  (kak-workspace-meta-set "ticket" "JIRA-42")
  (call-with-output-file "'"$tmp"'/ws" (lambda (p)
    (write (list (kak-workspace-id)
                 (kak-root-of "/w/frontend/vendor/lib/a.ts")
                 (kak-root-of "/w/frontends/evil.ts")
                 (kak-root-of "/w/backend/app.py")
                 (kak-workspace-meta-get "ticket")) p))))}' | "$kak" -p "$S"
sleep 0.4
assert_eq "workspace roots + metadata + longest-prefix resolution" \
    '("task-1234" "/w/frontend/vendor" #f "/w/backend" "JIRA-42")' \
    "$(cat "$tmp/ws" 2>/dev/null)"

# 15. capability profiles: injected worlds. Granted primitives work; every
# escape vector (ambient file IO, system, reflection, rootlet, eval) and
# ungranted primitive is denied with a structured error and leaves no trace.
cat > "$tmp/capprobe.scm" <<'SCM'
(define probes
  (list "(+ 1 2)"                                        ; pure: allowed
        "(call-with-output-file \"/tmp/kmpwnA\" (lambda (p) p))" ; ambient IO
        "(system \"touch /tmp/kmpwnB\")"                  ; process
        "((symbol->value 'system) \"touch /tmp/kmpwnC\")" ; reflection escape
        "(eval-string \"1\" (rootlet))"                   ; rootlet escape
        "(kak-exec \"nop\")"))                            ; ungranted primitive
(call-with-output-file "@OUT@"
  (lambda (p)
    (for-each (lambda (e) (display (kak-eval-capability "readonly" e) p) (newline p)) probes)))
SCM
sed -i "s|@OUT@|$tmp/capout|" "$tmp/capprobe.scm"
echo 's7 %{(load "'"$tmp"'/capprobe.scm")}' | "$kak" -p "$S"
sleep 0.5
capout=$(cat "$tmp/capout" 2>/dev/null)
denied=$(echo "$capout" | grep -c "capability-denied")
first=$(echo "$capout" | head -1)
if [ "$first" = "3" ] && [ "$denied" -eq 5 ] && [ ! -e /tmp/kmpwnA ] && [ ! -e /tmp/kmpwnB ] && [ ! -e /tmp/kmpwnC ]; then
    echo "  ok: capability world — pure allowed, 5 escape vectors denied, no side effects"
else
    echo "  FAIL: capability world: first=[$first] denied=$denied pwn=$(ls /tmp/kmpwn* 2>/dev/null)"; fails=$((fails + 1))
fi
rm -f /tmp/kmpwnA /tmp/kmpwnB /tmp/kmpwnC

# 15b. confused-deputy regression: a rootlet extension helper (git-run) runs
# in its definition env where the real primitives live, so confined code that
# can merely NAME it would escalate. The allowlist sweep shadows every
# non-granted rootlet procedure; assert git-run is denied and cannot shell out,
# while syntax, safe-base, and granted primitives still work under readonly.
echo 's7 %{(kak-eval-capability "readonly" "(git-run \"status; touch /tmp/km-deputy-pwn\")")}' | "$kak" -p "$S"
sleep 0.4
deputy=$(echo 's7 %{(call-with-output-file "'"$tmp"'/deputy" (lambda (p) (display (list (kak-eval-capability "readonly" "(git-run \"status\")") (kak-eval-capability "readonly" "(if (> 3 2) (map (lambda (x) (* x x)) (list 1 2 3)) (quote no))")) p)))}' | "$kak" -p "$S"; sleep 0.4; cat "$tmp/deputy" 2>/dev/null)
if [ ! -e /tmp/km-deputy-pwn ] && [ "$deputy" = '("error capability-denied: git-run is not granted to this capability profile" "(1 4 9)")' ]; then
    echo "  ok: confused-deputy closed — rootlet helper denied, syntax+safe-base intact"
else
    echo "  FAIL: confused deputy: pwn=$([ -e /tmp/km-deputy-pwn ] && echo yes) out=[$deputy]"; fails=$((fails + 1))
fi
rm -f /tmp/km-deputy-pwn

# 16. workspace switcher (§9.6 reference extension): enumerate sessions from
# the registry, build picker items, and confirm selecting one drives the
# (pluggable) window provider with the right session
echo 's7 %{(kak-workspace-announce "ws-alpha")}' | "$kak" -p "$S"
S6="kmacs-p1f-$$"
"$kak" -d -s "$S6" & kakpid6=$!
sleep 0.7
echo 's7 %{(kak-workspace-announce "ws-beta")}' | "$kak" -p "$S6"
sleep 0.3
# override the window provider to record the switch target, then pick the
# item whose label mentions the second session
cat > "$tmp/switch.scm" <<SCM
(kak-set-window-provider
 (lambda (session)
   (call-with-output-file "$tmp/switched" (lambda (p) (display session p)))))
(let* ((items (kmacs--switcher-items))
       (target (let find ((its items))
                 (cond ((null? its) #f)
                       ((string-position "$S6" (car (car its))) (car its))
                       (else (find (cdr its)))))))
  (call-with-output-file "$tmp/switch-labels"
    (lambda (p) (write (map car items) p)))
  (when target ((cadr target))))
SCM
echo 's7 %{(load "'"$tmp"'/switch.scm")}' | "$kak" -p "$S"
sleep 0.4
labels=$(cat "$tmp/switch-labels" 2>/dev/null)
switched=$(cat "$tmp/switched" 2>/dev/null)
case "$labels" in *ws-alpha*) a=1 ;; *) a=0 ;; esac
case "$labels" in *ws-beta*) b=1 ;; *) b=0 ;; esac
if [ "$a" = 1 ] && [ "$b" = 1 ] && [ "$switched" = "$S6" ]; then
    echo "  ok: switcher lists registry workspaces and drives provider -> $switched"
else
    echo "  FAIL: switcher: labels=[$labels] switched=[$switched]"; fails=$((fails + 1))
fi
echo "kill!" | "$kak" -p "$S6"; sleep 0.3; kill "$kakpid6" 2>/dev/null

# 17. capability bound to client identity: a confined client's s7 evals are
# scoped automatically; a trusted (unassigned) client keeps full power
"$kak" -c "$S" -ui dummy -e "rename-client agent" >/dev/null 2>&1 & cpid6=$!
sleep 0.7
echo 's7 %{(kak-set-client-capability "agent" "readonly")}' | "$kak" -p "$S"
sleep 0.3
# the agent client evaluates through the plain s7 command -> auto-scoped
echo 'evaluate-commands -client agent %{ s7 %{(system "touch /tmp/km-agent-pwn")} }' | "$kak" -p "$S"
sleep 0.4
# a trusted p-connection (no client) keeps full power
echo 's7 %{(kak-exec "echo -to-file '"$tmp"'/trusted -- ok")}' | "$kak" -p "$S"
sleep 0.4
if [ ! -e /tmp/km-agent-pwn ] && [ "$(cat "$tmp/trusted" 2>/dev/null)" = "ok" ]; then
    echo "  ok: capability bound to client — agent confined, trusted client full"
else
    echo "  FAIL: client capability binding: pwn=$([ -e /tmp/km-agent-pwn ] && echo yes) trusted=[$(cat "$tmp/trusted" 2>/dev/null)]"; fails=$((fails + 1))
fi
rm -f /tmp/km-agent-pwn
kill "$cpid6" 2>/dev/null

# 18. git.scm (Magit test): branch + parsed status from a real repo
gitrepo="$tmp/gitrepo"
mkdir -p "$gitrepo"
( cd "$gitrepo" && git init -q -b main && git config user.email t@t && git config user.name t \
  && echo hello > tracked.txt && git add tracked.txt && git commit -qm init \
  && echo changed >> tracked.txt && echo new > untracked.txt )
S7name="kmacs-p1g-$$"
( cd "$gitrepo" && "$kak" -d -s "$S7name" ) & kakpid7=$!
sleep 0.9
echo 's7 %{(call-with-output-file "'"$tmp"'/git" (lambda (p)
  (write (list (git-current-branch) (git-status-entries)) p)))}' | "$kak" -p "$S7name"
sleep 0.4
gitout=$(cat "$tmp/git" 2>/dev/null)
case "$gitout" in
    '("main"'*'" M" "tracked.txt"'*'"??" "untracked.txt"'*)
        echo "  ok: git.scm — branch + parsed status from real repo" ;;
    *) echo "  FAIL: git.scm: [$gitout]"; fails=$((fails + 1)) ;;
esac
echo "kill!" | "$kak" -p "$S7name"; sleep 0.3; kill "$kakpid7" 2>/dev/null

# 19. interactive git-status: stage the file under the cursor
S8name="kmacs-p1h-$$"
( cd "$gitrepo" && "$kak" -d -s "$S8name" ) & kakpid8=$!
sleep 0.9
( cd "$gitrepo" && "$kak" -c "$S8name" -ui dummy -e "rename-client gclient" ) >/dev/null 2>&1 & cpid8=$!
sleep 0.7
# open status, move cursor to the first entry line (header is 2 lines), stage it
echo 'evaluate-commands -client gclient %{ git-status; execute-keys %{2j}; git-status-stage }' | "$kak" -p "$S8name"
sleep 0.6
echo 's7 %{(call-with-output-file "'"$tmp"'/gitstage" (lambda (p) (write (git-status-entries) p)))}' | "$kak" -p "$S8name"
sleep 0.4
stageout=$(cat "$tmp/gitstage" 2>/dev/null)
# tracked.txt was " M" (unstaged); after staging it becomes "M " (staged)
case "$stageout" in
    *'"M " "tracked.txt"'*) echo "  ok: interactive git-status staged file under cursor" ;;
    *) echo "  FAIL: git-status-stage: [$stageout]"; fails=$((fails + 1)) ;;
esac
echo "kill!" | "$kak" -p "$S8name"; sleep 0.3; kill "$cpid8" "$kakpid8" 2>/dev/null

# 20. tree-sitter structural syntax (DESIGN §7.1/§8.2): parse a C buffer, query
# it, and — the payoff — set selections from the syntax tree. Everything runs
# in one connection so the edited buffer is the context's current buffer.
cat > "$tmp/sample.c" <<'CSRC'
int add(int a, int b) { return a + b; }

void greet(void) {
    puts("hi");
}
CSRC
printf '%s\n' "edit $tmp/sample.c
s7 %{(call-with-output-file \"$tmp/ts-langs\" (lambda (p) (write (kak-ts-languages) p)))}
s7 %{(call-with-output-file \"$tmp/ts-parse\" (lambda (p) (display (kak-ts-parse \"c\") p)))}
s7 %{(call-with-output-file \"$tmp/ts-query\" (lambda (p) (write (kak-ts-query \"c\" \"(function_definition) @f\") p)))}
s7 %{(kak-ts-select \"c\" \"(function_definition) @f\")}
s7 %{(call-with-output-file \"$tmp/ts-fns\" (lambda (p) (write (length (kak-selections)) p)))}
s7 %{(kak-ts-select \"c\" \"(parameter_declaration) @p\")}
s7 %{(call-with-output-file \"$tmp/ts-params\" (lambda (p) (write (kak-selections) p)))}
" | "$kak" -p "$S"
sleep 0.6
case "$(cat "$tmp/ts-langs" 2>/dev/null)" in *'"c"'*) echo "  ok: kak-ts-languages lists c" ;;
    *) echo "  FAIL: ts-languages: [$(cat "$tmp/ts-langs" 2>/dev/null)]"; fails=$((fails + 1)) ;; esac
assert_eq "kak-ts-parse root node" "translation_unit" "$(cat "$tmp/ts-parse" 2>/dev/null)"
assert_eq "kak-ts-query captures function_definitions" \
    '(("function_definition" 0 0 0 39) ("function_definition" 2 0 4 1))' \
    "$(cat "$tmp/ts-query" 2>/dev/null)"
assert_eq "kak-ts-select selects all function bodies" "2" "$(cat "$tmp/ts-fns" 2>/dev/null)"
# selections x syntax trees: "select all parameters" — the Kakoune-native prize
assert_eq "kak-ts-select selects call parameters" \
    '("int a" "int b" "void")' "$(cat "$tmp/ts-params" 2>/dev/null)"

# 21. structural text objects: the expand ladder (each call climbs the tree),
# children (the inverse), and node-at. select is 1-based line.col; nodes 0-based.
printf '%s\n' "edit $tmp/sample.c
select 1.32,1.36
s7 %{(kak-ts-expand \"c\")}
s7 %{(call-with-output-file \"$tmp/ts-x1\" (lambda (p) (write (kak-selections) p)))}
s7 %{(kak-ts-expand \"c\")}
s7 %{(call-with-output-file \"$tmp/ts-x2\" (lambda (p) (write (kak-selections) p)))}
s7 %{(kak-ts-expand \"c\")}
s7 %{(call-with-output-file \"$tmp/ts-x3\" (lambda (p) (write (kak-selections) p)))}
s7 %{(kak-ts-children \"c\")}
s7 %{(call-with-output-file \"$tmp/ts-kids\" (lambda (p) (write (kak-selections) p)))}
s7 %{(call-with-output-file \"$tmp/ts-nodeat\" (lambda (p) (write (kak-ts-node-at \"c\" 0 31) p)))}
" | "$kak" -p "$S"
sleep 0.6
assert_eq "ts-expand: expression -> statement" '("return a + b;")' "$(cat "$tmp/ts-x1" 2>/dev/null)"
assert_eq "ts-expand: statement -> block" '("{ return a + b; }")' "$(cat "$tmp/ts-x2" 2>/dev/null)"
assert_eq "ts-expand: block -> function" '("int add(int a, int b) { return a + b; }")' "$(cat "$tmp/ts-x3" 2>/dev/null)"
assert_eq "ts-children: function -> its named parts" \
    '("int" "add(int a, int b)" "{ return a + b; }")' "$(cat "$tmp/ts-kids" 2>/dev/null)"
assert_eq "kak-ts-node-at finds innermost named node" \
    '("identifier" 0 31 0 32)' "$(cat "$tmp/ts-nodeat" 2>/dev/null)"

# 22. ts-objects.scm extension: grammar inferred from the buffer's filetype,
# so the interactive commands need no explicit lang
printf '%s\n' "edit $tmp/sample.c
set-option buffer filetype c
select 1.32,1.36
ts-expand
s7 %{(call-with-output-file \"$tmp/ts-cmd\" (lambda (p) (write (kak-selections) p)))}
ts-select %{(parameter_declaration) @p}
s7 %{(call-with-output-file \"$tmp/ts-cmdsel\" (lambda (p) (write (kak-selections) p)))}
" | "$kak" -p "$S"
sleep 0.6
assert_eq "ts-expand command infers grammar from filetype" \
    '("return a + b;")' "$(cat "$tmp/ts-cmd" 2>/dev/null)"
assert_eq "ts-select command infers grammar from filetype" \
    '("int a" "int b" "void")' "$(cat "$tmp/ts-cmdsel" 2>/dev/null)"

# 23. tree-sitter highlighting (§8.4: scheme configures, core renders) — on a
# dedicated -n server so kakoune's stock regex highlighters and default faces
# cannot load: every styled atom below is attributable to the tree-sitter
# highlighter alone (undefined faces like `function` double as negative
# controls, skipped gracefully). Auto-enabled by the filetype hook in
# ts-highlight.scm; then the config is swapped live mid-session and an edit
# forces a redraw, asserting the next draw restyles (the live/late-bound bar
# holds for the render pipeline).
S9="kmacs-p1i-$$"
"$kak" -n -d -s "$S9" & kakpid9=$!
sleep 0.8
printf '%s\n' 'face global keyword red
face global type green
face global string blue
face global docstring yellow' | "$kak" -p "$S9"
( sleep 1.5
  echo 's7 %{(kak-ts-set-highlighting "c" "(primitive_type) @k" (list "k=docstring"))}' | "$kak" -p "$S9"
  sleep 0.6
  echo 'evaluate-commands -client client0 %{ execute-keys %{o// x<esc>} }' | "$kak" -p "$S9"
  sleep 0.8 ) &
sleep 4 | "$kak" -c "$S9" -ui json -e "edit $tmp/sample.c; set-option buffer filetype c" \
    > "$tmp/draw.jsonl" 2>/dev/null
hl_check=$(python3 - "$tmp/draw.jsonl" <<'PY'
import json, sys
draws = []
for line in open(sys.argv[1]):
    line = line.strip()
    if not line: continue
    try: m = json.loads(line)
    except json.JSONDecodeError: continue
    if m.get("method") != "draw": continue
    draws.append([(a.get("contents",""), a.get("face",{}).get("fg",""))
                  for dl in m["params"][0] for a in dl])
assert len(draws) >= 2, "expected an initial draw and a post-swap draw"
first, last = draws[0], draws[-1]
def has(d, text, fg): return any(c == text and f == fg for c, f in d)
assert has(first, "return", "red"), "keyword face not applied"
assert has(first, "int", "green") or has(first, "nt", "green"), "type face not applied"
assert has(first, '"hi"', "blue"), "string face not applied"
assert has(last, "int", "yellow") or has(last, "nt", "yellow"), "live query swap not rendered"
assert not any(c == "return" and f == "red" for c, f in last), "old query still active after swap"
print("highlighted+live")
PY
)
assert_eq "tree-sitter highlighting renders + live query swap restyles" "highlighted+live" "$hl_check"
echo "kill!" | "$kak" -p "$S9"; sleep 0.3; kill "$kakpid9" 2>/dev/null

# 23b. incremental reparse equivalence (§7.1): after a live edit (which takes
# the incremental ts_tree_edit path), highlighting must be byte-identical to a
# full parse of the same final text. Session A edits live (incremental) via
# kak-apply-transaction; session B opens the identical final content fresh
# (full parse). The two rendered token streams must match — a mismatch would
# mean the incremental edit descriptor corrupted subtree reuse.
faces='face global keyword red
face global type green
face global string blue'
printf 'int x;\n' > "$tmp/inc.c"
printf 'int x;\nconst char *s = "hi";\n' > "$tmp/full.c"
extract='
import json, sys
draws=[]
for line in open(sys.argv[1]):
    line=line.strip()
    if not line: continue
    try: m=json.loads(line)
    except json.JSONDecodeError: continue
    if m.get("method")!="draw": continue
    draws.append([(a.get("contents",""),a.get("face",{}).get("fg","")) for dl in m["params"][0] for a in dl])
d=draws[-1] if draws else []
# compare only the highlighted tokens (mapped faces), not unstyled whitespace
# or cursor atoms, whose display segmentation differs between full/incremental
palette={"red","green","blue"}
print(json.dumps([p for p in d if p[1] in palette]))
'
# session A: open initial, then edit live -> incremental reparse
SA="kmacs-p1inc-a-$$"; "$kak" -n -d -s "$SA" & incA=$!
sleep 0.8
printf '%s\n' "$faces" | "$kak" -p "$SA"
( sleep 1.4
  echo 'evaluate-commands -client client0 %{ s7 %{(kak-apply-transaction "a" (kak-buffer-version) (list (list 1 0 1 0 "const char *s = \"hi\";\n")))} }' | "$kak" -p "$SA"
  sleep 0.8 ) &
sleep 3 | "$kak" -c "$SA" -ui json -e "edit $tmp/inc.c; set-option buffer filetype c" > "$tmp/incA.jsonl" 2>/dev/null
# session B: open the identical final content -> full parse
SB="kmacs-p1inc-b-$$"; "$kak" -n -d -s "$SB" & incB=$!
sleep 0.8
printf '%s\n' "$faces" | "$kak" -p "$SB"
sleep 2 | "$kak" -c "$SB" -ui json -e "edit $tmp/full.c; set-option buffer filetype c" > "$tmp/incB.jsonl" 2>/dev/null
a_tokens=$(python3 -c "$extract" "$tmp/incA.jsonl")
b_tokens=$(python3 -c "$extract" "$tmp/incB.jsonl")
if [ "$a_tokens" = "$b_tokens" ] && printf '%s' "$a_tokens" | grep -q '"const", "red"' && printf '%s' "$a_tokens" | grep -q '"\\"hi\\"", "blue"'; then
    echo "  ok: incremental reparse == full parse after a live edit"
else
    echo "  FAIL: incremental != full"; echo "    A: $a_tokens"; echo "    B: $b_tokens"; fails=$((fails + 1))
fi
echo "kill!" | "$kak" -p "$SA"; echo "kill!" | "$kak" -p "$SB"; sleep 0.3; kill "$incA" "$incB" 2>/dev/null

# 24. second grammar: scheme — the dogfood. The expand ladder works on scheme
# code, and the editor structurally queries ITS OWN stock extension, finding
# the "ts-expand" command name inside the file that defines it.
printf '(define (double x) (* 2 x))\n' > "$tmp/sample.scm"
printf '%s\n' "edit $tmp/sample.scm
select 1.23,1.23
s7 %{(kak-ts-expand \"scheme\")}
s7 %{(call-with-output-file \"$tmp/scm-x1\" (lambda (p) (write (kak-selections) p)))}
s7 %{(kak-ts-expand \"scheme\")}
s7 %{(call-with-output-file \"$tmp/scm-x2\" (lambda (p) (write (kak-selections) p)))}
edit $KMACS_RUNTIME/ts-objects.scm
s7 %{(kak-ts-select \"scheme\" \"(string) @s\")}
s7 %{(call-with-output-file \"$tmp/scm-dog\" (lambda (p) (write (kak-selections) p)))}
" | "$kak" -p "$S"
sleep 0.6
assert_eq "scheme expand: number -> call" '("(* 2 x)")' "$(cat "$tmp/scm-x1" 2>/dev/null)"
assert_eq "scheme expand: call -> define form" '("(define (double x) (* 2 x))")' "$(cat "$tmp/scm-x2" 2>/dev/null)"
case "$(cat "$tmp/scm-dog" 2>/dev/null)" in
    *ts-expand*) echo "  ok: dogfood — editor structurally queries its own extension" ;;
    *) echo "  FAIL: dogfood query: [$(cat "$tmp/scm-dog" 2>/dev/null | head -c 120)]"; fails=$((fails + 1)) ;;
esac

# 25. agent roster (§4.1 agents-as-citizens): agents announce presence/status
# into in-memory session state, visible across connections; a human client can
# steer to an agent's announced location. Announce on one -p connection, read
# from another (shared server state), then jump a client to the agent.
printf 'int main(void) { return 0; }\n' > "$tmp/agentbuf.c"
printf '%s\n' 's7 %{(begin
  (kak-agent-announce "claude-a" (list (cons "profile" "editor") (cons "status" "working")))
  (kak-agent-set "claude-a" "buffer" "'"$tmp"'/agentbuf.c")
  (kak-agent-set "claude-a" "line" "1")
  (kak-agent-announce "claude-b" (list (cons "profile" "readonly") (cons "status" "idle"))))}' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(call-with-output-file "'"$tmp"'/roster" (lambda (p) (write (list (map car (kak-agents)) (kak-agent-field "claude-a" "status") (kak-agent-field "claude-b" "profile")) p)))}' | "$kak" -p "$S"
sleep 0.3
assert_eq "agent roster visible across connections" \
    '(("claude-a" "claude-b") "working" "readonly")' "$(cat "$tmp/roster" 2>/dev/null)"
# steer a human client to claude-a's announced location
"$kak" -c "$S" -ui dummy -e "rename-client obs; edit! $tmp/otherbuf" >/dev/null 2>&1 & cpidA=$!
sleep 0.7
echo 's7 %{(kak-agent-goto "claude-a" "obs")}' | "$kak" -p "$S"
sleep 0.4
echo 'evaluate-commands -client obs %{ echo -to-file '"$tmp"'/agentsteer -- %val{bufname} }' | "$kak" -p "$S"
sleep 0.3
assert_eq "human steers to agent's announced location" "$tmp/agentbuf.c" "$(cat "$tmp/agentsteer" 2>/dev/null)"
# forget drops it from the roster
echo 's7 %{(begin (kak-agent-forget "claude-b") (call-with-output-file "'"$tmp"'/roster2" (lambda (p) (write (map car (kak-agents)) p))))}' | "$kak" -p "$S"
sleep 0.3
assert_eq "agent-forget drops it from the roster" '("claude-a")' "$(cat "$tmp/roster2" 2>/dev/null)"
kill "$cpidA" 2>/dev/null

# 26. genuine client + follow mode (§4.1 full citizenship): a headless agent
# attaches as a real named client (dummy UI), appears in the NATIVE client
# list, and publishes its own live cursor via kak-agent-sync run in its own
# context; a human then follows to the agent's real viewport.
seq 1 30 | sed 's/^/line-/' > "$tmp/code.txt"
"$kak" -c "$S" -ui dummy -e "rename-client claude-x; edit $tmp/code.txt; execute-keys 15gx" >/dev/null 2>&1 & agpid=$!
sleep 0.8
echo 'echo -to-file '"$tmp"'/nclients %val{client_list}' | "$kak" -p "$S"
sleep 0.2
case "$(cat "$tmp/nclients" 2>/dev/null)" in
    *claude-x*) echo "  ok: headless agent appears in the native client list" ;;
    *) echo "  FAIL: native client list: [$(cat "$tmp/nclients" 2>/dev/null)]"; fails=$((fails + 1)) ;;
esac
# agent self-syncs its live location from its own client context
echo 'evaluate-commands -client claude-x %{ s7 %{(kak-agent-sync "claude-x")} }' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(call-with-output-file "'"$tmp"'/synced" (lambda (p) (write (list (kak-agent-field "claude-x" "buffer") (kak-agent-field "claude-x" "line")) p)))}' | "$kak" -p "$S"
sleep 0.3
assert_eq "agent self-syncs its live cursor to the roster" \
    '("'"$tmp"'/code.txt" "15")' "$(cat "$tmp/synced" 2>/dev/null)"
# a human follows to the agent's live viewport
"$kak" -c "$S" -ui dummy -e "rename-client watcher; edit! $tmp/nothing" >/dev/null 2>&1 & wpid=$!
sleep 0.7
echo 's7 %{(kak-agent-goto "claude-x" "watcher")}' | "$kak" -p "$S"
sleep 0.4
echo 'evaluate-commands -client watcher %{ echo -to-file '"$tmp"'/followed -- %val{bufname} %val{cursor_line} }' | "$kak" -p "$S"
sleep 0.3
assert_eq "human follows to the agent's live location" "$tmp/code.txt 15" "$(cat "$tmp/followed" 2>/dev/null)"
kill "$agpid" "$wpid" 2>/dev/null

# 26b. continuous follow: kak-agent-autosync installs a window-scoped NormalIdle
# hook so the agent republishes its cursor on every idle — the roster location
# stays live with no manual sync. Move the agent's cursor and confirm the
# roster updates on its own.
seq 1 40 | sed 's/^/ln-/' > "$tmp/auto.txt"  # fresh buffer (no inherited cursor)
"$kak" -c "$S" -ui dummy -e "rename-client claude-y; edit $tmp/auto.txt" >/dev/null 2>&1 & aypid=$!
sleep 0.7
echo 'evaluate-commands -client claude-y %{ s7 %{(kak-agent-autosync "claude-y")} }' | "$kak" -p "$S"
sleep 0.3
echo 's7 %{(call-with-output-file "'"$tmp"'/auto1" (lambda (p) (write (kak-agent-field "claude-y" "line") p)))}' | "$kak" -p "$S"
sleep 0.2
# move the cursor with NO manual sync; the idle hook must auto-publish
echo 'evaluate-commands -client claude-y %{ execute-keys 22g }' | "$kak" -p "$S"
sleep 0.6
echo 's7 %{(call-with-output-file "'"$tmp"'/auto2" (lambda (p) (write (kak-agent-field "claude-y" "line") p)))}' | "$kak" -p "$S"
sleep 0.3
assert_eq "autosync publishes initial location" '"1"' "$(cat "$tmp/auto1" 2>/dev/null)"
assert_eq "autosync republishes cursor on idle (no manual sync)" '"22"' "$(cat "$tmp/auto2" 2>/dev/null)"
kill "$aypid" 2>/dev/null

# 27. the session reply channel (§7.3): the editor replies to a client over a
# real stream via kak-reply-send. A python listener on a unix socket gets a
# large payload back (proving streaming, not a one-shot write), with no
# polling and no temp file.
reply_check=$(python3 - "$tmp/rc.sock" "$kak" "$S" <<'PY'
import socket, subprocess, sys
sock, kak, S = sys.argv[1:4]
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock); srv.listen(1); srv.settimeout(5)
prog = '(kak-reply-send "%s" (make-string 100000 #\\z))' % sock
subprocess.run([kak, "-p", S], input=('s7 %%{%s}' % prog).encode())
try:
    conn, _ = srv.accept()
except socket.timeout:
    print("timeout"); sys.exit()
data = b""
with conn:
    while True:
        b = conn.recv(65536)
        if not b: break
        data += b
print("ok" if len(data) == 100000 and set(data) == {ord("z")} else "bad:%d" % len(data))
PY
)
assert_eq "reply channel streams a large payload over a socket" "ok" "$reply_check"

# 28. transactional edits with authorship + optimistic concurrency (§4.3/§8.1):
# an authored atomic multi-edit advances the version and is logged with its
# deltas; a second edit computed against a now-stale base version is rejected,
# the core protecting agents from the read-reason-edit staleness race. All in
# one connection so the operations share the tx.txt buffer context.
printf 'alpha\nbeta\ngamma\n' > "$tmp/tx.txt"
printf '%s\n' "edit $tmp/tx.txt
s7 %{(call-with-output-file \"$tmp/tx-v0\" (lambda (p) (write (kak-buffer-version) p)))}
s7 %{(call-with-output-file \"$tmp/tx-apply\" (lambda (p)
  (write (kak-apply-transaction \"claude\" (kak-buffer-version)
           (list (list 0 0 0 5 \"AAA\") (list 2 0 2 5 \"GGG\"))) p)))}
s7 %{(call-with-output-file \"$tmp/tx-text\" (lambda (p) (display (kak-buffer-text) p)))}
s7 %{(call-with-output-file \"$tmp/tx-log\" (lambda (p)
  (let loop ((l (kak-transactions 0)))
    (cond ((null? l) (write '(none) p))
          ((equal? (caar l) \"claude\")
           (write (list (caar l) (length (list-ref (car l) 4))) p))
          (else (loop (cdr l)))))))}
s7 %{(begin
  (define stale (kak-buffer-version))
  (kak-apply-transaction \"agentA\" stale (list (list 1 0 1 4 \"BBB\")))
  (call-with-output-file \"$tmp/tx-reject\" (lambda (p)
    (display (catch #t
      (lambda () (kak-apply-transaction \"agentB\" stale (list (list 0 0 0 3 \"Z\"))) \"APPLIED\")
      (lambda (t i) \"REJECTED\")) p)))
  (call-with-output-file \"$tmp/tx-final\" (lambda (p) (display (kak-buffer-text) p))))}
" | "$kak" -p "$S"
sleep 0.6
# multi-edit applied atomically (both ends changed, middle intact)
assert_eq "authored atomic multi-edit applied" "$(printf 'AAA\nbeta\nGGG\n')" "$(cat "$tmp/tx-text" 2>/dev/null)"
# version advanced past v0 (each replace = erase+insert)
v0=$(cat "$tmp/tx-v0" 2>/dev/null); vn=$(cat "$tmp/tx-apply" 2>/dev/null)
if [ -n "$v0" ] && [ -n "$vn" ] && [ "$vn" -gt "$v0" ]; then
    echo "  ok: buffer version advanced $v0 -> $vn"
else echo "  FAIL: version: v0=$v0 vn=$vn"; fails=$((fails + 1)); fi
# logged with author and its deltas (2 edits x erase+insert = 4 deltas)
assert_eq "transaction logged with author and deltas" '("claude" 4)' "$(cat "$tmp/tx-log" 2>/dev/null)"
# the staleness race: agentB's edit against a now-stale base version is rejected
assert_eq "stale-base edit rejected (agent staleness race)" "REJECTED" "$(cat "$tmp/tx-reject" 2>/dev/null)"
# agentA's edit landed; agentB's rejected edit left no trace
assert_eq "rejected edit had no effect" "$(printf 'AAA\nBBB\nGGG\n')" "$(cat "$tmp/tx-final" 2>/dev/null)"

# 28b. rebase (§8.1): where apply REJECTS a stale edit, rebase REPLAYS it —
# forward-mapping the edit's coordinates through the intervening changes so it
# lands correctly. A truly overlapping edit is still rejected as a conflict.
printf 'L0\nL1\nTARGET\n' > "$tmp/rb.txt"
printf '%s\n' "edit $tmp/rb.txt
s7 %{(begin
  (define V (kak-buffer-version))
  (kak-apply-transaction \"other\" V (list (list 0 0 0 0 \"NEW\n\")))
  (call-with-output-file \"$tmp/rb-reject\" (lambda (p)
    (display (catch #t (lambda () (kak-apply-transaction \"agent\" V (list (list 2 0 2 6 \"DONE\"))) \"APPLIED\")
                      (lambda (t i) \"REJECTED\")) p)))
  (kak-rebase-transaction \"agent\" V (list (list 2 0 2 6 \"DONE\")))
  (call-with-output-file \"$tmp/rb-text\" (lambda (p) (display (kak-buffer-text) p))))}
" | "$kak" -p "$S"
sleep 0.5
assert_eq "stale edit rejected by apply" "REJECTED" "$(cat "$tmp/rb-reject" 2>/dev/null)"
# rebase forward-mapped the line-2 edit to line 3 (a line was inserted at top)
assert_eq "rebase replays a stale edit onto the shifted buffer" \
    "$(printf 'NEW\nL0\nL1\nDONE\n')" "$(cat "$tmp/rb-text" 2>/dev/null)"
printf 'ONLY\n' > "$tmp/rc.txt"
printf '%s\n' "edit $tmp/rc.txt
s7 %{(begin
  (define V (kak-buffer-version))
  (kak-apply-transaction \"other\" V (list (list 0 0 0 4 \"CHANGED\")))
  (call-with-output-file \"$tmp/rb-conflict\" (lambda (p)
    (display (catch #t (lambda () (kak-rebase-transaction \"agent\" V (list (list 0 0 0 4 \"MINE\"))) \"APPLIED\")
                      (lambda (t i) \"CONFLICT\")) p)))
  (call-with-output-file \"$tmp/rb-ctext\" (lambda (p) (display (kak-buffer-text) p))))}
" | "$kak" -p "$S"
sleep 0.5
assert_eq "rebase rejects a genuine conflict" "CONFLICT" "$(cat "$tmp/rb-conflict" 2>/dev/null)"
assert_eq "conflicting rebase left no trace" "CHANGED" "$(cat "$tmp/rb-ctext" 2>/dev/null | tr -d '\n')"

# 29. cross-file atomic changeset (§9.2, the cross-repo-rename payoff): one
# authored edit spanning two buffers, all-or-nothing. Every base version is
# validated before anything is applied, so one stale part rejects the whole
# changeset with BOTH buffers untouched.
printf 'frontend old\n' > "$tmp/cs-a.txt"
printf 'backend old\n' > "$tmp/cs-b.txt"
printf '%s\n' "edit $tmp/cs-a.txt
edit $tmp/cs-b.txt" | "$kak" -p "$S"
sleep 0.3
printf '%s\n' "s7 %{(kak-apply-changeset \"refactor\"
    (list (list \"$tmp/cs-a.txt\" #f (list (list 0 0 0 12 \"frontend NEW\")))
          (list \"$tmp/cs-b.txt\" #f (list (list 0 0 0 11 \"backend NEW\")))))}" | "$kak" -p "$S"
sleep 0.4
printf '%s\n' "evaluate-commands -buffer $tmp/cs-a.txt %{ s7 %{(call-with-output-file \"$tmp/cs-a1\" (lambda (p) (display (kak-buffer-text) p)))} }
evaluate-commands -buffer $tmp/cs-b.txt %{ s7 %{(call-with-output-file \"$tmp/cs-b1\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$S"
sleep 0.3
assert_eq "changeset edits buffer A atomically" "frontend NEW" "$(cat "$tmp/cs-a1" 2>/dev/null | tr -d '\n')"
assert_eq "changeset edits buffer B atomically" "backend NEW" "$(cat "$tmp/cs-b1" 2>/dev/null | tr -d '\n')"
# one stale part -> whole changeset rejected, both buffers untouched
printf '%s\n' "s7 %{(begin
  (call-with-output-file \"$tmp/cs-bad\" (lambda (p)
    (display (catch #t (lambda () (kak-apply-changeset \"r2\"
        (list (list \"$tmp/cs-a.txt\" #f (list (list 0 0 0 8 \"WRECKED\")))
              (list \"$tmp/cs-b.txt\" 999 (list (list 0 0 0 3 \"YYY\"))))) \"APPLIED\")
                      (lambda (t i) \"REJECTED\")) p))))}" | "$kak" -p "$S"
sleep 0.4
printf '%s\n' "evaluate-commands -buffer $tmp/cs-a.txt %{ s7 %{(call-with-output-file \"$tmp/cs-a2\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$S"
sleep 0.3
assert_eq "stale changeset rejected" "REJECTED" "$(cat "$tmp/cs-bad" 2>/dev/null)"
assert_eq "rejected changeset left buffer A untouched (valid part not applied)" \
    "frontend NEW" "$(cat "$tmp/cs-a2" 2>/dev/null | tr -d '\n')"

# 30. interactive-edit folding (§4.3): the authored log is COMPLETE, not just
# API edits. A change made outside the transaction API (here the multicursor
# primitive, which — like a raw keystroke — never touches tx_log) is DERIVED
# from the buffer's native change stream and surfaces as an "interactive" span,
# so the didChange stream misses no edit. Authored and interactive spans
# interleave gaplessly (each result == the next base).
printf 'one\ntwo\nthree\n' > "$tmp/iv.txt"
printf '%s\n' "edit $tmp/iv.txt
s7 %{(begin
  (define base (kak-buffer-version))                                   ;; post-load baseline
  (kak-apply-transaction \"claude\" base (list (list 0 0 0 3 \"AAA\"))) ;; authored
  (kak-replace-selections (list \"zz\"))                               ;; NOT via the tx API
  (kak-apply-transaction \"claude\" (kak-buffer-version) (list (list 1 0 1 3 \"BBB\")))
  (call-with-output-file \"$tmp/iv-rows\" (lambda (p)
    (write (map (lambda (tx) (list (car tx) (cadr tx) (caddr tx)))
                (kak-transactions base)) p))))}" | "$kak" -p "$S"
sleep 0.5
# authored, then an interactive (multicursor) span, then authored — gapless
assert_eq "interactive edit folded into the log between authored transactions" \
    '(("claude" 1 3) ("interactive" 3 5) ("claude" 5 7))' \
    "$(cat "$tmp/iv-rows" 2>/dev/null)"

# 31. per-agent blame in the roster (§8.4): the authored log is the presence
# layer's activity source. kak-author-stats aggregates it per author, and the
# roster sorts agents by that recency so "who is working right now" is answered
# from the change record, not self-reported status.
printf '%s\n' "edit $tmp/iv.txt
s7 %{(begin
  (kak-agent-announce \"scout\" (list (cons \"status\" \"idle\")))
  (kak-agent-announce \"worker\" (list (cons \"status\" \"working\")))
  ;; worker authors an edit last -> most recent -> sorts first in the roster
  (kak-apply-transaction \"scout\" (kak-buffer-version) (list (list 0 0 0 3 \"S\")))
  (kak-apply-transaction \"worker\" (kak-buffer-version) (list (list 0 0 0 1 \"W\")))
  (call-with-output-file \"$tmp/blame\" (lambda (p)
    (write (map (lambda (s) (list (car s) (cadr s))) (kak-author-stats)) p)))
  (call-with-output-file \"$tmp/roster\" (lambda (p)
    (write (map (lambda (it) (car it)) (kmacs--agent-items \"\")) p))))}" | "$kak" -p "$S"
sleep 0.5
# each author's transaction count is aggregated from the log
blame=$(cat "$tmp/blame" 2>/dev/null)
case "$blame" in
  *'("scout" 1)'*) case "$blame" in *'("worker" 1)'*) echo "  ok: per-author blame aggregated ($blame)";; *) echo "  FAIL: blame missing worker: $blame"; fails=$((fails+1));; esac;;
  *) echo "  FAIL: blame missing scout: $blame"; fails=$((fails+1));;
esac
# roster labels carry edit counts and worker (most recent) sorts before scout
roster=$(cat "$tmp/roster" 2>/dev/null)
case "$roster" in
  \(\"worker*scout*) echo "  ok: roster sorts by blame recency, most recent first ($roster)";;
  *) echo "  FAIL: roster recency order wrong: $roster"; fails=$((fails+1));;
esac
case "$roster" in
  *"1 edits"*) echo "  ok: roster label carries blame edit count";;
  *) echo "  FAIL: roster label missing edit count: $roster"; fails=$((fails+1));;
esac

# 32. the edit journal — crash recovery from the WAL (§7.5): every edit
# (interactive multicursor, authored transaction, real-client delete + UNDO)
# is appended to a per-buffer write-ahead file as it happens. The server is
# then killed with SIGKILL — no shutdown path runs — and a DIFFERENT session
# replays the WAL into content byte-identical to the buffer at the moment of
# death. The undo leg matters: undo records carry raw un-normalized
# coordinates, proving replay operates at the level records are captured at.
JS="kmacs-jrnl-$$"
"$kak" -d -s "$JS" -n >/dev/null 2>&1 &
jpid=$!
sleep 0.8
printf 'line one\nline two\nline three\n' > "$tmp/jf.txt"
printf '%s\n' "s7 %{(kak-journal-enable)}
edit $tmp/jf.txt
s7 %{(begin
  (kak-replace-selections (list \"XX\"))
  (kak-apply-transaction \"claude\" (kak-buffer-version) (list (list 1 0 1 4 \"AGENT\")))
  (call-with-output-file \"$tmp/j-path\" (lambda (p) (display (kak-journal-path \"$tmp/jf.txt\") p))))}" | "$kak" -p "$JS"
sleep 0.5
# a real client: delete the last line, then undo it (raw-coordinate records)
"$kak" -c "$JS" -ui dummy -e "edit $tmp/jf.txt; execute-keys gjxd; execute-keys u; quit!" >/dev/null 2>&1
sleep 0.5
printf '%s\n' "evaluate-commands -buffer $tmp/jf.txt %{ s7 %{(call-with-output-file \"$tmp/j-expected\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$JS"
sleep 0.5
kill -9 "$jpid" 2>/dev/null
wait "$jpid" 2>/dev/null
jwal=$(cat "$tmp/j-path" 2>/dev/null)
# the WAL survived SIGKILL and carries authorship (the persisted §4.3 log)
if grep -q "claude" "$jwal" 2>/dev/null && grep -q "interactive" "$jwal" 2>/dev/null; then
    echo "  ok: WAL survived kill -9 with authored + interactive records"
else echo "  FAIL: WAL missing/unattributed: $jwal"; fails=$((fails + 1)); fi
# recovery runs in the MAIN session — not the one that died
printf '%s\n' "s7 %{(call-with-output-file \"$tmp/j-recovered\" (lambda (p)
  (display (kak-journal-recover \"$jwal\") p)))}" | "$kak" -p "$S"
sleep 0.5
if cmp -s "$tmp/j-expected" "$tmp/j-recovered"; then
    echo "  ok: recovered content is byte-identical to the buffer at crash time"
else
    echo "  FAIL: recovery mismatch:"; diff "$tmp/j-expected" "$tmp/j-recovered" | head -5
    fails=$((fails + 1))
fi
# the stock command surface: :journal-recover with a dead session's WAL path
printf '%s\n' "journal-recover $jwal
evaluate-commands -buffer *recovered* %{ s7 %{(call-with-output-file \"$tmp/j-cmd\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$S"
sleep 0.5
case "$(cat "$tmp/j-cmd" 2>/dev/null)" in
  *"AGENT two"*) echo "  ok: :journal-recover opens the recovered content in a scratch buffer";;
  *) echo "  FAIL: :journal-recover scratch: $(cat "$tmp/j-cmd" 2>/dev/null)"; fails=$((fails + 1));;
esac

# 33. disk is just another author (§9.3): reload() is the one path where
# content enters a buffer from outside the editor. Its span lands in the
# authored log as author "disk" — an agent reading the didChange stream sees
# a git checkout attributed as such, not blurred into "interactive" — and
# blame stats count it. The WAL re-baselines across the reload, so crash
# recovery stays byte-identical even after external content arrived.
printf 'alpha\nbeta\n' > "$tmp/dk.txt"
printf '%s\n' "s7 %{(kak-journal-enable)}
edit $tmp/dk.txt
s7 %{(begin
  (define dk-base (kak-buffer-version))
  (kak-apply-transaction \"claude\" dk-base (list (list 0 0 0 5 \"ALPHA\"))))}" | "$kak" -p "$S"
sleep 0.4
printf 'ALPHA\nbeta\ngamma-from-disk\n' > "$tmp/dk.txt"   # changed OUTSIDE the editor
printf '%s\n' "evaluate-commands -buffer $tmp/dk.txt %{ edit!; s7 %{(begin
  (kak-replace-selections (list \"Z\"))
  (call-with-output-file \"$tmp/dk-log\" (lambda (p)
    (write (map car (kak-transactions dk-base)) p)))
  (call-with-output-file \"$tmp/dk-expected\" (lambda (p) (display (kak-buffer-text) p)))
  (call-with-output-file \"$tmp/dk-jpath\" (lambda (p) (display (kak-journal-path \"$tmp/dk.txt\") p)))
  (kak-journal-disable))} }" | "$kak" -p "$S"
sleep 0.5
assert_eq "external reload attributed to author disk in the log" \
    '("claude" "disk" "interactive")' "$(cat "$tmp/dk-log" 2>/dev/null)"
printf '%s\n' "s7 %{(call-with-output-file \"$tmp/dk-recovered\" (lambda (p)
  (display (kak-journal-recover \"$(cat "$tmp/dk-jpath" 2>/dev/null)\") p)))}" | "$kak" -p "$S"
sleep 0.4
if cmp -s "$tmp/dk-expected" "$tmp/dk-recovered"; then
    echo "  ok: WAL re-baselined across the reload; recovery still byte-identical"
else echo "  FAIL: post-reload recovery mismatch"; fails=$((fails + 1)); fi

# 33b. per-agent disk attribution (§9.3): an agent that writes a file tags
# it, so the next external reload is attributed to disk/<agent>, not just
# "disk" — the log names which agent's disk write it was.
printf 'x\n' > "$tmp/da.txt"
printf '%s\n' "edit $tmp/da.txt
s7 %{(kak-disk-attribute \"$tmp/da.txt\" \"agent-42\")}" | "$kak" -p "$S"
sleep 0.3
printf 'x changed by agent\n' > "$tmp/da.txt"   # the agent's disk write
printf '%s\n' "evaluate-commands -buffer $tmp/da.txt %{ edit!; s7 %{(begin
  (call-with-output-file \"$tmp/da-log\" (lambda (p)
    (write (map car (kak-transactions 0)) p))))} }" | "$kak" -p "$S"
sleep 0.4
case "$(cat "$tmp/da-log" 2>/dev/null)" in
  *'"disk/agent-42"'*) echo "  ok: tagged disk write attributed to disk/agent-42";;
  *) echo "  FAIL: disk attribution: $(cat "$tmp/da-log" 2>/dev/null)"; fails=$((fails + 1));;
esac

# 34. the LSP client spine (§6): a language server as a persistent coprocess
# on the editor's event loop. Core owns the transport (spawn, Content-Length
# framing, JSON<->scheme); scm/lsp.scm owns the protocol. Against a real
# JSON-RPC server process (the deterministic fake in fake-lsp.py):
# handshake completes, didOpen pushes diagnostics back, didChange carries
# the live buffer version from a real authored transaction, and
# textDocument/definition round-trips through request/response correlation.
printf 'int TODO;\nint main() { return 0; }\n' > "$tmp/lsp-code.c"
printf '%s\n' "s7 %{(kak-lsp-start \"c\" \"python3 $here/fake-lsp.py $tmp/lsp-dump\" \"/w\")}" | "$kak" -p "$S"
sleep 1.0
printf '%s\n' "s7 %{(call-with-output-file \"$tmp/lsp-ready\" (lambda (p) (write (kak-lsp-ready \"c\") p)))}
edit $tmp/lsp-code.c
s7 %{(kak-lsp-open \"c\")}" | "$kak" -p "$S"
sleep 1.0
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ s7 %{(begin
  (call-with-output-file \"$tmp/lsp-d1\" (lambda (p) (write (kak-lsp-diagnostics \"c\") p)))
  (kak-apply-transaction \"claude\" (kak-buffer-version) (list (list 0 4 0 8 \"DONE\")))
  (kak-lsp-sync \"c\")
  (kak-lsp-definition \"c\" (lambda (loc)
    (call-with-output-file \"$tmp/lsp-def\" (lambda (p) (write loc p))))))} }" | "$kak" -p "$S"
sleep 1.2
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ s7 %{(begin
  (call-with-output-file \"$tmp/lsp-d2\" (lambda (p) (write (kak-lsp-diagnostics \"c\") p)))
  (call-with-output-file \"$tmp/lsp-ranges\" (lambda (p) (display (kak-option \"lsp_diag_ranges\") p)))
  (call-with-output-file \"$tmp/lsp-line\" (lambda (p) (write (kak-lsp-line-diags \"c\") p))))} }" | "$kak" -p "$S"
sleep 0.5
assert_eq "lsp handshake completed (initialize/initialized)" "#t" "$(cat "$tmp/lsp-ready" 2>/dev/null)"
# positionEncoding negotiated to utf-8 -> byte columns are correct, no conversion
printf '%s\n' "s7 %{(call-with-output-file \"$tmp/lsp-enc\" (lambda (p) (display (kak-lsp-encoding \"c\") p)))}" | "$kak" -p "$S"
sleep 0.3
assert_eq "position encoding negotiated to utf-8 (byte columns correct)" "utf-8" "$(cat "$tmp/lsp-enc" 2>/dev/null)"
assert_eq "didOpen pushed diagnostics back through the event loop" \
    '((0 0 1 "opened v1 len35"))' "$(cat "$tmp/lsp-d1" 2>/dev/null)"
# the didChange was INCREMENTAL (ring events, 'i' prefix) and carried the
# buffer's LIVE version (1 -> 3: erase+insert)
assert_eq "didChange incremental, stamped with the live buffer version" \
    '((0 0 1 "isynced v3 len35"))' "$(cat "$tmp/lsp-d2" 2>/dev/null)"
assert_eq "definition round-trips via request/response correlation" \
    '("/DEF/target.c" 41 2)' "$(cat "$tmp/lsp-def" 2>/dev/null)"
# 34c. in-buffer rendering: publishDiagnostics painted the buffer's
# range-specs option — stamped with the SERVER-reported version, which is a
# kakoune timestamp because didChange versions are kak-buffer-version, so
# kakoune forward-maps lagged diagnostics correctly. Faces map severity.
case "$(cat "$tmp/lsp-ranges" 2>/dev/null)" in
  *"1.1,1.3|LspError"*) echo "  ok: diagnostics painted as range-specs with severity face";;
  *) echo "  FAIL: lsp_diag_ranges: $(cat "$tmp/lsp-ranges" 2>/dev/null)"; fails=$((fails + 1));;
esac
assert_eq "cursor-line diagnostic messages surface for the echo layer" \
    '("isynced v3 len35")' "$(cat "$tmp/lsp-line" 2>/dev/null)"
# 34d. references + hover: the same request/correlate/surface shape.
# References normalize to (path line col) lists — the picker items §6.2
# promised; hover normalizes string / {kind,value} / array contents.
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ s7 %{(begin
  (kak-lsp-references \"c\" (lambda (locs)
    (call-with-output-file \"$tmp/lsp-refs\" (lambda (p) (write locs p)))))
  (kak-lsp-hover \"c\" (lambda (text)
    (call-with-output-file \"$tmp/lsp-hover\" (lambda (p) (write text p)))))
  (kak-lsp-workspace-symbols \"c\" \"m\" (lambda (syms)
    (call-with-output-file \"$tmp/lsp-syms\" (lambda (p) (write syms p))))))} }" | "$kak" -p "$S"
sleep 1.0
assert_eq "references normalize to picker-ready locations" \
    '(("/REF/a.c" 4 1) ("/REF/b.c" 9 3))' "$(cat "$tmp/lsp-refs" 2>/dev/null)"
assert_eq "hover contents normalize to text" \
    '"fake hover: TODO is doomed"' "$(cat "$tmp/lsp-hover" 2>/dev/null)"
assert_eq "workspace symbols normalize to name+location" \
    '(("main" "/SYM/a.c" 2 0) ("helper" "/SYM/b.c" 7 0))' "$(cat "$tmp/lsp-syms" 2>/dev/null)"

# 34e. completion: the request paints kakoune's own completions option —
# header line.col@version anchored at the word start (kakoune validates the
# stamp against the change stream before showing a menu, so a stale reply
# drops itself) and text||menu items with the detail in the MenuInfo face.
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ select 1.5,1.5; s7 %{(kak-lsp-complete \"c\")} }" | "$kak" -p "$S"
sleep 1.0
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ s7 %{(call-with-output-file \"$tmp/lsp-comp\" (lambda (p) (display (kak-option \"lsp_completions\") p)))} }" | "$kak" -p "$S"
sleep 0.4
comp=$(cat "$tmp/lsp-comp" 2>/dev/null)
case "$comp" in
  *"1.5@"*) echo "  ok: completion header anchors at the word start with a version stamp";;
  *) echo "  FAIL: completion header: $comp"; fails=$((fails+1));;
esac
case "$comp" in
  *"kmacs_alpha||kmacs_alpha {MenuInfo}int"*) echo "  ok: completion items carry text and faced menu detail";;
  *) echo "  FAIL: completion items: $comp"; fails=$((fails+1));;
esac
# the InsertIdle trigger, end to end: REAL key events through the json UI
# (execute-keys runs keys in a throwaway input handler, so insert mode never
# idles that way) — type, go idle, and the hook requests completion with no
# explicit call anywhere.
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ set-option buffer lsp_completions '9.9@0' }" | "$kak" -p "$S"
sleep 0.3
( printf '%s\n' '{ "jsonrpc": "2.0", "method": "keys", "params": ["o","k","m"] }'; sleep 2.5 ) \
    | "$kak" -c "$S" -ui json -e "edit $tmp/lsp-code.c" >/dev/null 2>&1
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ s7 %{(call-with-output-file \"$tmp/lsp-comp2\" (lambda (p) (display (kak-option \"lsp_completions\") p)))} }" | "$kak" -p "$S"
sleep 0.4
case "$(cat "$tmp/lsp-comp2" 2>/dev/null)" in
  *"kmacs_alpha"*) echo "  ok: InsertIdle hook triggers completion from real typing";;
  *) echo "  FAIL: hook completion: $(cat "$tmp/lsp-comp2" 2>/dev/null)"; fails=$((fails+1));;
esac

# 34b. incremental sync, the hard cases: a multi-line insert, an interactive
# multicursor edit, and a cross-line replace, all sent as ring events — then
# the server's RECONSTRUCTED document (it applies the events to its own
# stored text) must be byte-identical to the real buffer. §6.2's "didChange
# falls out of the change stream, no rediffing", proven end to end.
printf '%s\n' "evaluate-commands -buffer $tmp/lsp-code.c %{ s7 %{(begin
  (kak-apply-transaction \"claude\" #f (list (list 1 0 1 0 \"// hi\n// there\n\")))
  (kak-replace-selections (list \"X\"))
  (kak-apply-transaction \"claude\" #f (list (list 0 4 2 3 \"ZAP\")))
  (kak-lsp-sync \"c\")
  (call-with-output-file \"$tmp/lsp-text\" (lambda (p) (display (kak-buffer-text) p)))
  (kak-lsp-stop \"c\"))} }" | "$kak" -p "$S"
sleep 1.0
if cmp -s "$tmp/lsp-text" "$tmp/lsp-dump"; then
    echo "  ok: server reconstruction from incremental events is byte-identical"
else
    echo "  FAIL: incremental reconstruction mismatch:"
    diff "$tmp/lsp-text" "$tmp/lsp-dump" | head -5; fails=$((fails + 1))
fi

# 35. proposal states (§4.4 first form): "agent proposes, human accepts".
# A proposal is a not-yet-applied authored edit — ghost text in the display
# pipeline (stock replace-ranges), buffer untouched — that becomes real only
# through the §4.3 transaction layer: accept carries author + base version,
# rebases if the buffer moved, rejects on conflict. The draw check is the
# §4.4 claim itself: the ghost is ON SCREEN while absent from the buffer.
printf 'alpha\nbeta\n' > "$tmp/pf.txt"
printf '%s\n' "s7 %{(kak-exec \"set-face global KmacsGhost magenta\")}
edit $tmp/pf.txt
s7 %{(begin
  (kak-propose \"claude\" 1 0 1 0 \"GHOST-\")
  (call-with-output-file \"$tmp/prop-opt\" (lambda (p) (display (kak-option \"kmacs_proposals\") p)))
  (call-with-output-file \"$tmp/prop-txt0\" (lambda (p) (display (kak-buffer-text) p))))}" | "$kak" -p "$S"
sleep 0.5
case "$(cat "$tmp/prop-opt" 2>/dev/null)" in
  *"2.1+0|{KmacsGhost}GHOST-"*) echo "  ok: proposal renders as a ghost range-spec";;
  *) echo "  FAIL: proposal spec: $(cat "$tmp/prop-opt" 2>/dev/null)"; fails=$((fails + 1));;
esac
assert_eq "proposal leaves the buffer untouched" "$(printf 'alpha\nbeta\n')" "$(cat "$tmp/prop-txt0" 2>/dev/null)"
sleep 2 | "$kak" -c "$S" -ui json -e "edit $tmp/pf.txt" > "$tmp/prop-draw.jsonl" 2>/dev/null
ghost=$(python3 -c "
import json
ghost=False
for l in open('$tmp/prop-draw.jsonl'):
    l=l.strip()
    if not l: continue
    try: m=json.loads(l)
    except: continue
    if m.get('method')!='draw': continue
    for dl in m['params'][0]:
        for a in dl:
            if 'GHOST-' in a.get('contents','') and a.get('face',{}).get('fg')=='magenta': ghost=True
print('drawn' if ghost else 'absent')")
assert_eq "ghost text is drawn on screen while absent from the buffer" "drawn" "$ghost"
printf '%s\n' "evaluate-commands -buffer $tmp/pf.txt %{ s7 %{(begin
  (kak-proposal-accept)
  (call-with-output-file \"$tmp/prop-txt1\" (lambda (p) (display (kak-buffer-text) p)))
  (call-with-output-file \"$tmp/prop-opt2\" (lambda (p) (display (kak-option \"kmacs_proposals\") p))))} }" | "$kak" -p "$S"
sleep 0.5
assert_eq "accept applies the proposal through the transaction layer" \
    "$(printf 'alpha\nGHOST-beta\n')" "$(cat "$tmp/prop-txt1" 2>/dev/null)"
case "$(cat "$tmp/prop-opt2" 2>/dev/null)" in
  *GHOST*) echo "  FAIL: ghost not cleared after accept"; fails=$((fails + 1));;
  *) echo "  ok: ghost cleared after accept";;
esac
# stale proposal rebases on accept; reject never touches the buffer
printf 'one\ntwo\nTARGET\n' > "$tmp/prb.txt"
printf '%s\n' "edit $tmp/prb.txt
s7 %{(begin
  (kak-propose \"agent\" 2 0 2 6 \"LANDED\")
  (kak-apply-transaction \"other\" #f (list (list 0 0 0 0 \"NEW\n\")))
  (kak-proposal-accept)
  (kak-propose \"agent\" 0 0 0 3 \"XXX\")
  (kak-proposal-reject)
  (call-with-output-file \"$tmp/prop-txt2\" (lambda (p) (display (kak-buffer-text) p))))}" | "$kak" -p "$S"
sleep 0.5
assert_eq "stale proposal rebases on accept; rejected proposal leaves no trace" \
    "$(printf 'NEW\none\ntwo\nLANDED\n')" "$(cat "$tmp/prop-txt2" 2>/dev/null)"
# the proposal surface reaches confined agents (editor profile)
printf 'sand\n' > "$tmp/psb.txt"
printf '%s\n' "edit $tmp/psb.txt
s7 %{(call-with-output-file \"$tmp/prop-cap\" (lambda (p)
  (display (kak-eval-capability \"editor\" \"(begin (kak-propose \\\"bot\\\" 0 0 0 0 \\\"hi\\\") (car (kak-proposal)))\") p)))}" | "$kak" -p "$S"
sleep 0.5
case "$(cat "$tmp/prop-cap" 2>/dev/null)" in
  [0-9]*) echo "  ok: confined editor-profile agent can propose";;
  *) echo "  FAIL: confined propose: $(cat "$tmp/prop-cap" 2>/dev/null)"; fails=$((fails + 1));;
esac
# 35b. the readonly trust story: an observation-only agent can SUGGEST and
# WITHDRAW (proposing never mutates the buffer) but cannot APPLY — accept
# stays denied. And the audited paint path: a proposal whose text is crafted
# kakoune command syntax stays inert display data (no side effect).
printf 'ro\n' > "$tmp/pro.txt"
printf '%s\n' "edit $tmp/pro.txt
s7 %{(begin
  (call-with-output-file \"$tmp/ro-prop\" (lambda (p)
    (display (kak-eval-capability \"readonly\"
      \"(begin (kak-propose \\\"observer\\\" 0 0 0 0 \\\"%{ nop }; edit -scratch *pwned*'; edit -scratch *pwned2*\\\") (car (kak-proposal)))\") p)))
  (call-with-output-file \"$tmp/ro-accept\" (lambda (p)
    (display (kak-eval-capability \"readonly\" \"(kak-proposal-accept)\") p)))
  (call-with-output-file \"$tmp/ro-reject\" (lambda (p)
    (display (kak-eval-capability \"readonly\" \"(kak-proposal-reject)\") p)))
  (call-with-output-file \"$tmp/ro-pwned\" (lambda (p)
    (display (catch #t (lambda () (kak-exec \"evaluate-commands -buffer *pwned* nop\") \"INJECTED\")
                      (lambda (t i) \"inert\")) p))))}" | "$kak" -p "$S"
sleep 0.5
case "$(cat "$tmp/ro-prop" 2>/dev/null)" in
  [0-9]*) echo "  ok: readonly agent can propose (suggest without edit rights)";;
  *) echo "  FAIL: readonly propose: $(cat "$tmp/ro-prop" 2>/dev/null)"; fails=$((fails + 1));;
esac
case "$(cat "$tmp/ro-accept" 2>/dev/null)" in
  *capability-denied*|*denied*) echo "  ok: readonly agent cannot accept (apply stays privileged)";;
  *) echo "  FAIL: readonly accept: $(cat "$tmp/ro-accept" 2>/dev/null)"; fails=$((fails + 1));;
esac
assert_eq "readonly agent can withdraw its own proposal" "#t" "$(cat "$tmp/ro-reject" 2>/dev/null)"
assert_eq "hostile proposal text stays inert display data" "inert" "$(cat "$tmp/ro-pwned" 2>/dev/null)"
# 35c. simultaneous ghosts: several pending proposals in one buffer at once,
# rendered together and accepted individually by id. The one not accepted
# stays a ghost and applies correctly afterward (rebased through the first).
printf 'aaa\nbbb\nccc\n' > "$tmp/pm.txt"
printf '%s\n' "edit $tmp/pm.txt
s7 %{(begin
  (define pm1 (kak-propose \"a1\" 0 0 0 3 \"AAA\"))
  (define pm2 (kak-propose \"a2\" 2 0 2 3 \"CCC\"))
  (call-with-output-file \"$tmp/pm-opt\" (lambda (p) (display (kak-option \"kmacs_proposals\") p)))
  (call-with-output-file \"$tmp/pm-ids\" (lambda (p) (write (length (kak-proposals)) p)))
  (kak-proposal-accept pm1)
  (call-with-output-file \"$tmp/pm-t1\" (lambda (p) (display (kak-buffer-text) p)))
  (call-with-output-file \"$tmp/pm-left\" (lambda (p) (write (list (length (kak-proposals)) (equal? (map car (kak-proposals)) (list pm2))) p)))
  (kak-proposal-accept pm2)
  (call-with-output-file \"$tmp/pm-t2\" (lambda (p) (display (kak-buffer-text) p))))}" | "$kak" -p "$S"
sleep 0.5
# two ghosts share one option, stamped at the common base version
case "$(cat "$tmp/pm-opt" 2>/dev/null)" in
  *"1.1,1.3|{KmacsGhost}AAA"*"3.1,3.3|{KmacsGhost}CCC"*) echo "  ok: multiple ghosts render together in one option";;
  *) echo "  FAIL: simultaneous ghosts: $(cat "$tmp/pm-opt" 2>/dev/null)"; fails=$((fails + 1));;
esac
assert_eq "both proposals pending" "2" "$(cat "$tmp/pm-ids" 2>/dev/null)"
assert_eq "accept one by id applies only that proposal" "$(printf 'AAA\nbbb\nccc\n')" "$(cat "$tmp/pm-t1" 2>/dev/null)"
assert_eq "the other proposal stays pending (only it)" "(1 #t)" "$(cat "$tmp/pm-left" 2>/dev/null)"
assert_eq "accepting the remaining ghost applies it too" "$(printf 'AAA\nbbb\nCCC\n')" "$(cat "$tmp/pm-t2" 2>/dev/null)"

# 36. LSP rename as one atomic changeset (§6.3.4 / §9.2 payoff): a
# textDocument/rename WorkspaceEdit spanning two files lands through
# kak-apply-changeset — authored "lsp-rename", all-or-nothing across
# buffers. The convergence capstone: the LSP arc meets the cross-file
# changeset layer, no new edit machinery.
printf 'TODO alpha\n' > "$tmp/rn-a.c"
printf 'TODO beta\n' > "$tmp/rn-b.c"
printf '%s\n' "s7 %{(kak-lsp-start \"c\" \"python3 $here/fake-lsp.py\" \"/w\")}" | "$kak" -p "$S"
sleep 1.0
printf '%s\n' "edit $tmp/rn-a.c
s7 %{(kak-lsp-open \"c\")}
edit $tmp/rn-b.c
s7 %{(kak-lsp-open \"c\")}" | "$kak" -p "$S"
sleep 1.0
# rename from within file A; the server returns edits for BOTH open docs
printf '%s\n' "evaluate-commands -buffer $tmp/rn-a.c %{ set-option buffer filetype c; lsp-rename RENAMED }" | "$kak" -p "$S"
sleep 1.2
printf '%s\n' "evaluate-commands -buffer $tmp/rn-a.c %{ s7 %{(begin
  (call-with-output-file \"$tmp/rn-atext\" (lambda (p) (display (kak-buffer-text) p)))
  ;; both parts share one changeset id in the log -> one reviewable unit
  (call-with-output-file \"$tmp/rn-cs\" (lambda (p)
    (write (map (lambda (tx) (list (car tx) (cadddr tx))) (kak-transactions 0)) p))))} }
evaluate-commands -buffer $tmp/rn-b.c %{ s7 %{(call-with-output-file \"$tmp/rn-btext\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$S"
sleep 0.5
assert_eq "lsp rename edits file A through the changeset" "TODO->RENAMED" \
    "$(case "$(cat "$tmp/rn-atext" 2>/dev/null)" in RENAMED*) echo "TODO->RENAMED";; *) echo "$(cat "$tmp/rn-atext" 2>/dev/null)";; esac)"
assert_eq "lsp rename edits file B atomically with A" "TODO->RENAMED" \
    "$(case "$(cat "$tmp/rn-btext" 2>/dev/null)" in RENAMED*) echo "TODO->RENAMED";; *) echo "$(cat "$tmp/rn-btext" 2>/dev/null)";; esac)"
# both files authored "lsp-rename" and share one changeset id (cs-N)
case "$(cat "$tmp/rn-cs" 2>/dev/null)" in
  *'("lsp-rename" "cs-'*) echo "  ok: rename recorded as one authored cross-file changeset";;
  *) echo "  FAIL: rename changeset log: $(cat "$tmp/rn-cs" 2>/dev/null)"; fails=$((fails + 1));;
esac
# 36b. code actions: textDocument/codeAction over the cursor range; the
# server's actions land in a list, and applying one runs its WorkspaceEdit
# through the same authored-changeset path as rename.
printf '%s\n' "evaluate-commands -buffer $tmp/rn-a.c %{ s7 %{(kak-lsp-code-actions \"c\" (lambda (actions)
  (call-with-output-file \"$tmp/ca-list\" (lambda (p) (write (map car actions) p)))
  (kak-lsp-apply-action \"c\" (cdr (car actions)))))} }" | "$kak" -p "$S"
sleep 1.0
printf '%s\n' "evaluate-commands -buffer $tmp/rn-a.c %{ s7 %{(call-with-output-file \"$tmp/ca-text\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$S"
sleep 0.4
case "$(cat "$tmp/ca-list" 2>/dev/null)" in
  *"Replace leading token with FIXED"*"Server-side command action"*) echo "  ok: code actions listed from the server";;
  *) echo "  FAIL: code action list: $(cat "$tmp/ca-list" 2>/dev/null)"; fails=$((fails + 1));;
esac
case "$(cat "$tmp/ca-text" 2>/dev/null)" in
  FIXED*) echo "  ok: applying a code action lands its edit via the changeset path";;
  *) echo "  FAIL: code action apply: $(cat "$tmp/ca-text" 2>/dev/null)"; fails=$((fails + 1));;
esac
# 36c. command-form action -> workspace/executeCommand -> the server pushes a
# workspace/applyEdit back, which the client applies as an authored changeset.
# A fresh file so only this loop touches it.
printf 'TODO cmd\n' > "$tmp/cmd.c"
printf '%s\n' "edit $tmp/cmd.c
s7 %{(kak-lsp-open \"c\")}" | "$kak" -p "$S"
sleep 0.6
printf '%s\n' "evaluate-commands -buffer $tmp/cmd.c %{ set-option buffer filetype c; s7 %{(kak-lsp-code-actions \"c\" (lambda (actions)
  (kak-lsp-apply-action \"c\" (cdr (cadr actions)))))} }" | "$kak" -p "$S"
sleep 1.2
printf '%s\n' "evaluate-commands -buffer $tmp/cmd.c %{ s7 %{(begin
  (call-with-output-file \"$tmp/cmd-text\" (lambda (p) (display (kak-buffer-text) p)))
  (call-with-output-file \"$tmp/cmd-log\" (lambda (p) (write (map car (kak-transactions 0)) p))))} }" | "$kak" -p "$S"
sleep 0.4
case "$(cat "$tmp/cmd-text" 2>/dev/null)" in
  CMDEDIT*) echo "  ok: command action -> executeCommand -> server applyEdit lands";;
  *) echo "  FAIL: executeCommand applyEdit: $(cat "$tmp/cmd-text" 2>/dev/null)"; fails=$((fails + 1));;
esac
case "$(cat "$tmp/cmd-log" 2>/dev/null)" in
  *'"lsp-server"'*) echo "  ok: server-initiated edit authored 'lsp-server' in the log";;
  *) echo "  FAIL: server edit authorship: $(cat "$tmp/cmd-log" 2>/dev/null)"; fails=$((fails + 1));;
esac
printf '%s\n' "s7 %{(kak-lsp-stop \"c\")}" | "$kak" -p "$S"
sleep 0.3

# 36d. utf-16 position conversion (§6): a legacy server that refuses the
# negotiated utf-8 gets per-line byte<->utf-16 conversion. Outgoing cursor
# columns are converted to utf-16 units; incoming edit columns back to bytes.
# Uses a dedicated server forced to utf-16 and a non-ASCII line.
KMACS_FAKE_ENC=utf-16 "$kak" -d -s "kmacs-u16-$$" -n >/dev/null 2>&1 &
u16pid=$!; U16="kmacs-u16-$$"; sleep 0.8
printf 'h\xc3\xa9llo world\n' > "$tmp/u16.c"   # "héllo world"; é is 2 bytes
printf '%s\n' "s7 %{(kak-lsp-start \"c\" \"KMACS_FAKE_ENC=utf-16 python3 $here/fake-lsp.py\" \"/w\")}" | "$kak" -p "$U16"
sleep 1.0
printf '%s\n' "s7 %{(call-with-output-file \"$tmp/u16-enc\" (lambda (p) (display (kak-lsp-encoding \"c\") p)))}
edit $tmp/u16.c
s7 %{(kak-lsp-open \"c\")}" | "$kak" -p "$U16"
sleep 0.8
# cursor at 0-based byte col 6 (the space after 'héllo') -> utf-16 col 5
printf '%s\n' "evaluate-commands -buffer $tmp/u16.c %{ select 1.7,1.7; s7 %{(begin
  (call-with-output-file \"$tmp/u16-out\" (lambda (p)
    (write (kmacs--lsp-ref (kmacs--lsp-cursor-params \"c\") \"position\" \"character\") p)))
  ;; incoming: utf-16 col 5 on this file's line 0 -> byte col 6
  (call-with-output-file \"$tmp/u16-in\" (lambda (p)
    (write (cadr (car (cadr (car (kmacs--lsp-workspace-edit
      (list (cons \"changes\" (list (cons (string-append \"file://\" \"$tmp/u16.c\")
        (vector (list (cons \"range\" (list (cons \"start\" (list (cons \"line\" 0) (cons \"character\" 5)))
                                          (cons \"end\" (list (cons \"line\" 0) (cons \"character\" 5)))))
                      (cons \"newText\" \"Z\")))))))
      \"utf-16\"))))) p))))} }" | "$kak" -p "$U16"
sleep 0.5
assert_eq "legacy server negotiates utf-16" "utf-16" "$(cat "$tmp/u16-enc" 2>/dev/null)"
assert_eq "outgoing cursor byte col 6 converts to utf-16 col 5" "5" "$(cat "$tmp/u16-out" 2>/dev/null)"
assert_eq "incoming edit utf-16 col 5 converts back to byte col 6" "6" "$(cat "$tmp/u16-in" 2>/dev/null)"
printf '%s\n' "s7 %{(kak-lsp-stop \"c\")}" | "$kak" -p "$U16"; sleep 0.2
echo "kill!" | "$kak" -p "$U16"; sleep 0.2; kill "$u16pid" 2>/dev/null

# 36e. multi-instance fan-out (§6.4): a workspace with two roots runs two
# server instances for one filetype; workspace/symbol scatters to both and
# the session merges the results. No single server answers across the other's
# repo — the aggregation is the editor's job.
printf '%s\n' "s7 %{(begin
  (kak-lsp-start \"c\" \"KMACS_FAKE_TAG=rootA python3 $here/fake-lsp.py\" \"/wA\")
  (kak-lsp-start \"c\" \"KMACS_FAKE_TAG=rootB python3 $here/fake-lsp.py\" \"/wB\"))}" | "$kak" -p "$S"
sleep 1.4
printf '%s\n' "s7 %{(begin
  (call-with-output-file \"$tmp/fan-n\" (lambda (p) (write (length (kmacs--lsp-instances-of \"c\")) p)))
  (kak-lsp-workspace-symbols \"c\" \"sym\" (lambda (syms)
    (call-with-output-file \"$tmp/fan\" (lambda (p) (write (sort! (map car syms) string<?) p))))))}" | "$kak" -p "$S"
sleep 1.2
assert_eq "two server instances registered for the filetype" "2" "$(cat "$tmp/fan-n" 2>/dev/null)"
assert_eq "workspace/symbol fans out to both instances and merges" \
    '("sym_rootA" "sym_rootB")' "$(cat "$tmp/fan" 2>/dev/null)"
printf '%s\n' "s7 %{(kak-lsp-stop \"c\")}" | "$kak" -p "$S"; sleep 0.3

# 37. reload-as-rebase — the disk-change modal dies (§9.3): when a file
# changes on disk while the buffer has unsaved edits, a 3-way merge (S=saved
# base, C=buffer, D=disk) rebases your edits onto the disk change instead of
# forcing reload-or-ignore. Disjoint changes auto-merge; a region both sides
# changed differently is a conflict that leaves the buffer untouched.
printf 'l1\nl2\nl3\n' > "$tmp/mg.txt"
printf '%s\n' "edit $tmp/mg.txt
s7 %{(kak-apply-transaction \"you\" #f (list (list 0 0 0 2 \"MINE1\")))}" | "$kak" -p "$S"
sleep 0.3
printf 'l1\nl2\nTHEIRS3\n' > "$tmp/mg.txt"   # disk changes a DIFFERENT line
printf '%s\n' "evaluate-commands -buffer $tmp/mg.txt %{ s7 %{(begin
  (call-with-output-file \"$tmp/mg-r\" (lambda (p) (write (kak-reload-merge) p)))
  (call-with-output-file \"$tmp/mg-t\" (lambda (p) (display (kak-buffer-text) p))))} }" | "$kak" -p "$S"
sleep 0.4
assert_eq "disjoint disk change + local edit auto-merge (modal avoided)" \
    "merged" "$(cat "$tmp/mg-r" 2>/dev/null)"
assert_eq "the merge keeps both the local edit and the disk change" \
    "$(printf 'MINE1\nl2\nTHEIRS3\n')" "$(cat "$tmp/mg-t" 2>/dev/null)"
# conflict: both change the same line differently -> buffer untouched
printf 'a\nb\nc\n' > "$tmp/mc.txt"
printf '%s\n' "edit $tmp/mc.txt
s7 %{(kak-apply-transaction \"you\" #f (list (list 1 0 1 1 \"BEE\")))}" | "$kak" -p "$S"
sleep 0.3
printf 'a\nBZZ\nc\n' > "$tmp/mc.txt"
printf '%s\n' "evaluate-commands -buffer $tmp/mc.txt %{ s7 %{(begin
  (call-with-output-file \"$tmp/mc-r\" (lambda (p) (write (kak-reload-merge) p)))
  (call-with-output-file \"$tmp/mc-t\" (lambda (p) (display (kak-buffer-text) p))))} }" | "$kak" -p "$S"
sleep 0.4
case "$(cat "$tmp/mc-r" 2>/dev/null)" in
  "(conflict . "*) echo "  ok: same-region divergent change is a conflict";;
  *) echo "  FAIL: conflict detect: $(cat "$tmp/mc-r" 2>/dev/null)"; fails=$((fails + 1));;
esac
# both sides preserved inside git-style conflict markers (no data loss)
assert_eq "a conflict marks both sides in-buffer for resolution" \
    "$(printf 'a\n<<<<<<< buffer\nBEE\n=======\nBZZ\n>>>>>>> disk\nc\n')" \
    "$(cat "$tmp/mc-t" 2>/dev/null)"
# no local edits: disk change reloads wholesale
printf 'p\nq\n' > "$tmp/mr.txt"
printf '%s\n' "edit $tmp/mr.txt" | "$kak" -p "$S"
sleep 0.3
printf 'p\nq\nr\n' > "$tmp/mr.txt"
printf '%s\n' "evaluate-commands -buffer $tmp/mr.txt %{ s7 %{(begin
  (call-with-output-file \"$tmp/mr-r\" (lambda (p) (write (kak-reload-merge) p)))
  (call-with-output-file \"$tmp/mr-t\" (lambda (p) (display (kak-buffer-text) p))))} }" | "$kak" -p "$S"
sleep 0.4
assert_eq "no local edits: disk change reloads wholesale" "reloaded" "$(cat "$tmp/mr-r" 2>/dev/null)"
assert_eq "reloaded buffer matches disk" "$(printf 'p\nq\nr\n')" "$(cat "$tmp/mr-t" 2>/dev/null)"

# 37b. auto-trigger: `set-option buffer autoreload merge` makes kakoune's own
# disk-change detection run the merge instead of the reload modal — the merge
# fires on the fs-check timer, no keystroke. Needs a live client for the timer.
printf 'l1\nl2\nl3\n' > "$tmp/atf.txt"
( printf '%s\n' '{ "jsonrpc": "2.0", "method": "keys", "params": ["i","X","<esc>"] }'; sleep 5 ) \
  | "$kak" -c "$S" -ui json -e "edit $tmp/atf.txt; set-option buffer autoreload merge; set-option buffer fs_check_timeout 300" >/dev/null 2>&1 &
atcli=$!
sleep 1.5
printf 'l1\nl2\nDISK3\n' > "$tmp/atf.txt"   # external change to a different line
sleep 2.5                                    # let the fs-check timer fire the merge
printf '%s\n' "evaluate-commands -buffer $tmp/atf.txt %{ s7 %{(call-with-output-file \"$tmp/at-t\" (lambda (p) (display (kak-buffer-text) p)))} }" | "$kak" -p "$S"
sleep 0.4
kill "$atcli" 2>/dev/null
assert_eq "autoreload=merge auto-merges the disk change with local edits (no modal)" \
    "$(printf 'Xl1\nl2\nDISK3\n')" "$(cat "$tmp/at-t" 2>/dev/null)"

echo "kill!" | "$kak" -p "$S"
sleep 0.3
kill "$kakpid" 2>/dev/null
wait "$kakpid" 2>/dev/null
rm -rf "$tmp"
# registry files outlive their sessions (stale-reaping is future work)
rm -f "${XDG_RUNTIME_DIR:-/tmp}"/kakoune*/"$S.kmacs" /tmp/kakoune-*/"$S.kmacs" 2>/dev/null
# the journal-test sessions' WAL directories
rm -rf "${XDG_RUNTIME_DIR:-/tmp}"/kakoune*/"$JS.journal" /tmp/kakoune-*/"$JS.journal" 2>/dev/null
rm -rf "${XDG_RUNTIME_DIR:-/tmp}"/kakoune*/"$S.journal" /tmp/kakoune-*/"$S.journal" 2>/dev/null

echo
if [ "$fails" -eq 0 ]; then echo "all tests passed"; else echo "$fails test(s) FAILED"; exit 1; fi
