/* kmacs phase-0 host, s7 edition.
 *
 * Minimal C shim around the s7 interpreter: creates the event fifo, exposes
 * `kak-send` and `log-line`, and hands control to daemon.scm. Everything
 * interesting happens in scheme; this file is a preview of what the eventual
 * in-process embedding owes the interpreter.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <sys/stat.h>
#include "s7.h"

static const char *g_session;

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

    s7_scheme *sc = s7_init();
    s7_define_function(sc, "kak-send", p_kak_send, 1, 0, false,
                       "(kak-send cmds) pipe commands into `kak -p <session>`");
    s7_define_function(sc, "log-line", p_log_line, 1, 0, false,
                       "(log-line s) log a line to stderr");
    s7_define_variable(sc, "*session*", s7_make_string(sc, g_session));
    s7_define_variable(sc, "*fifo-path*", s7_make_string(sc, fifo));
    s7_define_variable(sc, "*template-path*", s7_make_string(sc, template_path));

    if (!s7_load(sc, script)) {
        fprintf(stderr, "kmacs-s7d: cannot load %s\n", script);
        return 1;
    }
    return 0;
}
