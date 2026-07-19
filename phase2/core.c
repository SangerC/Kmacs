#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "s7.h"

static char *buffer_text;
static size_t buffer_length;
static s7_int buffer_version;

static s7_pointer core_buffer_text(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_string_with_length(sc, buffer_text, (s7_int)buffer_length);
}

static s7_pointer core_buffer_version(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_integer(sc, buffer_version);
}

static s7_pointer core_replace(s7_scheme *sc, s7_pointer args)
{
    s7_pointer start_value = s7_car(args);
    s7_pointer end_value = s7_cadr(args);
    s7_pointer replacement_value = s7_caddr(args);

    if (!s7_is_integer(start_value))
        return s7_wrong_type_arg_error(sc, "core-replace", 1, start_value, "an integer");
    if (!s7_is_integer(end_value))
        return s7_wrong_type_arg_error(sc, "core-replace", 2, end_value, "an integer");
    if (!s7_is_string(replacement_value))
        return s7_wrong_type_arg_error(sc, "core-replace", 3, replacement_value, "a string");

    s7_int start = s7_integer(start_value);
    s7_int end = s7_integer(end_value);
    if (start < 0 || end < start || (size_t)end > buffer_length)
        return s7_error(sc, s7_make_symbol(sc, "invalid-range"),
                        s7_list(sc, 3, s7_make_string(sc, "core-replace: invalid byte range ~A..~A"),
                                start_value, end_value));

    const char *replacement = s7_string(replacement_value);
    size_t replacement_length = (size_t)s7_string_length(replacement_value);
    size_t removed_length = (size_t)(end - start);
    size_t new_length = buffer_length - removed_length + replacement_length;
    char *next = malloc(new_length + 1);
    if (!next) {
        perror("kmacs-core: malloc");
        exit(1);
    }

    memcpy(next, buffer_text, (size_t)start);
    memcpy(next + start, replacement, replacement_length);
    memcpy(next + start + replacement_length, buffer_text + end, buffer_length - (size_t)end);
    next[new_length] = '\0';

    free(buffer_text);
    buffer_text = next;
    buffer_length = new_length;
    buffer_version++;
    return s7_make_integer(sc, buffer_version);
}

int main(int argc, char **argv)
{
    if (argc != 4) {
        fprintf(stderr, "usage: %s <image.scm> <initial-text> <expression>\n", argv[0]);
        return 2;
    }

    buffer_length = strlen(argv[2]);
    buffer_text = malloc(buffer_length + 1);
    if (!buffer_text) {
        perror("kmacs-core: malloc");
        return 1;
    }
    memcpy(buffer_text, argv[2], buffer_length + 1);

    s7_scheme *sc = s7_init();
    s7_define_function(sc, "core-buffer-text", core_buffer_text, 0, 0, false,
                       "Return the current buffer text.");
    s7_define_function(sc, "core-buffer-version", core_buffer_version, 0, 0, false,
                       "Return the monotonically increasing buffer version.");
    s7_define_function(sc, "core-replace", core_replace, 3, 0, false,
                       "Replace the half-open byte range START..END and return its new version.");

    if (!s7_load(sc, argv[1])) {
        fprintf(stderr, "kmacs-core: cannot load %s\n", argv[1]);
        free(buffer_text);
        s7_free(sc);
        return 1;
    }

    s7_pointer result = s7_eval_c_string(sc, argv[3]);
    char *rendered = s7_object_to_c_string(sc, result);
    puts(rendered);
    free(rendered);
    free(buffer_text);
    s7_free(sc);
    return 0;
}

