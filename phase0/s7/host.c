/* kmacs phase-0 host, s7 edition.
 *
 * Round 1 was a blocking read loop; round 2 (streaming) forces concurrency,
 * and s7 has no event loop of its own — so the host grows one. This is a
 * preview of the phase-1 architecture: the C side owns a poll() loop over
 * event sources (the kak fifo, spawned subprocesses) and the interpreter is
 * a pure callback target. Scheme sees:
 *
 *   (kak-send cmds)     pipe commands into `kak -p <session>`
 *   (log-line s)        log to stderr
 *   (spawn-stream cmd)  run a shell command, chunks delivered via callbacks
 *   (host-stop)         leave the event loop
 *   *session* *fifo-path* *template-path* *fifo-id*
 *
 * and must define:
 *
 *   (dispatch-chunk id str)  raw bytes from source id (fifo or stream)
 *   (dispatch-closed id)     stream id reached EOF
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <sys/stat.h>
#include "s7.h"

#define MAX_SOURCES 32

static const char *g_session;
static int g_running = 1;
static struct { int fd; FILE *pf; } g_sources[MAX_SOURCES]; /* pf null = fifo */
static int g_nsources = 0;

static s7_pointer p_kak_send(s7_scheme *sc, s7_pointer args)
{
    const char *cmds = s7_string(s7_car(args));
    char cmd[512];
    snprintf(cmd, sizeof cmd, "kak -p '%s'", g_session);
    FILE *p = popen(cmd, "w");
    if (!p)
        return s7_f(sc);
    fwrite(cmds, 1, strlen(cmds), p);
    return pclose(p) == 0 ? s7_t(sc) : s7_f(sc);
}

static s7_pointer p_log_line(s7_scheme *sc, s7_pointer args)
{
    fprintf(stderr, "kmacs-s7d: %s\n", s7_string(s7_car(args)));
    fflush(stderr);
    return s7_unspecified(sc);
}

static s7_pointer p_spawn_stream(s7_scheme *sc, s7_pointer args)
{
    if (g_nsources >= MAX_SOURCES)
        return s7_f(sc);
    FILE *p = popen(s7_string(s7_car(args)), "r");
    if (!p)
        return s7_f(sc);
    int fd = fileno(p);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    g_sources[g_nsources].fd = fd;
    g_sources[g_nsources].pf = p;
    g_nsources++;
    return s7_make_integer(sc, fd);
}

static s7_pointer p_host_stop(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    g_running = 0;
    return s7_unspecified(sc);
}

static void drop_source(int i)
{
    if (g_sources[i].pf)
        pclose(g_sources[i].pf);
    memmove(&g_sources[i], &g_sources[i + 1],
            (size_t)(g_nsources - i - 1) * sizeof g_sources[0]);
    g_nsources--;
}

int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: %s <daemon.scm> <session> <register.kak>\n", argv[0]);
        return 2;
    }
    const char *script = argv[1];
    g_session = argv[2];
    const char *template_path = argv[3];

    char fifo[256];
    snprintf(fifo, sizeof fifo, "/tmp/kmacs-%s.fifo", g_session);
    if (mkfifo(fifo, 0600) != 0 && errno != EEXIST) {
        perror("kmacs-s7d: mkfifo");
        return 1;
    }
    /* O_RDWR: the fifo never reads EOF when writers come and go */
    int fifo_fd = open(fifo, O_RDWR | O_NONBLOCK);
    if (fifo_fd < 0) {
        perror("kmacs-s7d: open fifo");
        return 1;
    }
    g_sources[0].fd = fifo_fd;
    g_sources[0].pf = NULL;
    g_nsources = 1;

    s7_scheme *sc = s7_init();
    s7_define_function(sc, "kak-send", p_kak_send, 1, 0, false,
                       "(kak-send cmds) pipe commands into `kak -p <session>`");
    s7_define_function(sc, "log-line", p_log_line, 1, 0, false,
                       "(log-line s) log a line to stderr");
    s7_define_function(sc, "spawn-stream", p_spawn_stream, 1, 0, false,
                       "(spawn-stream cmd) run cmd, deliver output via dispatch-chunk; returns id");
    s7_define_function(sc, "host-stop", p_host_stop, 0, 0, false,
                       "(host-stop) leave the host event loop");
    s7_define_variable(sc, "*session*", s7_make_string(sc, g_session));
    s7_define_variable(sc, "*fifo-path*", s7_make_string(sc, fifo));
    s7_define_variable(sc, "*template-path*", s7_make_string(sc, template_path));
    s7_define_variable(sc, "*fifo-id*", s7_make_integer(sc, fifo_fd));

    if (!s7_load(sc, script)) {
        fprintf(stderr, "kmacs-s7d: cannot load %s\n", script);
        return 1;
    }
    s7_pointer chunk_cb = s7_name_to_value(sc, "dispatch-chunk");
    s7_pointer closed_cb = s7_name_to_value(sc, "dispatch-closed");
    if (chunk_cb == s7_undefined(sc) || closed_cb == s7_undefined(sc)) {
        fprintf(stderr, "kmacs-s7d: %s must define dispatch-chunk and dispatch-closed\n", script);
        return 1;
    }

    char buf[4096];
    while (g_running) {
        struct pollfd pfds[MAX_SOURCES];
        for (int i = 0; i < g_nsources; i++) {
            pfds[i].fd = g_sources[i].fd;
            pfds[i].events = POLLIN;
            pfds[i].revents = 0;
        }
        if (poll(pfds, (nfds_t)g_nsources, -1) < 0) {
            if (errno == EINTR)
                continue;
            perror("kmacs-s7d: poll");
            break;
        }
        for (int i = g_nsources - 1; i >= 0 && g_running; i--) {
            if (!(pfds[i].revents & (POLLIN | POLLHUP)))
                continue;
            ssize_t n = read(g_sources[i].fd, buf, sizeof buf);
            if (n > 0) {
                s7_call(sc, chunk_cb,
                        s7_list(sc, 2, s7_make_integer(sc, g_sources[i].fd),
                                s7_make_string_with_length(sc, buf, (s7_int)n)));
            } else if (n == 0 && g_sources[i].pf) { /* stream EOF */
                int fd = g_sources[i].fd;
                drop_source(i);
                s7_call(sc, closed_cb, s7_list(sc, 1, s7_make_integer(sc, fd)));
            }
            /* n < 0 with EAGAIN: spurious wakeup, ignore */
        }
    }
    close(fifo_fd);
    return 0;
}
