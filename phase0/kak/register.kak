# kmacs phase-0 kak-side integration.
# The daemon sends this at attach time (via `kak -p`) with @FIFO@ substituted,
# so attaching a daemon to a running kak session requires no prior kak config:
# the daemon registers itself, agent-as-client style.
#
# Event wire format, one event per line into the fifo:
#   <type>|<field>|<rest...>
# Only the first two pipes delimit; <rest> may contain pipes but not newlines.

declare-option -hidden str kmacs_fifo @FIFO@
declare-option -hidden int kmacs_last_wc 0
declare-option -hidden str-list kmacs_stream

define-command -override kmacs-eval -params 1 -docstring %{
    kmacs-eval <expr>: evaluate <expr> in the kmacs daemon, show the result in an info box
} %{
    nop %sh{ printf 'eval|%s|%s\n' "$kak_client" "$1" > "$kak_opt_kmacs_fifo" }
}

define-command -override kmacs-eval-to-file -params 2 -docstring %{
    kmacs-eval-to-file <file> <expr>: evaluate <expr> in the daemon, write the result to <file>
} %{
    nop %sh{ printf 'evalf|%s|%s\n' "$1" "$2" > "$kak_opt_kmacs_fifo" }
}

define-command -override kmacs-run -params 1 -docstring %{
    kmacs-run <shell-cmd>: run a command in the daemon, streaming output lines
    into %opt{kmacs_stream} as they arrive ('<done>' appended at exit).
    Stand-in for token streaming: the daemon stays responsive throughout.
} %{
    nop %sh{ printf 'run||%s\n' "$1" > "$kak_opt_kmacs_fifo" }
}

define-command -override kmacs-detach -docstring "stop the kmacs daemon" %{
    nop %sh{ printf 'quit||\n' > "$kak_opt_kmacs_fifo" }
    unset-option global kmacs_fifo
}

hook -group kmacs global BufWritePost .* %{
    nop %sh{ printf 'write|%s|\n' "$kak_hook_param" > "$kak_opt_kmacs_fifo" }
}

echo -debug kmacs: daemon attached, fifo @FIFO@
