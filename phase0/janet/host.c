/* kmacs phase-0 host, Janet edition.
 *
 * Runs daemon.janet in a fresh core environment, then drives the Janet event
 * loop until all scheduled fibers finish. The daemon does everything itself
 * (fifo, subprocesses, ev) -- Janet's batteries make the host thinner than
 * s7's.
 */
#include <stdio.h>
#include <stdlib.h>
#include "janet.h"

int main(int argc, char **argv)
{
    if (argc < 4) {
        fprintf(stderr, "usage: %s <daemon.janet> <session> <register.kak>\n", argv[0]);
        return 2;
    }
    FILE *f = fopen(argv[1], "rb");
    if (!f) {
        perror("kmacs-janetd: open script");
        return 1;
    }
    fseek(f, 0, SEEK_END);
    long len = ftell(f);
    fseek(f, 0, SEEK_SET);
    char *src = malloc((size_t)len);
    if (fread(src, 1, (size_t)len, f) != (size_t)len) {
        perror("kmacs-janetd: read script");
        return 1;
    }
    fclose(f);

    janet_init();
    JanetTable *env = janet_core_env(NULL);
    JanetArray *args = janet_array(argc - 2);
    for (int i = 2; i < argc; i++)
        janet_array_push(args, janet_cstringv(argv[i]));
    janet_def(env, "host/args", janet_wrap_array(args),
              "(host/args) arguments from the host: [session register-template]");

    Janet out;
    int status = janet_dobytes(env, (const uint8_t *)src, (int32_t)len, argv[1], &out);
    if (status == 0)
        janet_loop(); /* run fibers scheduled by the script (ev/call etc.) */
    janet_deinit();
    free(src);
    return status;
}
