# kmacs phase-0 daemon, Janet edition.
#
# Host provides host/args = [session register-template-path].
# The whole daemon is a fiber on Janet's event loop: fifo reads go through
# ev/read (epoll underneath), kak replies go through os/spawn with a piped
# stdin. This is the async story the bake-off wants to observe.

(def session (get host/args 0))
(def template-path (get host/args 1))
(def fifo-path (string "/tmp/kmacs-" session ".fifo"))

(defn log-line [& parts]
  (eprint "kmacs-janetd: " ;parts))

(defn kak-send
  "Pipe a string of commands into `kak -p session`."
  [cmds]
  (def p (os/spawn ["kak" "-p" session] :px {:in :pipe}))
  (ev/write (p :in) cmds)
  (:close (p :in))
  (os/proc-wait p))

# kakoune single-quoted strings escape ' by doubling it
(defn kak-quote [s]
  (string "'" (string/replace-all "'" "''" s) "'"))

# split "type|field|rest" at the first two pipes only
(defn split-event [line]
  (def i (string/find "|" line))
  (if (nil? i)
    [line "" ""]
    (do
      (def rest1 (string/slice line (inc i)))
      (def j (string/find "|" rest1))
      (if (nil? j)
        [(string/slice line 0 i) rest1 ""]
        [(string/slice line 0 i)
         (string/slice rest1 0 j)
         (string/slice rest1 (inc j))]))))

(def word-peg (peg/compile ~(any (* (any :s) (<- (some :S))))))
(defn word-count [s]
  (length (or (peg/match word-peg s) @[])))

(defn safe-eval-str [expr]
  (try
    (describe (eval-string expr))
    ([err] (string "error: " err))))

(var running true)

(defn stream-command
  "Run a shell command on the event loop, streaming each stdout line into
  the kmacs_stream option as it arrives. Runs as its own fiber; the main
  fifo loop keeps handling events concurrently."
  [cmd]
  (kak-send "set-option global kmacs_stream\n")
  (def p (os/spawn ["sh" "-c" cmd] :p {:out :pipe}))
  (def out (p :out))
  (def sbuf @"")
  (var open true)
  (while open
    (def chunk (ev/read out 1024))
    (if (nil? chunk)
      (set open false)
      (do
        (buffer/push sbuf chunk)
        (var idx (string/find "\n" sbuf))
        (while (not (nil? idx))
          (def line (string/slice sbuf 0 idx))
          (def remainder (string/slice sbuf (inc idx)))
          (buffer/clear sbuf)
          (buffer/push sbuf remainder)
          (unless (empty? line)
            (log-line "stream: " line)
            (kak-send (string "set-option -add global kmacs_stream "
                              (kak-quote line) "\n")))
          (set idx (string/find "\n" sbuf))))))
  (os/proc-wait p)
  (kak-send "set-option -add global kmacs_stream '<done>'\n")
  (log-line "stream: <done>"))

(defn handle-event [type field rest]
  (case type
    "eval"                                # field=client, rest=expr
    (do
      (def result (safe-eval-str rest))
      (log-line "eval: " rest " => " result)
      (unless (empty? field)
        (kak-send (string "evaluate-commands -client " field
                          " %{ info -title kmacs -- " (kak-quote result) " }\n"))))
    "evalf"                               # field=outfile, rest=expr
    (do
      (def result (safe-eval-str rest))
      (log-line "evalf: " rest " => " result)
      (kak-send (string "echo -to-file " (kak-quote field) " -- "
                        (kak-quote result) "\n")))
    "write"                               # field=path
    (do
      (def n (word-count (slurp field)))
      (log-line "write: " field " wc=" n)
      (kak-send (string "set-option global kmacs_last_wc " n "\n")))
    "run"                                 # rest=shell command
    (ev/call stream-command rest)
    "quit"
    (set running false)
    (log-line "unknown event: " type)))

(defn main-loop []
  (when (nil? (os/stat fifo-path))
    (os/shell (string "mkfifo -m 600 '" fifo-path "'")))
  (kak-send (string/replace-all "@FIFO@" fifo-path (slurp template-path)))
  (log-line "attached to session " session ", fifo " fifo-path)
  # O_RDWR keeps the fifo from hitting EOF each time a writer closes
  (def stream (os/open fifo-path :rw))
  (def buf @"")
  (while running
    (def chunk (ev/read stream 4096))
    (when (nil? chunk) (break))
    (buffer/push buf chunk)
    (var idx (string/find "\n" buf))
    (while (not (nil? idx))
      (def line (string/slice buf 0 idx))
      (def remainder (string/slice buf (inc idx)))
      (buffer/clear buf)
      (buffer/push buf remainder)
      (unless (empty? line)
        (handle-event ;(split-event line)))
      (set idx (if running (string/find "\n" buf) nil))))
  (:close stream)
  (log-line "detached, exiting"))

(ev/call main-loop)
