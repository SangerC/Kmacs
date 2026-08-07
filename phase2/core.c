#define _GNU_SOURCE

#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "s7.h"
#include <tree_sitter/api.h>

typedef struct Rope Rope;

struct Rope {
    size_t references;
    size_t length;
    enum { ROPE_LEAF, ROPE_CONCAT } kind;
    union {
        struct { char *bytes; } leaf;
        struct { Rope *left; Rope *right; } concat;
    } as;
};

typedef struct {
    Rope *root;
    char *flattened;
    size_t length;
} Snapshot;

typedef struct {
    size_t start;
    size_t end;
    const char *text;
    size_t length;
} Edit;

typedef struct {
    size_t start;
    size_t old_end;
    size_t new_length;
    char *text;
} Delta;

typedef struct {
    s7_int version;
    char *author;
    char *kind;
    Delta *deltas;
    size_t delta_count;
    size_t resulting_length;
} LogEntry;

typedef struct {
    char *name;
    char *path;
    bool modified;
    bool notify_pending;
    size_t viewers;
    FILE *journal;
    char *journal_path;
    dev_t disk_device;
    ino_t disk_inode;
    off_t disk_size;
    time_t disk_mtime;
    long disk_mtime_nsec;
    bool disk_state_valid;
    bool disk_missing;
    Snapshot *snapshot;
    Snapshot *saved_snapshot;
    Snapshot **undos;
    size_t undo_length;
    size_t undo_space;
    Snapshot **redos;
    size_t redo_length;
    size_t redo_space;
    LogEntry *history;
    size_t history_length;
    size_t history_space;
    s7_int version;
    size_t initial_length;
    TSTree *syntax_trees[2];
    char *syntax_texts[2];
    size_t syntax_lengths[2];
    s7_int syntax_versions[2];
    size_t syntax_full_parses[2];
    size_t syntax_incremental_parses[2];
    size_t syntax_incremental_edits[2];
    size_t syntax_incremental_source_rebuilds[2];
    size_t syntax_incremental_point_passes[2];
    size_t syntax_query_executions[2];
    size_t syntax_query_captures[2];
    TSRange *syntax_changed_ranges[2];
    uint32_t syntax_changed_range_counts[2];
    s7_int syntax_changed_from_versions[2];
    s7_int syntax_changed_to_versions[2];
} EditorBuffer;

static EditorBuffer **buffers;
static size_t buffer_count;
static size_t buffer_capacity;
static EditorBuffer *active_buffer;
static EditorBuffer **active_client_buffer_slot;
static EditorBuffer *last_changed_buffer;
static size_t session_change_serial;
static TSParser *ts_c_parser;
static TSParser *ts_scheme_parser;
static TSQuery *ts_cached_queries[2];
static char *ts_cached_query_sources[2];
static size_t ts_cached_query_lengths[2];

extern const TSLanguage *tree_sitter_c(void);
extern const TSLanguage *tree_sitter_scheme(void);

struct SessionClient;
static struct SessionClient *session_clients;   /* live table, set by the server loop */
static char *session_socket_path;               /* live server socket, or NULL in batch */
static s7_pointer core_client_view_changed(s7_scheme *sc, s7_pointer args);
static s7_pointer core_all_views_changed(s7_scheme *sc, s7_pointer args);

#define current (active_buffer->snapshot)
#define undo_stack (active_buffer->undos)
#define undo_count (active_buffer->undo_length)
#define undo_capacity (active_buffer->undo_space)
#define redo_stack (active_buffer->redos)
#define redo_count (active_buffer->redo_length)
#define redo_capacity (active_buffer->redo_space)
#define log_entries (active_buffer->history)
#define log_count (active_buffer->history_length)
#define log_capacity (active_buffer->history_space)
#define buffer_version (active_buffer->version)
#define initial_buffer_length (active_buffer->initial_length)
/* Set from a signal handler, so it must be sig_atomic_t and volatile and
   nothing else may happen there: the handler's whole job is to let the event
   loop notice and run the ordinary shutdown, which is what kills the children.
   Without it a plain SIGTERM -- closing the terminal, a service manager, ^C --
   killed the editor outright and every subprocess it had started survived. */
static volatile sig_atomic_t server_running = 1;
static const char *current_client_name;
static const char *current_client_profile;

typedef struct {
    char *identity;
    char *profile;
} CapabilityBinding;

static CapabilityBinding *capability_bindings;
static size_t capability_binding_count;
static char *default_profile;
static bool capability_map_active;
static FILE *changeset_ledger;
static char *changeset_ledger_path;
static char *changeset_ledger_id;
static char *shared_register_dir;
static size_t rope_nodes_live;
static size_t rope_leaves_live;
static size_t rope_leaf_bytes_live;

#define MAX_JOBS 32
#define MAX_JOB_INPUT (16u * 1024u * 1024u)
typedef struct {
    int fd;         /* stdout read end */
    int in_fd;      /* stdin write end, or -1 for a plain (write-less) job */
    pid_t pid;
    s7_int id;
    bool output_closed;
    char *input;
    size_t input_offset;
    size_t input_length;
    size_t input_capacity;
} AsyncJob;
static AsyncJob jobs[MAX_JOBS];
static s7_int next_job_id = 1;

static void *checked_realloc(void *ptr, size_t size)
{
    void *next = realloc(ptr, size);
    if (!next && size) {
        perror("kmacs-core: realloc");
        exit(1);
    }
    return next;
}

static char *copy_c_string(const char *value)
{
    size_t length = strlen(value);
    char *copy = checked_realloc(NULL, length + 1);
    memcpy(copy, value, length + 1);
    return copy;
}

static bool load_capability_map(const char *path)
{
    if (!path)
        return true;
    FILE *file = fopen(path, "r");
    if (!file) {
        perror("kmacs-core: capability map");
        return false;
    }
    capability_map_active = true;
    char line[512];
    size_t line_number = 0;
    while (fgets(line, sizeof(line), file)) {
        ++line_number;
        char identity[129];
        char profile[129];
        char extra;
        if (line[0] == '#' || line[0] == '\n')
            continue;
        if (sscanf(line, " %128s %128s %c", identity, profile, &extra) != 2) {
            fprintf(stderr, "kmacs-core: invalid capability map line %zu\n", line_number);
            fclose(file);
            return false;
        }
        if (strcmp(identity, "*") == 0) {
            free(default_profile);
            default_profile = copy_c_string(profile);
            continue;
        }
        capability_bindings = checked_realloc(
            capability_bindings, (capability_binding_count + 1) * sizeof(*capability_bindings));
        capability_bindings[capability_binding_count++] =
            (CapabilityBinding){copy_c_string(identity), copy_c_string(profile)};
    }
    if (ferror(file)) {
        perror("kmacs-core: read capability map");
        fclose(file);
        return false;
    }
    fclose(file);
    return true;
}

static const char *profile_for_identity(const char *identity)
{
    if (!capability_map_active)
        return "trusted";
    for (size_t i = 0; i < capability_binding_count; ++i)
        if (strcmp(capability_bindings[i].identity, identity) == 0)
            return capability_bindings[i].profile;
    return default_profile;
}

static void cleanup_capability_map(void)
{
    for (size_t i = 0; i < capability_binding_count; ++i) {
        free(capability_bindings[i].identity);
        free(capability_bindings[i].profile);
    }
    free(capability_bindings);
    capability_bindings = NULL;
    capability_binding_count = 0;
    free(default_profile);
    default_profile = NULL;
    capability_map_active = false;
}

static Rope *rope_leaf(const char *text, size_t length)
{
    if (!length)
        return NULL;
    Rope *rope = checked_realloc(NULL, sizeof(*rope));
    rope->references = 1;
    rope->length = length;
    rope->kind = ROPE_LEAF;
    rope->as.leaf.bytes = checked_realloc(NULL, length);
    memcpy(rope->as.leaf.bytes, text, length);
    rope_nodes_live++;
    rope_leaves_live++;
    rope_leaf_bytes_live += length;
    return rope;
}

static Rope *rope_retain(Rope *rope)
{
    if (rope)
        rope->references++;
    return rope;
}

static void rope_release(Rope *rope)
{
    if (!rope || --rope->references)
        return;
    if (rope->kind == ROPE_LEAF) {
        rope_leaves_live--;
        rope_leaf_bytes_live -= rope->length;
        free(rope->as.leaf.bytes);
    } else {
        rope_release(rope->as.concat.left);
        rope_release(rope->as.concat.right);
    }
    rope_nodes_live--;
    free(rope);
}

static Rope *rope_concat(Rope *left, Rope *right)
{
    if (!left)
        return right;
    if (!right)
        return left;
    Rope *rope = checked_realloc(NULL, sizeof(*rope));
    rope->references = 1;
    rope->length = left->length + right->length;
    rope->kind = ROPE_CONCAT;
    rope->as.concat.left = left;
    rope->as.concat.right = right;
    rope_nodes_live++;
    return rope;
}

static Rope *rope_from_text(const char *text, size_t length)
{
    const size_t chunk_size = 256;
    size_t count = (length + chunk_size - 1) / chunk_size;
    if (!count)
        return NULL;
    Rope **nodes = checked_realloc(NULL, count * sizeof(*nodes));
    size_t index = 0;
    for (size_t offset = 0; offset < length; offset += chunk_size) {
        size_t size = length - offset < chunk_size ? length - offset : chunk_size;
        nodes[index++] = rope_leaf(text + offset, size);
    }
    while (count > 1) {
        size_t output = 0;
        for (size_t input = 0; input < count; input += 2)
            nodes[output++] = input + 1 < count
                                  ? rope_concat(nodes[input], nodes[input + 1])
                                  : nodes[input];
        count = output;
    }
    Rope *result = nodes[0];
    free(nodes);
    return result;
}

static Rope *rope_slice(Rope *rope, size_t start, size_t end)
{
    if (!rope || start == end)
        return NULL;
    if (start == 0 && end == rope->length)
        return rope_retain(rope);
    if (rope->kind == ROPE_LEAF)
        return rope_leaf(rope->as.leaf.bytes + start, end - start);
    size_t left_length = rope->as.concat.left->length;
    if (end <= left_length)
        return rope_slice(rope->as.concat.left, start, end);
    if (start >= left_length)
        return rope_slice(rope->as.concat.right, start - left_length, end - left_length);
    return rope_concat(rope_slice(rope->as.concat.left, start, left_length),
                       rope_slice(rope->as.concat.right, 0, end - left_length));
}

static size_t rope_flatten(Rope *rope, char *destination)
{
    if (!rope)
        return 0;
    if (rope->kind == ROPE_LEAF) {
        memcpy(destination, rope->as.leaf.bytes, rope->length);
        return rope->length;
    }
    size_t left = rope_flatten(rope->as.concat.left, destination);
    return left + rope_flatten(rope->as.concat.right, destination + left);
}

static size_t rope_copy_range(Rope *rope, size_t start, size_t end, char *destination)
{
    if (!rope || start == end)
        return 0;
    if (rope->kind == ROPE_LEAF) {
        memcpy(destination, rope->as.leaf.bytes + start, end - start);
        return end - start;
    }
    size_t left_length = rope->as.concat.left->length;
    if (end <= left_length)
        return rope_copy_range(rope->as.concat.left, start, end, destination);
    if (start >= left_length)
        return rope_copy_range(rope->as.concat.right, start - left_length,
                               end - left_length, destination);
    size_t copied = rope_copy_range(rope->as.concat.left, start, left_length,
                                    destination);
    return copied + rope_copy_range(rope->as.concat.right, 0, end - left_length,
                                    destination + copied);
}

static Snapshot *snapshot_from_rope(Rope *root)
{
    Snapshot *snapshot = checked_realloc(NULL, sizeof(*snapshot));
    *snapshot = (Snapshot){root, NULL, root ? root->length : 0};
    return snapshot;
}

static Snapshot *snapshot_new(const char *text, size_t length)
{
    return snapshot_from_rope(rope_from_text(text, length));
}

static const char *snapshot_text(Snapshot *snapshot)
{
    if (!snapshot->flattened) {
        snapshot->flattened = checked_realloc(NULL, snapshot->length + 1);
        rope_flatten(snapshot->root, snapshot->flattened);
        snapshot->flattened[snapshot->length] = '\0';
    }
    return snapshot->flattened;
}

/* Undo and redo restore a whole snapshot, but the CHANGE they represent is
   usually tiny. Recording it as a whole-buffer replacement made every undo copy
   the entire buffer into the transaction log -- which is retained for the
   session, so 60 undos on a 458 KB file held 27 MB -- write the same bytes to
   the journal, and tell every incremental consumer that all of the buffer
   changed, forcing a full LSP resync and reparse.

   The smallest equivalent replacement is found by skipping the bytes the two
   snapshots already share at each end. Blocks are compared with memcmp rather
   than byte at a time, so the scan runs at memory speed while the copy shrinks
   to what actually differs. */
static size_t common_prefix_length(const char *a, const char *b, size_t limit)
{
    const size_t block = 512;
    size_t at = 0;
    while (at + block <= limit && memcmp(a + at, b + at, block) == 0)
        at += block;
    while (at < limit && a[at] == b[at])
        at += 1;
    return at;
}

static size_t common_suffix_length(const char *a, size_t a_length,
                                   const char *b, size_t b_length, size_t limit)
{
    const size_t block = 512;
    size_t at = 0;
    while (at + block <= limit &&
           memcmp(a + a_length - at - block, b + b_length - at - block, block) == 0)
        at += block;
    while (at < limit && a[a_length - at - 1] == b[b_length - at - 1])
        at += 1;
    return at;
}

static bool utf8_continuation(unsigned char byte)
{
    return byte >= 0x80 && byte < 0xC0;
}

/* The smallest replacement turning `from` into `to`. Both ends are pulled back
   to character boundaries: a delta is a byte range, but consumers translate
   those bytes into line/character positions, and a boundary inside a character
   would give them a coordinate that does not exist. */
static Delta snapshot_delta(Snapshot *from, Snapshot *to)
{
    const char *a = snapshot_text(from);
    const char *b = snapshot_text(to);
    size_t a_length = from->length, b_length = to->length;
    size_t limit = a_length < b_length ? a_length : b_length;
    size_t prefix = common_prefix_length(a, b, limit);
    size_t suffix = common_suffix_length(a, a_length, b, b_length, limit - prefix);
    while (prefix > 0 && utf8_continuation((unsigned char)b[prefix]))
        prefix -= 1;
    while (suffix > 0 && utf8_continuation((unsigned char)b[b_length - suffix]))
        suffix -= 1;
    return (Delta){prefix, a_length - suffix, b_length - prefix - suffix,
                   (char *)(b + prefix)};
}

static bool snapshots_equal(Snapshot *left, Snapshot *right)
{
    return left->length == right->length &&
           (left->length == 0 ||
            memcmp(snapshot_text(left), snapshot_text(right), left->length) == 0);
}

static EditorBuffer *find_buffer(const char *name)
{
    for (size_t i = 0; i < buffer_count; ++i)
        if (strcmp(buffers[i]->name, name) == 0)
            return buffers[i];
    return NULL;
}

static void record_disk_state(EditorBuffer *buffer)
{
    struct stat metadata;
    if (!buffer->path || stat(buffer->path, &metadata) < 0) {
        buffer->disk_state_valid = false;
        buffer->disk_missing = true;
        return;
    }
    buffer->disk_device = metadata.st_dev;
    buffer->disk_inode = metadata.st_ino;
    buffer->disk_size = metadata.st_size;
    buffer->disk_mtime = metadata.st_mtime;
    buffer->disk_mtime_nsec = metadata.st_mtim.tv_nsec;
    buffer->disk_state_valid = true;
    buffer->disk_missing = false;
}

static EditorBuffer *create_buffer(const char *name, const char *text, size_t length)
{
    if (find_buffer(name))
        return NULL;
    EditorBuffer *buffer = checked_realloc(NULL, sizeof(*buffer));
    *buffer = (EditorBuffer){0};
    buffer->name = copy_c_string(name);
    buffer->snapshot = snapshot_new(text, length);
    buffer->initial_length = length;
    if (buffer_count == buffer_capacity) {
        buffer_capacity = buffer_capacity ? buffer_capacity * 2 : 8;
        buffers = checked_realloc(buffers, buffer_capacity * sizeof(*buffers));
    }
    buffers[buffer_count++] = buffer;
    return buffer;
}

static EditorBuffer *fork_buffer(const char *name, EditorBuffer *source)
{
    if (find_buffer(name))
        return NULL;
    EditorBuffer *buffer = checked_realloc(NULL, sizeof(*buffer));
    *buffer = (EditorBuffer){0};
    buffer->name = copy_c_string(name);
    buffer->snapshot = snapshot_from_rope(rope_retain(source->snapshot->root));
    buffer->initial_length = source->snapshot->length;
    if (buffer_count == buffer_capacity) {
        buffer_capacity = buffer_capacity ? buffer_capacity * 2 : 8;
        buffers = checked_realloc(buffers, buffer_capacity * sizeof(*buffers));
    }
    buffers[buffer_count++] = buffer;
    return buffer;
}

static void select_buffer(EditorBuffer *buffer)
{
    if (active_client_buffer_slot && *active_client_buffer_slot != buffer) {
        EditorBuffer *previous = *active_client_buffer_slot;
        if (previous && previous->viewers)
            previous->viewers--;
        buffer->viewers++;
        *active_client_buffer_slot = buffer;
    }
    active_buffer = buffer;
}

static void snapshot_free(Snapshot *snapshot);
static void stack_clear(Snapshot **stack, size_t *count);

static void destroy_buffer(EditorBuffer *buffer)
{
    for (size_t grammar = 0; grammar < 2; ++grammar) {
        ts_tree_delete(buffer->syntax_trees[grammar]);
        free(buffer->syntax_texts[grammar]);
        free(buffer->syntax_changed_ranges[grammar]);
    }
    snapshot_free(buffer->snapshot);
    snapshot_free(buffer->saved_snapshot);
    stack_clear(buffer->undos, &buffer->undo_length);
    stack_clear(buffer->redos, &buffer->redo_length);
    free(buffer->undos);
    free(buffer->redos);
    for (size_t i = 0; i < buffer->history_length; ++i) {
        free(buffer->history[i].author);
        free(buffer->history[i].kind);
        for (size_t delta = 0; delta < buffer->history[i].delta_count; ++delta)
            free(buffer->history[i].deltas[delta].text);
        free(buffer->history[i].deltas);
    }
    free(buffer->history);
    if (buffer->journal)
        fclose(buffer->journal);
    free(buffer->journal_path);
    free(buffer->path);
    free(buffer->name);
    free(buffer);
}

static void snapshot_free(Snapshot *snapshot)
{
    if (!snapshot)
        return;
    rope_release(snapshot->root);
    free(snapshot->flattened);
    free(snapshot);
}

static void stack_push(Snapshot ***stack, size_t *count, size_t *capacity, Snapshot *snapshot)
{
    if (*count == *capacity) {
        *capacity = *capacity ? *capacity * 2 : 8;
        *stack = checked_realloc(*stack, *capacity * sizeof(**stack));
    }
    (*stack)[(*count)++] = snapshot;
}

static void stack_clear(Snapshot **stack, size_t *count)
{
    while (*count)
        snapshot_free(stack[--(*count)]);
}

static void log_change(const char *author, const char *kind,
                       const Delta *deltas, size_t delta_count)
{
    if (log_count == log_capacity) {
        log_capacity = log_capacity ? log_capacity * 2 : 8;
        log_entries = checked_realloc(log_entries, log_capacity * sizeof(*log_entries));
    }
    Delta *copy = checked_realloc(NULL, delta_count * sizeof(*copy));
    for (size_t i = 0; i < delta_count; ++i) {
        copy[i] = deltas[i];
        copy[i].text = checked_realloc(NULL, deltas[i].new_length + 1);
        if (deltas[i].new_length)
            memcpy(copy[i].text, deltas[i].text, deltas[i].new_length);
        copy[i].text[deltas[i].new_length] = '\0';
    }
    log_entries[log_count++] = (LogEntry){buffer_version, copy_c_string(author),
                                          copy_c_string(kind), copy, delta_count,
                                          current->length};
}

static s7_pointer core_error(s7_scheme *sc, const char *type, const char *message)
{
    return s7_error(sc, s7_make_symbol(sc, type),
                    s7_list(sc, 1, s7_make_string(sc, message)));
}

/* Accumulate a Scheme list across many allocations.

   A list held only in a C local is invisible to the collector. Every s7
   allocation can collect, and s7 keeps only recently allocated cells alive on
   its temporaries, so a long accumulation loop will eventually have the head
   of its own list freed underneath it -- which surfaces much later as
   <free cell!> entries in an otherwise well-formed result. Any primitive whose
   result grows with the buffer, the history, or a query match count has to
   keep its accumulator somewhere the collector can see. */
typedef struct {
    s7_pointer list;
    s7_int location;
} ListBuilder;

static void list_builder_open(s7_scheme *sc, ListBuilder *builder)
{
    builder->list = s7_nil(sc);
    builder->location = s7_gc_protect(sc, builder->list);
}

/* `value` is consed on immediately, so it is still among s7's temporaries. */
static void list_builder_push(s7_scheme *sc, ListBuilder *builder, s7_pointer value)
{
    builder->list = s7_cons(sc, value, builder->list);
    s7_gc_protect_via_location(sc, builder->list, builder->location);
}

static s7_pointer list_builder_close(s7_scheme *sc, ListBuilder *builder)
{
    s7_pointer list = builder->list;
    s7_gc_unprotect_at(sc, builder->location);
    return list;
}

static bool write_u64(FILE *file, uint64_t value)
{
    unsigned char bytes[8];
    for (size_t i = 0; i < 8; ++i)
        bytes[i] = (unsigned char)(value >> (i * 8));
    return fwrite(bytes, 1, sizeof(bytes), file) == sizeof(bytes);
}

static bool journal_write_body(FILE *file, const char *author, const char *kind,
                               const Delta *deltas, size_t delta_count,
                               size_t resulting_length, s7_int version)
{
    size_t author_length = strlen(author), kind_length = strlen(kind);
    bool okay = write_u64(file, (uint64_t)version) &&
                write_u64(file, (uint64_t)author_length) &&
                fwrite(author, 1, author_length, file) == author_length &&
                write_u64(file, (uint64_t)kind_length) &&
                fwrite(kind, 1, kind_length, file) == kind_length &&
                write_u64(file, (uint64_t)delta_count) &&
                write_u64(file, (uint64_t)resulting_length);
    for (size_t i = 0; okay && i < delta_count; ++i)
        okay = write_u64(file, (uint64_t)deltas[i].start) &&
               write_u64(file, (uint64_t)deltas[i].old_end) &&
               write_u64(file, (uint64_t)deltas[i].new_length) &&
               fwrite(deltas[i].text, 1, deltas[i].new_length, file) ==
                   deltas[i].new_length;
    return okay;
}

static bool flush_durable(FILE *file)
{
    return fflush(file) == 0 && fsync(fileno(file)) == 0;
}

static bool journal_write_transaction(EditorBuffer *buffer, const char *author,
                                      const char *kind, const Delta *deltas,
                                      size_t delta_count, size_t resulting_length,
                                      s7_int version)
{
    if (!buffer->journal)
        return true;
    return fputc('T', buffer->journal) != EOF &&
           journal_write_body(buffer->journal, author, kind, deltas, delta_count,
                              resulting_length, version) &&
           flush_durable(buffer->journal);
}

static bool journal_write_prepare(EditorBuffer *buffer, const char *group,
                                  const char *author, const Delta *deltas,
                                  size_t delta_count, size_t resulting_length,
                                  s7_int version)
{
    size_t group_length = strlen(group);
    size_t path_length = strlen(changeset_ledger_path);
    size_t id_length = strlen(changeset_ledger_id);
    FILE *file = buffer->journal;
    return fputc('P', file) != EOF &&
           write_u64(file, group_length) &&
           fwrite(group, 1, group_length, file) == group_length &&
           write_u64(file, path_length) &&
           fwrite(changeset_ledger_path, 1, path_length, file) == path_length &&
           write_u64(file, id_length) &&
           fwrite(changeset_ledger_id, 1, id_length, file) == id_length &&
           journal_write_body(file, author, group, deltas, delta_count,
                              resulting_length, version) &&
           flush_durable(file);
}

static bool ledger_write_commit(const char *group)
{
    size_t length = strlen(group);
    return fputc('C', changeset_ledger) != EOF && write_u64(changeset_ledger, length) &&
           fwrite(group, 1, length, changeset_ledger) == length &&
           flush_durable(changeset_ledger);
}

static s7_pointer core_journal_ledger_enable(s7_scheme *sc, s7_pointer args)
{
    s7_pointer path = s7_car(args);
    if (!s7_is_string(path))
        return s7_wrong_type_arg_error(sc, "core-journal-ledger-enable", 1, path, "a string");
    if (changeset_ledger)
        return core_error(sc, "journal-ledger-active", "a changeset ledger is already active");
    FILE *file = fopen(s7_string(path), "wb");
    if (!file)
        return core_error(sc, "file-error", strerror(errno));
    struct timespec now;
    clock_gettime(CLOCK_REALTIME, &now);
    char identity[96];
    snprintf(identity, sizeof(identity), "%lld-%lld-%ld", (long long)getpid(),
             (long long)now.tv_sec, now.tv_nsec);
    const char magic[] = "KMACSL1\n";
    size_t identity_length = strlen(identity);
    bool okay = fwrite(magic, 1, sizeof(magic) - 1, file) == sizeof(magic) - 1 &&
                write_u64(file, identity_length) &&
                fwrite(identity, 1, identity_length, file) == identity_length &&
                flush_durable(file);
    if (!okay) {
        int saved = errno;
        fclose(file);
        return core_error(sc, "file-error", strerror(saved));
    }
    changeset_ledger = file;
    changeset_ledger_path = copy_c_string(s7_string(path));
    changeset_ledger_id = copy_c_string(identity);
    return s7_make_string(sc, changeset_ledger_path);
}

static s7_pointer core_journal_enable(s7_scheme *sc, s7_pointer args)
{
    s7_pointer path = s7_car(args);
    if (!s7_is_string(path))
        return s7_wrong_type_arg_error(sc, "core-journal-enable", 1, path, "a string");
    if (active_buffer->journal)
        return core_error(sc, "journal-active", "the current buffer already has a journal");
    FILE *file = fopen(s7_string(path), "wb");
    if (!file)
        return core_error(sc, "file-error", strerror(errno));
    const char magic[] = "KMACSJ1\n";
    const char *text = snapshot_text(current);
    bool okay = fwrite(magic, 1, sizeof(magic) - 1, file) == sizeof(magic) - 1 &&
                fputc('S', file) != EOF && write_u64(file, (uint64_t)current->length) &&
                fwrite(text, 1, current->length, file) == current->length &&
                flush_durable(file);
    if (!okay) {
        int saved = errno;
        fclose(file);
        return core_error(sc, "file-error", strerror(saved));
    }
    active_buffer->journal = file;
    active_buffer->journal_path = copy_c_string(s7_string(path));
    return s7_make_string(sc, active_buffer->journal_path);
}

static s7_pointer core_journal_disable(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!active_buffer->journal)
        return core_error(sc, "journal-inactive", "the current buffer has no journal");
    if (fclose(active_buffer->journal) != 0) {
        active_buffer->journal = NULL;
        return core_error(sc, "file-error", strerror(errno));
    }
    active_buffer->journal = NULL;
    free(active_buffer->journal_path);
    active_buffer->journal_path = NULL;
    return s7_t(sc);
}

#define MAX_SHARED_REGISTER_SIZE (16u * 1024u * 1024u)

static bool valid_shared_register_name(const char *name, size_t length)
{
    if (!length || length > 128)
        return false;
    for (size_t i = 0; i < length; ++i) {
        unsigned char c = (unsigned char)name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'))
            return false;
    }
    return strcmp(name, ".") != 0 && strcmp(name, "..") != 0;
}

static char *shared_register_path(const char *name, const char *suffix)
{
    size_t dir_length = strlen(shared_register_dir), name_length = strlen(name);
    size_t suffix_length = strlen(suffix);
    char *path = checked_realloc(NULL, dir_length + name_length + suffix_length + 2);
    snprintf(path, dir_length + name_length + suffix_length + 2, "%s/%s%s",
             shared_register_dir, name, suffix);
    return path;
}

static s7_pointer core_shared_register_configure(s7_scheme *sc, s7_pointer args)
{
    s7_pointer path_value = s7_car(args);
    if (!s7_is_string(path_value))
        return s7_wrong_type_arg_error(sc, "core-shared-register-configure", 1,
                                       path_value, "a string");
    const char *path = s7_string(path_value);
    if (!*path)
        return core_error(sc, "invalid-path", "shared register directory is empty");
    if (mkdir(path, S_IRWXU) < 0 && errno != EEXIST)
        return core_error(sc, "file-error", strerror(errno));
    struct stat metadata;
    if (stat(path, &metadata) < 0)
        return core_error(sc, "file-error", strerror(errno));
    if (!S_ISDIR(metadata.st_mode) || metadata.st_uid != geteuid() ||
        (metadata.st_mode & (S_IRWXG | S_IRWXO)) != 0)
        return core_error(sc, "unsafe-directory",
                          "shared register directory must be owner-only");
    free(shared_register_dir);
    shared_register_dir = copy_c_string(path);
    return s7_make_string(sc, shared_register_dir);
}

static bool shared_register_arguments(s7_scheme *sc, const char *procedure,
                                      s7_pointer name_value, const char **name)
{
    if (!s7_is_string(name_value)) {
        s7_wrong_type_arg_error(sc, procedure, 1, name_value, "a string");
        return false;
    }
    if (!shared_register_dir) {
        core_error(sc, "shared-register-unconfigured", "shared register bank is not configured");
        return false;
    }
    *name = s7_string(name_value);
    if (!valid_shared_register_name(*name, (size_t)s7_string_length(name_value))) {
        core_error(sc, "invalid-register-name", "shared register name is not path-safe");
        return false;
    }
    return true;
}

static s7_pointer core_shared_register_write(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name_value = s7_car(args), data_value = s7_cadr(args);
    const char *name = NULL;
    if (!shared_register_arguments(sc, "core-shared-register-write", name_value, &name))
        return s7_f(sc);
    if (!s7_is_string(data_value))
        return s7_wrong_type_arg_error(sc, "core-shared-register-write", 2,
                                       data_value, "a string");
    size_t length = (size_t)s7_string_length(data_value);
    if (length > MAX_SHARED_REGISTER_SIZE)
        return core_error(sc, "input-too-large", "shared register exceeds 16 MiB");
    char *temporary = shared_register_path(name, ".tmp-XXXXXX");
    char *target = shared_register_path(name, "");
    int fd = mkstemp(temporary);
    if (fd < 0) {
        free(temporary);
        free(target);
        return core_error(sc, "file-error", strerror(errno));
    }
    bool okay = fchmod(fd, S_IRUSR | S_IWUSR) == 0;
    const char *bytes = s7_string(data_value);
    size_t written = 0;
    while (okay && written < length) {
        ssize_t count = write(fd, bytes + written, length - written);
        if (count > 0)
            written += (size_t)count;
        else if (count < 0 && errno == EINTR)
            continue;
        else
            okay = false;
    }
    if (okay && fsync(fd) < 0)
        okay = false;
    if (close(fd) < 0)
        okay = false;
    if (okay)
        okay = rename(temporary, target) == 0;
    if (okay) {
        int directory = open(shared_register_dir, O_RDONLY | O_DIRECTORY);
        if (directory < 0)
            okay = false;
        else {
            if (fsync(directory) < 0)
                okay = false;
            if (close(directory) < 0)
                okay = false;
        }
    }
    int saved = errno;
    if (!okay)
        unlink(temporary);
    free(temporary);
    free(target);
    if (!okay)
        return core_error(sc, "file-error", strerror(saved));
    return s7_t(sc);
}

static s7_pointer core_shared_register_read(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name_value = s7_car(args);
    const char *name = NULL;
    if (!shared_register_arguments(sc, "core-shared-register-read", name_value, &name))
        return s7_f(sc);
    char *path = shared_register_path(name, "");
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    free(path);
    if (fd < 0) {
        if (errno == ENOENT)
            return s7_f(sc);
        return core_error(sc, "file-error", strerror(errno));
    }
    struct stat metadata;
    if (fstat(fd, &metadata) < 0 || !S_ISREG(metadata.st_mode) || metadata.st_size < 0 ||
        (uint64_t)metadata.st_size > MAX_SHARED_REGISTER_SIZE) {
        close(fd);
        return core_error(sc, "invalid-register", "shared register is not a bounded regular file");
    }
    size_t length = (size_t)metadata.st_size, used = 0;
    char *bytes = checked_realloc(NULL, length + 1);
    while (used < length) {
        ssize_t count = read(fd, bytes + used, length - used);
        if (count > 0)
            used += (size_t)count;
        else if (count < 0 && errno == EINTR)
            continue;
        else
            break;
    }
    int saved = errno;
    bool okay = used == length;
    if (close(fd) < 0) {
        saved = errno;
        okay = false;
    }
    if (!okay) {
        free(bytes);
        return core_error(sc, "file-error", strerror(saved));
    }
    bytes[length] = '\0';
    s7_pointer result = s7_make_string_with_length(sc, bytes, (s7_int)length);
    free(bytes);
    return result;
}

/* ---- cross-session workspace registry (DESIGN §9.6) -------------------- */

#define MAX_WORKSPACE_INFO (1024u * 1024u)

static char *session_directory_path(void)
{
    const char *slash = session_socket_path ? strrchr(session_socket_path, '/') : NULL;
    size_t length = slash ? (size_t)(slash - session_socket_path) : 1;
    if (slash == session_socket_path)
        length = 1;
    char *result = checked_realloc(NULL, length + 1);
    if (slash == session_socket_path)
        result[0] = '/';
    else if (slash)
        memcpy(result, session_socket_path, length);
    else
        result[0] = '.';
    result[length] = '\0';
    return result;
}

static char *workspace_advertisement_path(const char *socket_path)
{
    size_t length = strlen(socket_path);
    char *path = checked_realloc(NULL, length + sizeof(".kmacs"));
    memcpy(path, socket_path, length);
    memcpy(path + length, ".kmacs", sizeof(".kmacs"));
    return path;
}

static s7_pointer core_workspace_announce(s7_scheme *sc, s7_pointer args)
{
    s7_pointer info = s7_car(args);
    if (!s7_is_string(info))
        return s7_wrong_type_arg_error(sc, "core-workspace-announce", 1, info, "a string");
    if (!session_socket_path)
        return core_error(sc, "no-session", "workspace advertisement requires a session");
    size_t length = (size_t)s7_string_length(info);
    if (length > MAX_WORKSPACE_INFO)
        return core_error(sc, "input-too-large", "workspace advertisement exceeds 1 MiB");
    char *target = workspace_advertisement_path(session_socket_path);
    size_t target_length = strlen(target);
    char *temporary = checked_realloc(NULL, target_length + sizeof(".tmp-XXXXXX"));
    memcpy(temporary, target, target_length);
    memcpy(temporary + target_length, ".tmp-XXXXXX", sizeof(".tmp-XXXXXX"));
    int fd = mkstemp(temporary);
    bool okay = fd >= 0;
    if (okay)
        okay = fchmod(fd, S_IRUSR | S_IWUSR) == 0;
    size_t written = 0;
    while (okay && written < length) {
        ssize_t count = write(fd, s7_string(info) + written, length - written);
        if (count > 0)
            written += (size_t)count;
        else if (count < 0 && errno == EINTR)
            continue;
        else
            okay = false;
    }
    if (okay)
        okay = fsync(fd) == 0;
    if (fd >= 0 && close(fd) < 0)
        okay = false;
    if (okay)
        okay = rename(temporary, target) == 0;
    if (okay) {
        char *directory_path = session_directory_path();
        int directory = open(directory_path, O_RDONLY | O_DIRECTORY);
        free(directory_path);
        okay = directory >= 0 && fsync(directory) == 0;
        if (directory >= 0 && close(directory) < 0)
            okay = false;
    }
    int saved = errno;
    if (!okay)
        unlink(temporary);
    free(temporary);
    free(target);
    if (!okay)
        return core_error(sc, "file-error", strerror(saved));
    return s7_t(sc);
}

static s7_pointer workspace_info_value(s7_scheme *sc, const char *path)
{
    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0)
        return s7_f(sc);
    struct stat metadata;
    if (fstat(fd, &metadata) < 0 || !S_ISREG(metadata.st_mode) ||
        metadata.st_uid != geteuid() || metadata.st_size < 0 ||
        (uint64_t)metadata.st_size > MAX_WORKSPACE_INFO) {
        close(fd);
        return s7_f(sc);
    }
    size_t length = (size_t)metadata.st_size, offset = 0;
    char *bytes = checked_realloc(NULL, length + 1);
    while (offset < length) {
        ssize_t count = read(fd, bytes + offset, length - offset);
        if (count > 0)
            offset += (size_t)count;
        else if (count < 0 && errno == EINTR)
            continue;
        else
            break;
    }
    close(fd);
    s7_pointer result = offset == length ? s7_make_string_with_length(sc, bytes, (s7_int)length)
                                         : s7_f(sc);
    free(bytes);
    return result;
}

static s7_pointer core_workspace_sessions(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!session_socket_path)
        return core_error(sc, "no-session", "workspace discovery requires a session");
    char *directory = session_directory_path();
    DIR *entries = opendir(directory);
    if (!entries) {
        free(directory);
        return core_error(sc, "file-error", strerror(errno));
    }
    ListBuilder result;
    list_builder_open(sc, &result);
    struct dirent *entry;
    while ((entry = readdir(entries))) {
        if (entry->d_name[0] == '.')
            continue;
        size_t path_length = strlen(directory) + strlen(entry->d_name) + 2;
        char *path = checked_realloc(NULL, path_length);
        snprintf(path, path_length, "%s/%s", directory, entry->d_name);
        struct stat metadata;
        if (lstat(path, &metadata) == 0 && S_ISSOCK(metadata.st_mode) &&
            metadata.st_uid == geteuid()) {
            char *advertisement = workspace_advertisement_path(path);
            s7_pointer info = workspace_info_value(sc, advertisement);
            free(advertisement);
            list_builder_push(sc, &result,
                              s7_list(sc, 2, s7_make_string(sc, entry->d_name), info));
        }
        free(path);
    }
    closedir(entries);
    free(directory);
    s7_pointer reversed = s7_reverse(sc, result.list);
    list_builder_close(sc, &result);
    return reversed;
}

static s7_pointer core_workspace_reap(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!session_socket_path)
        return core_error(sc, "no-session", "workspace reaping requires a session");
    char *directory = session_directory_path();
    DIR *entries = opendir(directory);
    if (!entries) {
        free(directory);
        return core_error(sc, "file-error", strerror(errno));
    }
    s7_int reaped = 0;
    struct dirent *entry;
    while ((entry = readdir(entries))) {
        size_t length = strlen(entry->d_name);
        if (length <= 6 || strcmp(entry->d_name + length - 6, ".kmacs") != 0)
            continue;
        size_t path_length = strlen(directory) + length + 2;
        char *advertisement = checked_realloc(NULL, path_length);
        char *socket = checked_realloc(NULL, path_length - 6);
        snprintf(advertisement, path_length, "%s/%s", directory, entry->d_name);
        snprintf(socket, path_length - 6, "%s/%.*s", directory, (int)(length - 6), entry->d_name);
        struct stat socket_metadata, ad_metadata;
        if (lstat(socket, &socket_metadata) < 0 && errno == ENOENT &&
            lstat(advertisement, &ad_metadata) == 0 && S_ISREG(ad_metadata.st_mode) &&
            ad_metadata.st_uid == geteuid() && unlink(advertisement) == 0)
            reaped++;
        free(socket);
        free(advertisement);
    }
    closedir(entries);
    free(directory);
    return s7_make_integer(sc, reaped);
}

static s7_pointer core_buffer_text(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_string_with_length(sc, snapshot_text(current), (s7_int)current->length);
}

static s7_pointer core_buffer_version(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_integer(sc, buffer_version);
}

static s7_pointer core_buffer_length(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_integer(sc, (s7_int)current->length);
}

static s7_pointer core_buffer_name(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_string(sc, active_buffer->name);
}

static s7_pointer core_buffer_names(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    ListBuilder result;
    list_builder_open(sc, &result);
    for (size_t i = buffer_count; i > 0; --i)
        list_builder_push(sc, &result, s7_make_string(sc, buffers[i - 1]->name));
    return list_builder_close(sc, &result);
}

static s7_pointer core_buffer_path(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return active_buffer->path ? s7_make_string(sc, active_buffer->path) : s7_f(sc);
}

static s7_pointer core_buffer_modified(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_make_boolean(sc, active_buffer->modified);
}

static bool read_file_bytes(const char *path, char **bytes, size_t *length,
                            const char **reason);

static s7_pointer core_buffer_saved_text(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!active_buffer->saved_snapshot)
        return s7_f(sc);
    return s7_make_string_with_length(sc, snapshot_text(active_buffer->saved_snapshot),
                                      (s7_int)active_buffer->saved_snapshot->length);
}

static s7_pointer core_buffer_disk_text(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!active_buffer->path)
        return core_error(sc, "no-file", "buffer is not backed by a file");
    char *bytes = NULL;
    size_t length = 0;
    const char *reason = NULL;
    if (!read_file_bytes(active_buffer->path, &bytes, &length, &reason))
        return core_error(sc, "file-error", reason ? reason : strerror(errno));
    s7_pointer result = s7_make_string_with_length(sc, bytes, (s7_int)length);
    free(bytes);
    return result;
}

/* A file the editor cannot finish reading is one it must not start reading.
   This grew until EOF, which two ordinary paths never reach: opening a FIFO
   blocks in fopen until a writer appears, and /dev/zero returns bytes forever
   until the allocator gives up. Either one wedges a session that has a single
   thread and no timeout, on a path an ordinary `:edit` typo can produce -- and
   in a server that is every attached client, not one.

   So the descriptor is opened NON-BLOCKING, which is what makes a readerless
   FIFO return instead of wait, its kind is checked before a byte is read, and
   the growth loop is bounded. The bound is not size policy: a regular file can
   still report a size that is a lie -- /proc entries report zero and then hand
   over kilobytes -- so termination cannot rest on st_size being true. */
#define MAXIMUM_FILE_BYTES ((size_t)256 * 1024 * 1024)

static bool read_file_bytes(const char *path, char **bytes, size_t *length,
                            const char **reason)
{
    if (reason)
        *reason = NULL;
    int descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    if (descriptor < 0)
        return false;
    struct stat metadata;
    if (fstat(descriptor, &metadata) < 0) {
        int saved = errno;
        close(descriptor);
        errno = saved;
        return false;
    }
    if (!S_ISREG(metadata.st_mode)) {
        close(descriptor);
        if (reason)
            *reason = "not a regular file";
        errno = EINVAL;
        return false;
    }
    if (metadata.st_size > 0 && (size_t)metadata.st_size > MAXIMUM_FILE_BYTES) {
        close(descriptor);
        if (reason)
            *reason = "file is too large to open";
        errno = EFBIG;
        return false;
    }
    size_t space = 4096;
    if (metadata.st_size > 0 && (size_t)metadata.st_size + 1 > space)
        space = (size_t)metadata.st_size + 1;
    size_t used = 0;
    char *result = checked_realloc(NULL, space);
    for (;;) {
        if (used == space) {
            if (space >= MAXIMUM_FILE_BYTES) {
                close(descriptor);
                free(result);
                if (reason)
                    *reason = "file is too large to open";
                errno = EFBIG;
                return false;
            }
            space = space > MAXIMUM_FILE_BYTES / 2 ? MAXIMUM_FILE_BYTES : space * 2;
            result = checked_realloc(result, space);
        }
        ssize_t count = read(descriptor, result + used, space - used);
        if (count == 0)
            break;
        if (count < 0) {
            if (errno == EINTR)
                continue;
            int saved = errno;
            close(descriptor);
            free(result);
            errno = saved;
            return false;
        }
        used += (size_t)count;
    }
    close(descriptor);
    *bytes = result;
    *length = used;
    return true;
}

static s7_pointer core_buffer_open(s7_scheme *sc, s7_pointer args)
{
    s7_pointer path = s7_car(args);
    if (!s7_is_string(path))
        return s7_wrong_type_arg_error(sc, "core-buffer-open", 1, path, "a string");
    const char *file_path = s7_string(path);
    if (!*file_path)
        return core_error(sc, "invalid-path", "file path must not be empty");
    EditorBuffer *existing = find_buffer(file_path);
    if (existing) {
        select_buffer(existing);
        return s7_make_string(sc, existing->name);
    }
    char *bytes = NULL;
    size_t length = 0;
    const char *reason = NULL;
    if (!read_file_bytes(file_path, &bytes, &length, &reason))
        return core_error(sc, "file-error", reason ? reason : strerror(errno));
    EditorBuffer *buffer = create_buffer(file_path, bytes, length);
    free(bytes);
    buffer->path = copy_c_string(file_path);
    buffer->saved_snapshot = snapshot_from_rope(rope_retain(buffer->snapshot->root));
    record_disk_state(buffer);
    select_buffer(buffer);
    return s7_make_string(sc, buffer->name);
}

/* The real file behind a symlink, or NULL when the path is not one -- and
   also NULL for a DANGLING link, where there is no real file to land on and
   creating the name as given is the only thing left to do. */
static char *resolved_save_path(const char *path)
{
    struct stat metadata;
    if (lstat(path, &metadata) != 0 || !S_ISLNK(metadata.st_mode))
        return NULL;
    return realpath(path, NULL);
}

static s7_pointer core_buffer_save(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!active_buffer->path)
        return core_error(sc, "no-file", "buffer is not backed by a file");
    /* Saving through a SYMLINK must not eat the symlink. The atomic technique
       -- write a temporary file, rename it over the target -- replaces
       whatever the name refers to, and for a symlink that is the LINK and not
       the file it points at. A dotfile symlinked into a repository is the
       ordinary case: you save, the link quietly becomes a regular file, the
       repository stops seeing your edits, and nothing says why. So the link is
       resolved first and the rename lands on the real file. Resolving also
       puts the temporary alongside its target, which the rename needs anyway
       -- the two must be on one filesystem. */
    char *resolved = resolved_save_path(active_buffer->path);
    const char *target = resolved ? resolved : active_buffer->path;
    size_t path_length = strlen(target);
    char *temporary = checked_realloc(NULL, path_length + 32);
    snprintf(temporary, path_length + 32, "%s.kmacs-save-XXXXXX", target);
    int descriptor = mkstemp(temporary);
    if (descriptor < 0) {
        free(temporary);
        free(resolved);
        return core_error(sc, "file-error", strerror(errno));
    }
    struct stat metadata;
    if (stat(target, &metadata) == 0)
        (void)fchmod(descriptor, metadata.st_mode & 07777);
    const char *text = snapshot_text(current);
    size_t written = 0;
    bool failed = false;
    while (written < current->length) {
        ssize_t count = write(descriptor, text + written, current->length - written);
        if (count < 0) {
            if (errno == EINTR)
                continue;
            failed = true;
            break;
        }
        written += (size_t)count;
    }
    if (!failed && fsync(descriptor) < 0)
        failed = true;
    if (close(descriptor) < 0)
        failed = true;
    if (!failed && rename(temporary, target) < 0)
        failed = true;
    if (failed) {
        int saved = errno;
        unlink(temporary);
        free(temporary);
        free(resolved);
        return core_error(sc, "file-error", strerror(saved));
    }
    free(temporary);
    free(resolved);
    snapshot_free(active_buffer->saved_snapshot);
    active_buffer->saved_snapshot = snapshot_from_rope(rope_retain(current->root));
    active_buffer->modified = false;
    record_disk_state(active_buffer);
    return s7_make_string(sc, active_buffer->path);
}

static s7_pointer core_buffer_create(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    s7_pointer text = s7_cadr(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-buffer-create", 1, name, "a string");
    if (!s7_is_string(text))
        return s7_wrong_type_arg_error(sc, "core-buffer-create", 2, text, "a string");
    if (s7_string_length(name) == 0)
        return core_error(sc, "invalid-buffer-name", "buffer name must not be empty");
    EditorBuffer *buffer = create_buffer(s7_string(name), s7_string(text),
                                         (size_t)s7_string_length(text));
    if (!buffer)
        return core_error(sc, "buffer-exists", "buffer name already exists");
    return s7_make_string(sc, buffer->name);
}

static s7_pointer core_buffer_switch(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-buffer-switch", 1, name, "a string");
    EditorBuffer *buffer = find_buffer(s7_string(name));
    if (!buffer)
        return core_error(sc, "unknown-buffer", "buffer does not exist");
    select_buffer(buffer);
    return s7_make_string(sc, buffer->name);
}

static s7_pointer core_buffer_fork(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-buffer-fork", 1, name, "a string");
    if (s7_string_length(name) == 0)
        return core_error(sc, "invalid-buffer-name", "buffer name must not be empty");
    EditorBuffer *buffer = fork_buffer(s7_string(name), active_buffer);
    if (!buffer)
        return core_error(sc, "buffer-exists", "buffer name already exists");
    select_buffer(buffer);
    return s7_make_string(sc, buffer->name);
}

static s7_pointer core_buffer_delete(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-buffer-delete", 1, name, "a string");
    EditorBuffer *buffer = find_buffer(s7_string(name));
    if (!buffer)
        return core_error(sc, "unknown-buffer", "buffer does not exist");
    if (buffer == active_buffer || buffer->viewers)
        return core_error(sc, "buffer-in-use", "buffer is still viewed by a client");
    if (strcmp(buffer->name, "*scratch*") == 0)
        return core_error(sc, "protected-buffer", "the scratch buffer cannot be deleted");
    size_t index = 0;
    while (buffers[index] != buffer)
        ++index;
    memmove(buffers + index, buffers + index + 1,
            (buffer_count - index - 1) * sizeof(*buffers));
    buffer_count--;
    destroy_buffer(buffer);
    return s7_t(sc);
}

static s7_pointer core_storage_stats(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_list(sc, 4, s7_make_integer(sc, (s7_int)rope_nodes_live),
                   s7_make_integer(sc, (s7_int)rope_leaves_live),
                   s7_make_integer(sc, (s7_int)rope_leaf_bytes_live),
                   s7_make_integer(sc, (s7_int)(undo_count + redo_count + 1)));
}

static s7_pointer core_byte_length(s7_scheme *sc, s7_pointer args)
{
    s7_pointer value = s7_car(args);
    if (!s7_is_string(value))
        return s7_wrong_type_arg_error(sc, "core-byte-length", 1, value, "a string");
    return s7_make_integer(sc, s7_string_length(value));
}

static s7_pointer core_buffer_slice(s7_scheme *sc, s7_pointer args)
{
    s7_pointer start_value = s7_car(args);
    s7_pointer end_value = s7_cadr(args);
    if (!s7_is_integer(start_value))
        return s7_wrong_type_arg_error(sc, "core-buffer-slice", 1, start_value, "an integer");
    if (!s7_is_integer(end_value))
        return s7_wrong_type_arg_error(sc, "core-buffer-slice", 2, end_value, "an integer");
    s7_int start = s7_integer(start_value);
    s7_int end = s7_integer(end_value);
    if (start < 0 || end < start || (size_t)end > current->length)
        return core_error(sc, "invalid-range", "slice byte range is outside the buffer");
    size_t length = (size_t)(end - start);
    char *bytes = checked_realloc(NULL, length ? length : 1);
    rope_copy_range(current->root, (size_t)start, (size_t)end, bytes);
    s7_pointer result = s7_make_string_with_length(sc, bytes, (s7_int)length);
    free(bytes);
    return result;
}

static uint32_t decode_utf8(const unsigned char *text, size_t remaining, size_t *width)
{
    unsigned char a = text[0];
    if (a < 0x80) {
        *width = 1;
        return a;
    }
    if (remaining >= 2 && a >= 0xC2 && a <= 0xDF && (text[1] & 0xC0) == 0x80) {
        *width = 2;
        return ((uint32_t)(a & 0x1F) << 6) | (uint32_t)(text[1] & 0x3F);
    }
    if (remaining >= 3 && (text[1] & 0xC0) == 0x80 && (text[2] & 0xC0) == 0x80 &&
        ((a >= 0xE1 && a <= 0xEC) || (a >= 0xEE && a <= 0xEF) ||
         (a == 0xE0 && text[1] >= 0xA0) || (a == 0xED && text[1] <= 0x9F))) {
        *width = 3;
        return ((uint32_t)(a & 0x0F) << 12) | ((uint32_t)(text[1] & 0x3F) << 6) |
               (uint32_t)(text[2] & 0x3F);
    }
    if (remaining >= 4 && (text[1] & 0xC0) == 0x80 && (text[2] & 0xC0) == 0x80 &&
        (text[3] & 0xC0) == 0x80 &&
        ((a >= 0xF1 && a <= 0xF3) || (a == 0xF0 && text[1] >= 0x90) ||
         (a == 0xF4 && text[1] <= 0x8F))) {
        *width = 4;
        return ((uint32_t)(a & 0x07) << 18) | ((uint32_t)(text[1] & 0x3F) << 12) |
               ((uint32_t)(text[2] & 0x3F) << 6) | (uint32_t)(text[3] & 0x3F);
    }
    *width = 1;
    return 0xFFFD;
}

/* Byte offsets at which lines begin: 0, then one past every newline. Policy
   for line addressing lives in Scheme, but *finding* the newlines is a memchr
   loop, and doing it a byte at a time through the interpreter costs 89 ms on a
   1.3 MB file -- inside a render frame, because the LSP diagnostic overlay has
   to locate every diagnostic in the text as it stands right now. That is the
   latency clause of the boundary rule, and nothing else here needs to be
   native: the vector is a pure function of the string. */
static s7_pointer core_line_starts(s7_scheme *sc, s7_pointer args)
{
    s7_pointer value = s7_car(args);
    if (!s7_is_string(value))
        return s7_wrong_type_arg_error(sc, "core-line-starts", 1, value, "a string");
    const char *text = s7_string(value);
    size_t length = (size_t)s7_string_length(value);

    size_t lines = 1;
    for (const char *at = text; length > (size_t)(at - text);) {
        const char *newline = memchr(at, '\n', length - (size_t)(at - text));
        if (!newline) break;
        lines++;
        at = newline + 1;
    }

    s7_pointer starts = s7_make_int_vector(sc, (s7_int)lines, 1, NULL);
    s7_int *slots = s7_int_vector_elements(starts);
    slots[0] = 0;
    size_t index = 1;
    for (const char *at = text; length > (size_t)(at - text);) {
        const char *newline = memchr(at, '\n', length - (size_t)(at - text));
        if (!newline) break;
        slots[index++] = (s7_int)(newline + 1 - text);
        at = newline + 1;
    }
    return starts;
}

static s7_pointer core_buffer_codepoints(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    ListBuilder result;
    list_builder_open(sc, &result);
    size_t offset = 0;
    const char *text = snapshot_text(current);
    while (offset < current->length) {
        size_t width = 0;
        uint32_t codepoint = decode_utf8((const unsigned char *)text + offset,
                                         current->length - offset, &width);
        list_builder_push(sc, &result,
                          s7_list(sc, 3, s7_make_integer(sc, codepoint),
                                  s7_make_integer(sc, (s7_int)offset),
                                  s7_make_integer(sc, (s7_int)(offset + width))));
        offset += width;
    }
    /* reversed while still protected: s7_reverse allocates a whole new spine,
       and a collection during it would take the source list -- and with it the
       records the new spine points at -- leaving free cells threaded through
       an otherwise well-formed result */
    s7_pointer reversed = s7_reverse(sc, result.list);
    list_builder_close(sc, &result);
    return reversed;
}

static int compare_edits(const void *left, const void *right)
{
    const Edit *a = left;
    const Edit *b = right;
    if (a->start < b->start) return -1;
    if (a->start > b->start) return 1;
    if (a->end < b->end) return -1;
    if (a->end > b->end) return 1;
    return 0;
}

static Edit *parse_edits(s7_scheme *sc, s7_pointer values, size_t maximum_length,
                         size_t *count_out)
{
    if (!s7_is_list(sc, values)) {
        s7_wrong_type_arg_error(sc, "core-apply-transaction", 3, values, "a list");
        return NULL;
    }
    s7_int list_length = s7_list_length(sc, values);
    if (list_length < 0)
        return NULL;
    size_t count = (size_t)list_length;
    Edit *edits = checked_realloc(NULL, count * sizeof(*edits));
    s7_pointer cursor = values;
    for (size_t i = 0; i < count; ++i, cursor = s7_cdr(cursor)) {
        s7_pointer value = s7_car(cursor);
        if (!s7_is_list(sc, value) || s7_list_length(sc, value) != 3) {
            free(edits);
            core_error(sc, "invalid-edit", "each edit must be (start end replacement)");
            return NULL;
        }
        s7_pointer start = s7_car(value);
        s7_pointer end = s7_cadr(value);
        s7_pointer replacement = s7_caddr(value);
        if (!s7_is_integer(start) || !s7_is_integer(end) || !s7_is_string(replacement)) {
            free(edits);
            core_error(sc, "invalid-edit", "edit offsets must be integers and replacement must be a string");
            return NULL;
        }
        s7_int start_number = s7_integer(start);
        s7_int end_number = s7_integer(end);
        if (start_number < 0 || end_number < start_number ||
            (size_t)end_number > maximum_length) {
            free(edits);
            core_error(sc, "invalid-range", "edit byte range is outside the buffer");
            return NULL;
        }
        edits[i] = (Edit){(size_t)start_number, (size_t)end_number, s7_string(replacement),
                          (size_t)s7_string_length(replacement)};
    }
    qsort(edits, count, sizeof(*edits), compare_edits);
    for (size_t i = 1; i < count; ++i) {
        bool overlap = edits[i].start < edits[i - 1].end;
        bool duplicate_insert = edits[i].start == edits[i - 1].start &&
                                edits[i].start == edits[i].end &&
                                edits[i - 1].start == edits[i - 1].end;
        if (overlap || duplicate_insert) {
            free(edits);
            core_error(sc, "overlapping-edits", "transaction edits must not overlap");
            return NULL;
        }
    }
    *count_out = count;
    return edits;
}

static Delta *deltas_from_edits(const Edit *edits, size_t count)
{
    Delta *deltas = checked_realloc(NULL, count * sizeof(*deltas));
    for (size_t i = 0; i < count; ++i) {
        char *text = checked_realloc(NULL, edits[i].length + 1);
        if (edits[i].length)
            memcpy(text, edits[i].text, edits[i].length);
        text[edits[i].length] = '\0';
        deltas[i] = (Delta){edits[i].start, edits[i].end, edits[i].length, text};
    }
    return deltas;
}

static void free_deltas(Delta *deltas, size_t count)
{
    for (size_t i = 0; i < count; ++i)
        free(deltas[i].text);
    free(deltas);
}

static Snapshot *apply_edits_to(EditorBuffer *buffer, Edit *edits, size_t count)
{
    Snapshot *source_snapshot = buffer->snapshot;
    size_t new_length = source_snapshot->length;
    for (size_t i = 0; i < count; ++i) {
        size_t removed = edits[i].end - edits[i].start;
        if (edits[i].length > SIZE_MAX - (new_length - removed)) {
            fprintf(stderr, "kmacs-core: buffer size overflow\n");
            exit(1);
        }
        new_length = new_length - removed + edits[i].length;
    }
    Rope *root = NULL;
    size_t source = 0;
    for (size_t i = 0; i < count; ++i) {
        root = rope_concat(root, rope_slice(source_snapshot->root, source, edits[i].start));
        root = rope_concat(root, rope_from_text(edits[i].text, edits[i].length));
        source = edits[i].end;
    }
    root = rope_concat(root, rope_slice(source_snapshot->root, source, source_snapshot->length));
    Snapshot *next = snapshot_from_rope(root);
    if (next->length != new_length) {
        fprintf(stderr, "kmacs-core: rope length mismatch\n");
        exit(1);
    }
    return next;
}

static s7_pointer commit_edits_as(s7_scheme *sc, const char *author, const char *kind,
                                  Edit *edits, size_t count)
{
    if (count == 0) {
        free(edits);
        return s7_make_integer(sc, buffer_version);
    }
    Delta *deltas = NULL;
    deltas = deltas_from_edits(edits, count);
    Snapshot *next = NULL;
    next = apply_edits_to(active_buffer, edits, count);
    free(edits);
    if (!next || !deltas) {
        snapshot_free(next);
        if (deltas)
            free_deltas(deltas, count);
        return core_error(sc, "allocation-error", "cannot construct transaction");
    }
    if (!journal_write_transaction(active_buffer, author, kind, deltas, count,
                                   next->length, buffer_version + 1)) {
        snapshot_free(next);
        free_deltas(deltas, count);
        return core_error(sc, "journal-error", "cannot append transaction journal");
    }
    stack_push(&undo_stack, &undo_count, &undo_capacity, current);
    stack_clear(redo_stack, &redo_count);
    current = next;
    buffer_version++;
    active_buffer->modified = true;
    active_buffer->notify_pending = true;
    last_changed_buffer = active_buffer;
    session_change_serial++;
    log_change(author, kind, deltas, count);
    free_deltas(deltas, count);
    return s7_make_integer(sc, buffer_version);
}

static s7_pointer commit_edits(s7_scheme *sc, const char *author, Edit *edits,
                               size_t count)
{
    return commit_edits_as(sc, author, "edit", edits, count);
}

static s7_pointer core_buffer_reload(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!active_buffer->path)
        return core_error(sc, "no-file", "buffer is not backed by a file");
    if (active_buffer->modified)
        return core_error(sc, "unsaved-changes", "refusing to reload a modified buffer");
    char *bytes = NULL;
    size_t length = 0;
    const char *reason = NULL;
    if (!read_file_bytes(active_buffer->path, &bytes, &length, &reason))
        return core_error(sc, "file-error", reason ? reason : strerror(errno));
    if (length == current->length &&
        (!length || memcmp(bytes, snapshot_text(current), length) == 0)) {
        free(bytes);
        snapshot_free(active_buffer->saved_snapshot);
        active_buffer->saved_snapshot = snapshot_from_rope(rope_retain(current->root));
        record_disk_state(active_buffer);
        return s7_make_integer(sc, buffer_version);
    }
    Edit *edits = checked_realloc(NULL, sizeof(*edits));
    edits[0] = (Edit){0, current->length, bytes, length};
    s7_pointer result = commit_edits_as(sc, "disk", "reload", edits, 1);
    free(bytes);
    snapshot_free(active_buffer->saved_snapshot);
    active_buffer->saved_snapshot = snapshot_from_rope(rope_retain(current->root));
    active_buffer->modified = false;
    record_disk_state(active_buffer);
    return result;
}

static s7_pointer core_buffer_merge_commit(s7_scheme *sc, s7_pointer args)
{
    s7_pointer merged_value = s7_car(args);
    s7_pointer disk_value = s7_cadr(args);
    s7_pointer advance_value = s7_caddr(args);
    if (!s7_is_string(merged_value))
        return s7_wrong_type_arg_error(sc, "core-buffer-merge-commit", 1, merged_value,
                                       "a string");
    if (!s7_is_string(disk_value))
        return s7_wrong_type_arg_error(sc, "core-buffer-merge-commit", 2, disk_value,
                                       "a string");
    if (!s7_is_boolean(advance_value))
        return s7_wrong_type_arg_error(sc, "core-buffer-merge-commit", 3, advance_value,
                                       "a boolean");
    if (!active_buffer->path || !active_buffer->saved_snapshot)
        return core_error(sc, "no-file", "buffer has no saved disk baseline");
    char *actual = NULL;
    size_t actual_length = 0;
    const char *reason = NULL;
    if (!read_file_bytes(active_buffer->path, &actual, &actual_length, &reason))
        return core_error(sc, "file-error", reason ? reason : strerror(errno));
    size_t disk_length = (size_t)s7_string_length(disk_value);
    if (actual_length != disk_length ||
        (disk_length && memcmp(actual, s7_string(disk_value), disk_length) != 0)) {
        free(actual);
        return core_error(sc, "stale-disk", "disk changed while the merge was computed");
    }
    free(actual);
    size_t merged_length = (size_t)s7_string_length(merged_value);
    s7_pointer result = s7_make_integer(sc, buffer_version);
    if (merged_length != current->length ||
        (merged_length && memcmp(s7_string(merged_value), snapshot_text(current),
                                 merged_length) != 0)) {
        Edit *edit = checked_realloc(NULL, sizeof(*edit));
        edit[0] = (Edit){0, current->length, s7_string(merged_value), merged_length};
        result = commit_edits_as(sc, "disk", "merge", edit, 1);
    }
    if (s7_boolean(sc, advance_value)) {
        snapshot_free(active_buffer->saved_snapshot);
        active_buffer->saved_snapshot = snapshot_new(s7_string(disk_value), disk_length);
    }
    active_buffer->modified = current->length != disk_length ||
                              (disk_length && memcmp(snapshot_text(current),
                                                     s7_string(disk_value), disk_length) != 0);
    record_disk_state(active_buffer);
    return result;
}

static s7_pointer core_apply_transaction(s7_scheme *sc, s7_pointer args)
{
    s7_pointer author = s7_car(args);
    s7_pointer base = s7_cadr(args);
    if (!s7_is_string(author))
        return s7_wrong_type_arg_error(sc, "core-apply-transaction", 1, author, "a string");
    if (!s7_is_integer(base))
        return s7_wrong_type_arg_error(sc, "core-apply-transaction", 2, base, "an integer");
    if (s7_integer(base) != buffer_version)
        return core_error(sc, "stale", "transaction base version does not match the current buffer");

    size_t count = 0;
    Edit *edits = parse_edits(sc, s7_caddr(args), current->length, &count);
    return commit_edits(sc, s7_string(author), edits, count);
}

typedef struct {
    EditorBuffer *buffer;
    Edit *edits;
    size_t edit_count;
    Delta *deltas;
    Snapshot *next;
} ChangesetEntry;

static void free_changeset_entries(ChangesetEntry *entries, size_t count)
{
    for (size_t i = 0; i < count; ++i) {
        free(entries[i].edits);
        if (entries[i].deltas)
            free_deltas(entries[i].deltas, entries[i].edit_count);
        snapshot_free(entries[i].next);
    }
    free(entries);
}

/* Atomic multi-buffer exact-version edit. Every name, version, range, and
   replacement is validated and every next snapshot is constructed before any
   live buffer pointer changes. Journaled changesets prepare every buffer WAL,
   then use one durable session-ledger append as their commit point. */
static s7_pointer core_apply_changeset(s7_scheme *sc, s7_pointer args)
{
    static size_t changeset_counter;
    s7_pointer author_value = s7_car(args);
    s7_pointer values = s7_cadr(args);
    if (!s7_is_string(author_value))
        return s7_wrong_type_arg_error(sc, "core-apply-changeset", 1, author_value,
                                       "a string");
    if (!s7_is_list(sc, values))
        return s7_wrong_type_arg_error(sc, "core-apply-changeset", 2, values, "a list");
    s7_int length = s7_list_length(sc, values);
    if (length < 0)
        return core_error(sc, "invalid-changeset", "changeset entries must form a proper list");
    size_t count = (size_t)length;
    ChangesetEntry *entries = checked_realloc(NULL, count * sizeof(*entries));
    memset(entries, 0, count * sizeof(*entries));
    s7_pointer cursor = values;
    for (size_t i = 0; i < count; ++i, cursor = s7_cdr(cursor)) {
        s7_pointer value = s7_car(cursor);
        if (!s7_is_list(sc, value) || s7_list_length(sc, value) != 3) {
            free_changeset_entries(entries, count);
            return core_error(sc, "invalid-changeset",
                              "each entry must be (buffer-name base-version edits)");
        }
        s7_pointer name = s7_car(value);
        s7_pointer base = s7_cadr(value);
        if (!s7_is_string(name) || !s7_is_integer(base)) {
            free_changeset_entries(entries, count);
            return core_error(sc, "invalid-changeset",
                              "buffer name must be a string and base version an integer");
        }
        EditorBuffer *buffer = find_buffer(s7_string(name));
        if (!buffer) {
            free_changeset_entries(entries, count);
            return core_error(sc, "unknown-buffer", "changeset buffer does not exist");
        }
        for (size_t prior = 0; prior < i; ++prior)
            if (entries[prior].buffer == buffer) {
                free_changeset_entries(entries, count);
                return core_error(sc, "duplicate-buffer",
                                  "changeset names a buffer more than once");
            }
        if (s7_integer(base) != buffer->version) {
            free_changeset_entries(entries, count);
            return core_error(sc, "stale", "changeset base version does not match");
        }
        entries[i].buffer = buffer;
        entries[i].edits = parse_edits(sc, s7_caddr(value), buffer->snapshot->length,
                                       &entries[i].edit_count);
        if (!entries[i].edits && entries[i].edit_count != 0) {
            free_changeset_entries(entries, count);
            return s7_f(sc);
        }
    }
    for (size_t i = 0; i < count; ++i) {
        if (!entries[i].edit_count)
            continue;
        entries[i].deltas = deltas_from_edits(entries[i].edits, entries[i].edit_count);
        entries[i].next = apply_edits_to(entries[i].buffer, entries[i].edits,
                                         entries[i].edit_count);
    }
    char kind[64];
    bool any_journaled = false, any_unjournaled = false;
    for (size_t i = 0; i < count; ++i) {
        if (!entries[i].edit_count)
            continue;
        if (entries[i].buffer->journal)
            any_journaled = true;
        else
            any_unjournaled = true;
    }
    if (any_journaled && any_unjournaled) {
        free_changeset_entries(entries, count);
        return core_error(sc, "journal-group-mixed",
                          "every changed buffer must either be journaled or unjournaled");
    }
    if (any_journaled && !changeset_ledger) {
        free_changeset_entries(entries, count);
        return core_error(sc, "journal-ledger-inactive",
                          "journaled changesets require a session commit ledger");
    }
    snprintf(kind, sizeof(kind), "changeset-%zu", ++changeset_counter);
    if (any_journaled) {
        size_t prepared_count = 0;
        for (size_t i = 0; i < count; ++i) {
            if (!entries[i].edit_count)
                continue;
            if (!journal_write_prepare(entries[i].buffer, kind, s7_string(author_value),
                                       entries[i].deltas, entries[i].edit_count,
                                       entries[i].next->length,
                                       entries[i].buffer->version + 1)) {
                free_changeset_entries(entries, count);
                return core_error(sc, "file-error", "cannot prepare changeset journal");
            }
            prepared_count++;
            const char *crash_after = getenv("KMACS_TEST_CRASH_AFTER_PREPARE");
            if (crash_after && strtoull(crash_after, NULL, 10) == prepared_count)
                _exit(85); /* deterministic durability-boundary regression hook */
        }
        if (!ledger_write_commit(kind)) {
            free_changeset_entries(entries, count);
            return core_error(sc, "file-error", "cannot commit changeset ledger");
        }
        if (getenv("KMACS_TEST_CRASH_AFTER_LEDGER_COMMIT"))
            _exit(86); /* prove recovery does not depend on live publication */
    }
    EditorBuffer *previous = active_buffer;
    for (size_t i = 0; i < count; ++i) {
        EditorBuffer *buffer = entries[i].buffer;
        if (!entries[i].edit_count)
            continue;
        stack_push(&buffer->undos, &buffer->undo_length, &buffer->undo_space,
                   buffer->snapshot);
        stack_clear(buffer->redos, &buffer->redo_length);
        buffer->snapshot = entries[i].next;
        entries[i].next = NULL;
        buffer->version++;
        buffer->modified = true;
        buffer->notify_pending = true;
        last_changed_buffer = buffer;
        session_change_serial++;
        active_buffer = buffer;
        log_change(s7_string(author_value), kind, entries[i].deltas,
                   entries[i].edit_count);
    }
    active_buffer = previous;
    ListBuilder result;
    list_builder_open(sc, &result);
    for (size_t i = count; i-- > 0;)
        list_builder_push(sc, &result,
                          s7_list(sc, 2, s7_make_string(sc, entries[i].buffer->name),
                                  s7_make_integer(sc, entries[i].buffer->version)));
    free_changeset_entries(entries, count);
    return list_builder_close(sc, &result);
}

static bool delta_conflicts(const Delta *delta, size_t start, size_t end)
{
    if (start == end)
        return delta->start < start && start < delta->old_end;
    if (delta->start == delta->old_end)
        return start < delta->start && delta->start < end;
    return start < delta->old_end && delta->start < end;
}

static size_t forward_point(size_t point, bool after_insert,
                            const Delta *deltas, size_t count)
{
    ptrdiff_t shift = 0;
    for (size_t i = 0; i < count; ++i) {
        size_t old_length = deltas[i].old_end - deltas[i].start;
        if (point < deltas[i].start)
            break;
        if ((old_length == 0 &&
             (point > deltas[i].start || (point == deltas[i].start && after_insert))) ||
            (old_length != 0 && point >= deltas[i].old_end))
            shift += (ptrdiff_t)deltas[i].new_length - (ptrdiff_t)old_length;
    }
    return (size_t)((ptrdiff_t)point + shift);
}

static bool length_at_version(s7_int version, size_t *length)
{
    if (version == 0) {
        *length = initial_buffer_length;
        return true;
    }
    for (size_t i = 0; i < log_count; ++i) {
        if (log_entries[i].version == version) {
            *length = log_entries[i].resulting_length;
            return true;
        }
    }
    return false;
}

static s7_pointer core_rebase_transaction(s7_scheme *sc, s7_pointer args)
{
    s7_pointer author = s7_car(args);
    s7_pointer base_value = s7_cadr(args);
    if (!s7_is_string(author))
        return s7_wrong_type_arg_error(sc, "core-rebase-transaction", 1, author, "a string");
    if (!s7_is_integer(base_value))
        return s7_wrong_type_arg_error(sc, "core-rebase-transaction", 2, base_value,
                                       "an integer");
    s7_int base = s7_integer(base_value);
    size_t base_length = 0;
    if (base < 0 || base > buffer_version || !length_at_version(base, &base_length))
        return core_error(sc, "stale", "transaction base version is unavailable");

    size_t count = 0;
    Edit *edits = parse_edits(sc, s7_caddr(args), base_length, &count);
    for (size_t log_index = 0; log_index < log_count; ++log_index) {
        LogEntry *entry = &log_entries[log_index];
        if (entry->version <= base)
            continue;
        for (size_t edit_index = 0; edit_index < count; ++edit_index) {
            for (size_t delta_index = 0; delta_index < entry->delta_count; ++delta_index) {
                if (delta_conflicts(&entry->deltas[delta_index], edits[edit_index].start,
                                    edits[edit_index].end)) {
                    free(edits);
                    return core_error(sc, "conflict",
                                      "stale edit overlaps an intervening transaction");
                }
            }
            bool point_edit = edits[edit_index].start == edits[edit_index].end;
            edits[edit_index].start = forward_point(edits[edit_index].start, true,
                                                    entry->deltas, entry->delta_count);
            edits[edit_index].end = forward_point(edits[edit_index].end, point_edit,
                                                  entry->deltas, entry->delta_count);
        }
    }
    qsort(edits, count, sizeof(*edits), compare_edits);
    return commit_edits(sc, s7_string(author), edits, count);
}

static s7_pointer core_undo(s7_scheme *sc, s7_pointer args)
{
    s7_pointer author = s7_car(args);
    if (!s7_is_string(author))
        return s7_wrong_type_arg_error(sc, "core-undo", 1, author, "a string");
    if (!undo_count)
        return core_error(sc, "history-empty", "nothing to undo");
    Snapshot *target = undo_stack[undo_count - 1];
    /* one delta serves both the journal and the log: they describe the same
       transition, and the target snapshot outlives the call */
    Delta delta = snapshot_delta(current, target);
    if (!journal_write_transaction(active_buffer, s7_string(author), "undo", &delta, 1,
                                   target->length, buffer_version + 1))
        return core_error(sc, "journal-error", "cannot append undo to transaction journal");
    stack_push(&redo_stack, &redo_count, &redo_capacity, current);
    current = undo_stack[--undo_count];
    buffer_version++;
    active_buffer->modified = true;
    active_buffer->notify_pending = true;
    last_changed_buffer = active_buffer;
    session_change_serial++;
    log_change(s7_string(author), "undo", &delta, 1);
    return s7_make_integer(sc, buffer_version);
}

static s7_pointer core_redo(s7_scheme *sc, s7_pointer args)
{
    s7_pointer author = s7_car(args);
    if (!s7_is_string(author))
        return s7_wrong_type_arg_error(sc, "core-redo", 1, author, "a string");
    if (!redo_count)
        return core_error(sc, "history-empty", "nothing to redo");
    Snapshot *target = redo_stack[redo_count - 1];
    Delta delta = snapshot_delta(current, target);
    if (!journal_write_transaction(active_buffer, s7_string(author), "redo", &delta, 1,
                                   target->length, buffer_version + 1))
        return core_error(sc, "journal-error", "cannot append redo to transaction journal");
    stack_push(&undo_stack, &undo_count, &undo_capacity, current);
    current = redo_stack[--redo_count];
    buffer_version++;
    active_buffer->modified = true;
    active_buffer->notify_pending = true;
    last_changed_buffer = active_buffer;
    session_change_serial++;
    log_change(s7_string(author), "redo", &delta, 1);
    return s7_make_integer(sc, buffer_version);
}

static s7_pointer core_transactions(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    ListBuilder result;
    list_builder_open(sc, &result);
    for (size_t i = log_count; i > 0; --i) {
        LogEntry *entry = &log_entries[i - 1];
        list_builder_push(sc, &result,
                          s7_list(sc, 3, s7_make_integer(sc, entry->version),
                                  s7_make_string(sc, entry->author),
                                  s7_make_string(sc, entry->kind)));
    }
    return list_builder_close(sc, &result);
}

static s7_pointer core_changes_since(s7_scheme *sc, s7_pointer args)
{
    s7_pointer version_value = s7_car(args);
    if (!s7_is_integer(version_value))
        return s7_wrong_type_arg_error(sc, "core-changes-since", 1, version_value,
                                       "an integer");
    s7_int version = s7_integer(version_value);
    if (version < 0 || version > buffer_version)
        return core_error(sc, "invalid-version", "version is outside this buffer's history");
    ListBuilder result;
    list_builder_open(sc, &result);
    for (size_t i = log_count; i > 0; --i) {
        LogEntry *entry = &log_entries[i - 1];
        if (entry->version <= version)
            continue;
        /* nested: the outer list has to stay protected while the inner one is
           built, so each gets its own protected location */
        ListBuilder changes;
        list_builder_open(sc, &changes);
        for (size_t delta = entry->delta_count; delta > 0; --delta) {
            Delta *change = &entry->deltas[delta - 1];
            list_builder_push(
                sc, &changes,
                s7_list(sc, 3, s7_make_integer(sc, (s7_int)change->start),
                        s7_make_integer(sc, (s7_int)change->old_end),
                        s7_make_string_with_length(sc, change->text,
                                                   (s7_int)change->new_length)));
        }
        /* released only after the entry holding it exists: C does not fix the
           order in which these arguments are evaluated, and every one of them
           allocates */
        list_builder_push(sc, &result,
                          s7_list(sc, 4, s7_make_integer(sc, entry->version),
                                  s7_make_string(sc, entry->author),
                                  s7_make_string(sc, entry->kind), changes.list));
        list_builder_close(sc, &changes);
    }
    return list_builder_close(sc, &result);
}

static bool read_u64(FILE *file, uint64_t *value)
{
    unsigned char bytes[8];
    if (fread(bytes, 1, sizeof(bytes), file) != sizeof(bytes))
        return false;
    uint64_t result = 0;
    for (size_t i = 0; i < 8; ++i)
        result |= (uint64_t)bytes[i] << (i * 8);
    *value = result;
    return true;
}

static char *read_journal_blob(FILE *file, uint64_t encoded_length, size_t *length)
{
    if (encoded_length > SIZE_MAX || encoded_length > (uint64_t)(1024u * 1024u * 1024u))
        return NULL;
    size_t size = (size_t)encoded_length;
    char *bytes = checked_realloc(NULL, size + 1);
    if (size && fread(bytes, 1, size, file) != size) {
        free(bytes);
        return NULL;
    }
    bytes[size] = '\0';
    *length = size;
    return bytes;
}

static bool valid_replay_deltas(const Delta *deltas, size_t count, size_t length)
{
    size_t resulting = length;
    for (size_t i = 0; i < count; ++i) {
        if (deltas[i].start > deltas[i].old_end || deltas[i].old_end > length)
            return false;
        if (i > 0 && (deltas[i].start < deltas[i - 1].old_end ||
                      (deltas[i].start == deltas[i - 1].start &&
                       deltas[i].start == deltas[i].old_end &&
                       deltas[i - 1].start == deltas[i - 1].old_end)))
            return false;
        size_t removed = deltas[i].old_end - deltas[i].start;
        if (deltas[i].new_length > SIZE_MAX - (resulting - removed))
            return false;
        resulting = resulting - removed + deltas[i].new_length;
    }
    return true;
}

static void remove_buffer_object(EditorBuffer *buffer)
{
    size_t index = 0;
    while (index < buffer_count && buffers[index] != buffer)
        ++index;
    if (index < buffer_count) {
        memmove(buffers + index, buffers + index + 1,
                (buffer_count - index - 1) * sizeof(*buffers));
        buffer_count--;
    }
    destroy_buffer(buffer);
}

/* 1 committed, 0 well-formed ledger without this commit, -1 unavailable or
   corrupt. A torn final commit is ignored like a torn buffer-WAL tail. */
static int ledger_has_commit(const char *path, const char *identity, const char *group)
{
    FILE *file = fopen(path, "rb");
    if (!file)
        return -1;
    char magic[8];
    uint64_t identity_encoded;
    size_t identity_length = 0;
    char *actual_identity = NULL;
    if (fread(magic, 1, sizeof(magic), file) != sizeof(magic) ||
        memcmp(magic, "KMACSL1\n", sizeof(magic)) != 0 ||
        !read_u64(file, &identity_encoded) || identity_encoded > 1024u ||
        !(actual_identity = read_journal_blob(file, identity_encoded, &identity_length))) {
        fclose(file);
        free(actual_identity);
        return -1;
    }
    bool identity_matches = strlen(identity) == identity_length &&
                            memcmp(identity, actual_identity, identity_length) == 0;
    free(actual_identity);
    if (!identity_matches) {
        fclose(file);
        return -1;
    }
    int result = 0;
    while (true) {
        int record = fgetc(file);
        if (record == EOF)
            break;
        uint64_t length_encoded;
        size_t length = 0;
        char *name = NULL;
        if (record != 'C' || !read_u64(file, &length_encoded) || length_encoded > 1024u ||
            !(name = read_journal_blob(file, length_encoded, &length))) {
            if (!feof(file))
                result = -1;
            free(name);
            break;
        }
        if (strlen(group) == length && memcmp(group, name, length) == 0)
            result = 1;
        free(name);
    }
    fclose(file);
    return result;
}

static s7_pointer core_journal_recover(s7_scheme *sc, s7_pointer args)
{
    s7_pointer path_value = s7_car(args);
    s7_pointer name_value = s7_cadr(args);
    if (!s7_is_string(path_value))
        return s7_wrong_type_arg_error(sc, "core-journal-recover", 1, path_value, "a string");
    if (!s7_is_string(name_value))
        return s7_wrong_type_arg_error(sc, "core-journal-recover", 2, name_value, "a string");
    if (s7_string_length(name_value) == 0 || find_buffer(s7_string(name_value)))
        return core_error(sc, "invalid-buffer-name", "recovery buffer name is empty or in use");
    FILE *file = fopen(s7_string(path_value), "rb");
    if (!file)
        return core_error(sc, "file-error", strerror(errno));
    char magic[8];
    uint64_t initial_encoded = 0;
    size_t initial_length = 0;
    char *initial = NULL;
    if (fread(magic, 1, sizeof(magic), file) != sizeof(magic) ||
        memcmp(magic, "KMACSJ1\n", sizeof(magic)) != 0 || fgetc(file) != 'S' ||
        !read_u64(file, &initial_encoded) ||
        !(initial = read_journal_blob(file, initial_encoded, &initial_length))) {
        fclose(file);
        return core_error(sc, "journal-corrupt", "invalid journal baseline");
    }
    EditorBuffer *previous = active_buffer;
    EditorBuffer *recovered = create_buffer(s7_string(name_value), initial, initial_length);
    free(initial);
    select_buffer(recovered);
    const char *failure = NULL;
    while (!failure) {
        int record = fgetc(file);
        if (record == EOF) {
            if (feof(file))
                break;
            failure = "cannot read journal";
            break;
        }
        uint64_t version_encoded = 0, author_encoded = 0, kind_encoded = 0;
        uint64_t count_encoded = 0, result_encoded = 0;
        size_t author_length = 0, kind_length = 0;
        char *author = NULL, *kind = NULL;
        char *group = NULL, *ledger_path = NULL, *ledger_identity = NULL;
        Delta *deltas = NULL;
        size_t count = 0;
        bool prepared = record == 'P';
        if (prepared) {
            uint64_t group_encoded, path_encoded, identity_encoded;
            size_t ignored = 0;
            if (!read_u64(file, &group_encoded) || group_encoded > 1024u ||
                !(group = read_journal_blob(file, group_encoded, &ignored)) ||
                !read_u64(file, &path_encoded) || path_encoded > 1024u * 1024u ||
                !(ledger_path = read_journal_blob(file, path_encoded, &ignored)) ||
                !read_u64(file, &identity_encoded) || identity_encoded > 1024u ||
                !(ledger_identity = read_journal_blob(file, identity_encoded, &ignored)))
                failure = "invalid journal prepare header";
        }
        if (!failure && record != 'T' && record != 'P')
            failure = "invalid journal record";
        if (failure) {
            free(group);
            free(ledger_path);
            free(ledger_identity);
            if (feof(file))
                failure = NULL;
            break;
        }
        if (!failure && (!read_u64(file, &version_encoded) ||
            !read_u64(file, &author_encoded) ||
            author_encoded > 1024u * 1024u ||
            !(author = read_journal_blob(file, author_encoded, &author_length)) ||
            !read_u64(file, &kind_encoded) ||
            kind_encoded > 1024u ||
            !(kind = read_journal_blob(file, kind_encoded, &kind_length)) ||
            !read_u64(file, &count_encoded) || count_encoded > SIZE_MAX ||
            count_encoded > 1000000 || !read_u64(file, &result_encoded) ||
            result_encoded > SIZE_MAX || version_encoded > INT64_MAX ||
            version_encoded != (uint64_t)(buffer_version + 1))) {
            free(author);
            free(kind);
            free(group);
            free(ledger_path);
            free(ledger_identity);
            failure = "invalid journal transaction header";
            break;
        }
        (void)author_length;
        (void)kind_length;
        count = (size_t)count_encoded;
        deltas = checked_realloc(NULL, count * sizeof(*deltas));
        if (count)
            memset(deltas, 0, count * sizeof(*deltas));
        for (size_t i = 0; i < count; ++i) {
            uint64_t start, end, text_encoded;
            size_t text_length = 0;
            if (!read_u64(file, &start) || !read_u64(file, &end) ||
                !read_u64(file, &text_encoded) || start > SIZE_MAX || end > SIZE_MAX ||
                !(deltas[i].text = read_journal_blob(file, text_encoded, &text_length))) {
                failure = "invalid journal edit";
                break;
            }
            deltas[i].start = (size_t)start;
            deltas[i].old_end = (size_t)end;
            deltas[i].new_length = text_length;
        }
        int commit = 1;
        if (!failure && prepared)
            commit = ledger_has_commit(ledger_path, ledger_identity, group);
        if (!failure && commit < 0)
            failure = "missing, mismatched, or corrupt changeset ledger";
        if (!failure && commit > 0 && !valid_replay_deltas(deltas, count, current->length))
            failure = "invalid journal edit range";
        if (!failure && commit > 0) {
            Edit *edits = checked_realloc(NULL, count * sizeof(*edits));
            for (size_t i = 0; i < count; ++i)
                edits[i] = (Edit){deltas[i].start, deltas[i].old_end,
                                  deltas[i].text, deltas[i].new_length};
            Snapshot *next = apply_edits_to(active_buffer, edits, count);
            free(edits);
            if (next->length != (size_t)result_encoded) {
                snapshot_free(next);
                failure = "journal result length mismatch";
            } else if (strcmp(kind, "undo") == 0) {
                if (!undo_count || !snapshots_equal(next, undo_stack[undo_count - 1])) {
                    snapshot_free(next);
                    failure = "journal undo does not match recovered history";
                } else {
                    stack_push(&redo_stack, &redo_count, &redo_capacity, current);
                    snapshot_free(next);
                    current = undo_stack[--undo_count];
                }
            } else if (strcmp(kind, "redo") == 0) {
                if (!redo_count || !snapshots_equal(next, redo_stack[redo_count - 1])) {
                    snapshot_free(next);
                    failure = "journal redo does not match recovered history";
                } else {
                    stack_push(&undo_stack, &undo_count, &undo_capacity, current);
                    snapshot_free(next);
                    current = redo_stack[--redo_count];
                }
            } else {
                stack_push(&undo_stack, &undo_count, &undo_capacity, current);
                stack_clear(redo_stack, &redo_count);
                current = next;
            }
            if (!failure) {
                buffer_version = (s7_int)version_encoded;
                log_change(author, kind, deltas, count);
                recovered->modified = true;
            }
        }
        free(author);
        free(kind);
        free(group);
        free(ledger_path);
        free(ledger_identity);
        free_deltas(deltas, count);
        if (failure && feof(file)) {
            failure = NULL;
            break;
        }
    }
    fclose(file);
    if (failure) {
        select_buffer(previous);
        remove_buffer_object(recovered);
        return core_error(sc, "journal-corrupt", failure);
    }
    return s7_make_string(sc, recovered->name);
}

static s7_pointer core_stop(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    server_running = 0;
    return s7_t(sc);
}

static s7_pointer core_view_changed(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    active_buffer->notify_pending = true;
    last_changed_buffer = active_buffer;
    session_change_serial++;
    return s7_t(sc);
}

static s7_pointer core_current_client(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return current_client_name ? s7_make_string(sc, current_client_name) : s7_f(sc);
}

static s7_pointer core_current_profile(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return current_client_profile ? s7_make_string(sc, current_client_profile) : s7_f(sc);
}

static const TSLanguage *ts_language_for(const char *name)
{
    if (strcmp(name, "c") == 0)
        return tree_sitter_c();
    if (strcmp(name, "scheme") == 0)
        return tree_sitter_scheme();
    return NULL;
}

static TSParser *ts_parser_for(const char *name)
{
    const TSLanguage *language = ts_language_for(name);
    if (!language)
        return NULL;
    TSParser **slot = strcmp(name, "c") == 0 ? &ts_c_parser : &ts_scheme_parser;
    if (!*slot) {
        *slot = ts_parser_new();
        if (!*slot || !ts_parser_set_language(*slot, language)) {
            ts_parser_delete(*slot);
            *slot = NULL;
            return NULL;
        }
    }
    return *slot;
}

static int ts_grammar_index(const char *name)
{
    if (strcmp(name, "c") == 0) return 0;
    if (strcmp(name, "scheme") == 0) return 1;
    return -1;
}

static TSQuery *ts_query_for(s7_scheme *sc, const char *grammar, const char *source,
                             size_t source_length)
{
    int index = ts_grammar_index(grammar);
    const TSLanguage *language = ts_language_for(grammar);
    if (index < 0 || !language) {
        core_error(sc, "unknown-grammar", "tree-sitter grammar is not registered");
        return NULL;
    }
    if (ts_cached_queries[index] && ts_cached_query_lengths[index] == source_length &&
        memcmp(ts_cached_query_sources[index], source, source_length) == 0)
        return ts_cached_queries[index];
    uint32_t error_offset = 0;
    TSQueryError error_type = TSQueryErrorNone;
    TSQuery *query = ts_query_new(language, source, (uint32_t)source_length,
                                  &error_offset, &error_type);
    if (!query) {
        char message[128];
        snprintf(message, sizeof(message), "tree-sitter query error %d at byte %u",
                 (int)error_type, error_offset);
        core_error(sc, "query-error", message);
        return NULL;
    }
    ts_query_delete(ts_cached_queries[index]);
    free(ts_cached_query_sources[index]);
    ts_cached_queries[index] = query;
    ts_cached_query_sources[index] = checked_realloc(NULL, source_length + 1);
    memcpy(ts_cached_query_sources[index], source, source_length);
    ts_cached_query_sources[index][source_length] = '\0';
    ts_cached_query_lengths[index] = source_length;
    return query;
}

static TSPoint ts_point_after_text(TSPoint point, const char *text, size_t length)
{
    for (size_t i = 0; i < length; ++i) {
        if (text[i] == '\n') {
            point.row++;
            point.column = 0;
        } else {
            point.column++;
        }
    }
    return point;
}

static char *ts_apply_transaction_text(const char *text, size_t length,
                                       const Delta *deltas, size_t count,
                                       size_t next_length)
{
    char *next = checked_realloc(NULL, next_length + 1);
    size_t source = 0, destination = 0;
    for (size_t i = 0; i < count; ++i) {
        size_t unchanged = deltas[i].start - source;
        memcpy(next + destination, text + source, unchanged);
        destination += unchanged;
        if (deltas[i].new_length)
            memcpy(next + destination, deltas[i].text, deltas[i].new_length);
        destination += deltas[i].new_length;
        source = deltas[i].old_end;
    }
    memcpy(next + destination, text + source, length - source);
    destination += length - source;
    next[destination] = '\0';
    return next;
}

static TSTree *ts_full_parse_active(s7_scheme *sc, const char *grammar, int index)
{
    TSParser *parser = ts_parser_for(grammar);
    if (!parser) {
        core_error(sc, "unknown-grammar", "tree-sitter grammar is not registered");
        return NULL;
    }
    if (current->length > UINT32_MAX) {
        core_error(sc, "buffer-too-large", "tree-sitter input exceeds 32-bit length");
        return NULL;
    }
    TSTree *tree = ts_parser_parse_string(parser, NULL, snapshot_text(current),
                                          (uint32_t)current->length);
    if (!tree) {
        core_error(sc, "parse-error", "tree-sitter parse failed");
        return NULL;
    }
    ts_tree_delete(active_buffer->syntax_trees[index]);
    free(active_buffer->syntax_texts[index]);
    active_buffer->syntax_trees[index] = tree;
    active_buffer->syntax_texts[index] = checked_realloc(NULL, current->length + 1);
    memcpy(active_buffer->syntax_texts[index], snapshot_text(current), current->length + 1);
    active_buffer->syntax_lengths[index] = current->length;
    active_buffer->syntax_versions[index] = buffer_version;
    free(active_buffer->syntax_changed_ranges[index]);
    active_buffer->syntax_changed_ranges[index] = NULL;
    active_buffer->syntax_changed_range_counts[index] = 0;
    active_buffer->syntax_changed_from_versions[index] = buffer_version;
    active_buffer->syntax_changed_to_versions[index] = buffer_version;
    active_buffer->syntax_full_parses[index]++;
    return tree;
}

static TSTree *ts_tree_active(s7_scheme *sc, const char *grammar)
{
    int index = ts_grammar_index(grammar);
    if (index < 0) {
        core_error(sc, "unknown-grammar", "tree-sitter grammar is not registered");
        return NULL;
    }
    if (!active_buffer->syntax_trees[index])
        return ts_full_parse_active(sc, grammar, index);
    if (active_buffer->syntax_versions[index] == buffer_version)
        return active_buffer->syntax_trees[index];
    if (active_buffer->syntax_versions[index] > buffer_version)
        return ts_full_parse_active(sc, grammar, index);

    char *text = active_buffer->syntax_texts[index];
    size_t text_length = active_buffer->syntax_lengths[index];
    s7_int expected = active_buffer->syntax_versions[index] + 1;
    size_t edits_applied = 0, source_rebuilds = 0, point_passes = 0;
    for (size_t h = 0; h < active_buffer->history_length; ++h) {
        LogEntry *entry = &active_buffer->history[h];
        if (entry->version < expected)
            continue;
        if (entry->version != expected) {
            active_buffer->syntax_texts[index] = text;
            active_buffer->syntax_lengths[index] = text_length;
            return ts_full_parse_active(sc, grammar, index);
        }
        size_t next_length = text_length;
        bool valid = true;
        for (size_t d = 0; d < entry->delta_count; ++d) {
            Delta *delta = &entry->deltas[d];
            if (delta->start > delta->old_end || delta->old_end > text_length ||
                delta->start > UINT32_MAX || delta->old_end > UINT32_MAX ||
                delta->new_length > UINT32_MAX - delta->start ||
                (d && delta->start < entry->deltas[d - 1].old_end)) {
                valid = false;
                break;
            }
            size_t removed = delta->old_end - delta->start;
            if (delta->new_length > SIZE_MAX - (next_length - removed)) {
                valid = false;
                break;
            }
            next_length = next_length - removed + delta->new_length;
        }
        if (!valid || next_length > UINT32_MAX) {
            active_buffer->syntax_texts[index] = text;
            active_buffer->syntax_lengths[index] = text_length;
            return ts_full_parse_active(sc, grammar, index);
        }
        TSPoint *points = NULL, *start_points = NULL, *old_end_points = NULL;
        if (entry->delta_count) {
            points = checked_realloc(NULL, entry->delta_count * 2 * sizeof(*points));
            start_points = points;
            old_end_points = points + entry->delta_count;
            TSPoint point = {0, 0};
            size_t point_byte = 0;
            for (size_t d = 0; d < entry->delta_count; ++d) {
                Delta *delta = &entry->deltas[d];
                point = ts_point_after_text(point, text + point_byte,
                                            delta->start - point_byte);
                start_points[d] = point;
                point = ts_point_after_text(point, text + delta->start,
                                            delta->old_end - delta->start);
                old_end_points[d] = point;
                point_byte = delta->old_end;
            }
            point_passes++;
        }
        /* Descending edits keep every earlier edit in the transaction's
           original coordinate space. Applying an earlier edit then shifts the
           already-edited later subtree exactly once. */
        for (size_t d = entry->delta_count; d > 0; --d) {
            Delta *delta = &entry->deltas[d - 1];
            size_t start = delta->start, old_end = delta->old_end;
            TSPoint start_point = start_points[d - 1];
            TSInputEdit edit = {
                .start_byte = (uint32_t)start,
                .old_end_byte = (uint32_t)old_end,
                .new_end_byte = (uint32_t)(start + delta->new_length),
                .start_point = start_point,
                .old_end_point = old_end_points[d - 1],
                .new_end_point = ts_point_after_text(start_point, delta->text,
                                                     delta->new_length),
            };
            ts_tree_edit(active_buffer->syntax_trees[index], &edit);
            edits_applied++;
        }
        free(points);
        if (entry->delta_count) {
            char *next = ts_apply_transaction_text(text, text_length, entry->deltas,
                                                   entry->delta_count, next_length);
            free(text);
            text = next;
            text_length = next_length;
            source_rebuilds++;
        }
        expected++;
    }
    active_buffer->syntax_texts[index] = text;
    active_buffer->syntax_lengths[index] = text_length;
    if (expected - 1 != buffer_version || text_length != current->length ||
        (text_length && memcmp(text, snapshot_text(current), text_length) != 0))
        return ts_full_parse_active(sc, grammar, index);
    TSParser *parser = ts_parser_for(grammar);
    TSTree *next_tree = ts_parser_parse_string(parser, active_buffer->syntax_trees[index],
                                               text, (uint32_t)text_length);
    if (!next_tree)
        return ts_full_parse_active(sc, grammar, index);
    s7_int changed_from = active_buffer->syntax_versions[index];
    uint32_t changed_count = 0;
    TSRange *changed = ts_tree_get_changed_ranges(active_buffer->syntax_trees[index],
                                                  next_tree, &changed_count);
    ts_tree_delete(active_buffer->syntax_trees[index]);
    active_buffer->syntax_trees[index] = next_tree;
    active_buffer->syntax_versions[index] = buffer_version;
    free(active_buffer->syntax_changed_ranges[index]);
    active_buffer->syntax_changed_ranges[index] = changed;
    active_buffer->syntax_changed_range_counts[index] = changed_count;
    active_buffer->syntax_changed_from_versions[index] = changed_from;
    active_buffer->syntax_changed_to_versions[index] = buffer_version;
    active_buffer->syntax_incremental_parses[index]++;
    active_buffer->syntax_incremental_edits[index] += edits_applied;
    active_buffer->syntax_incremental_source_rebuilds[index] += source_rebuilds;
    active_buffer->syntax_incremental_point_passes[index] += point_passes;
    return next_tree;
}

static s7_pointer core_ts_languages(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    return s7_list(sc, 2, s7_make_string(sc, "c"), s7_make_string(sc, "scheme"));
}

static s7_pointer core_ts_parse(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-ts-parse", 1, name, "a string");
    TSTree *tree = ts_tree_active(sc, s7_string(name));
    if (!tree)
        return s7_f(sc);
    s7_pointer result = s7_make_string(sc, ts_node_type(ts_tree_root_node(tree)));
    return result;
}

static s7_pointer ts_query_active(s7_scheme *sc, const char *procedure,
                                  s7_pointer args, bool bounded)
{
    s7_pointer name = s7_car(args);
    s7_pointer source = s7_cadr(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, procedure, 1, name, "a string");
    if (!s7_is_string(source))
        return s7_wrong_type_arg_error(sc, procedure, 2, source, "a string");
    const TSLanguage *language = ts_language_for(s7_string(name));
    if (!language)
        return core_error(sc, "unknown-grammar", "tree-sitter grammar is not registered");
    if (current->length > UINT32_MAX || s7_string_length(source) > UINT32_MAX)
        return core_error(sc, "input-too-large", "tree-sitter input exceeds 32-bit length");
    TSTree *tree = ts_tree_active(sc, s7_string(name));
    if (!tree)
        return core_error(sc, "parse-error", "tree-sitter parse failed");
    TSQuery *query = ts_query_for(sc, s7_string(name), s7_string(source),
                                  (size_t)s7_string_length(source));
    if (!query)
        return s7_f(sc);
    TSQueryCursor *cursor = ts_query_cursor_new();
    ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree));
    if (bounded) {
        s7_pointer start_value = s7_caddr(args), end_value = s7_cadddr(args);
        if (!s7_is_integer(start_value) || !s7_is_integer(end_value)) {
            ts_query_cursor_delete(cursor);
            return core_error(sc, "invalid-range", "syntax byte offsets must be integers");
        }
        s7_int start = s7_integer(start_value), end = s7_integer(end_value);
        if (start < 0 || end < start || (uint64_t)end > current->length ||
            (uint64_t)end > UINT32_MAX) {
            ts_query_cursor_delete(cursor);
            return core_error(sc, "invalid-range", "syntax byte range is outside the buffer");
        }
        ts_query_cursor_set_byte_range(cursor, (uint32_t)start, (uint32_t)end);
    }
    active_buffer->syntax_query_executions[ts_grammar_index(s7_string(name))]++;
    ListBuilder captures;
    list_builder_open(sc, &captures);
    TSQueryMatch match;
    size_t captures_returned = 0;
    while (ts_query_cursor_next_match(cursor, &match)) {
        for (uint16_t i = 0; i < match.capture_count; ++i) {
            TSQueryCapture capture = match.captures[i];
            uint32_t capture_length = 0;
            const char *capture_name =
                ts_query_capture_name_for_id(query, capture.index, &capture_length);
            list_builder_push(
                sc, &captures,
                s7_list(sc, 4,
                        s7_make_string_with_length(sc, capture_name, capture_length),
                        s7_make_string(sc, ts_node_type(capture.node)),
                        s7_make_integer(sc, ts_node_start_byte(capture.node)),
                        s7_make_integer(sc, ts_node_end_byte(capture.node))));
            captures_returned++;
        }
    }
    active_buffer->syntax_query_captures[ts_grammar_index(s7_string(name))] +=
        captures_returned;
    s7_pointer result = s7_reverse(sc, captures.list);
    list_builder_close(sc, &captures);
    ts_query_cursor_delete(cursor);
    return result;
}

static s7_pointer core_ts_query(s7_scheme *sc, s7_pointer args)
{
    return ts_query_active(sc, "core-ts-query", args, false);
}

static s7_pointer core_ts_query_range(s7_scheme *sc, s7_pointer args)
{
    return ts_query_active(sc, "core-ts-query-range", args, true);
}

static TSTree *ts_parse_active(s7_scheme *sc, const char *grammar)
{
    return ts_tree_active(sc, grammar);
}

static s7_pointer ts_node_record(s7_scheme *sc, TSNode node)
{
    if (ts_node_is_null(node))
        return s7_f(sc);
    return s7_list(sc, 3, s7_make_string(sc, ts_node_type(node)),
                   s7_make_integer(sc, ts_node_start_byte(node)),
                   s7_make_integer(sc, ts_node_end_byte(node)));
}

static bool ts_byte_range_args(s7_scheme *sc, const char *procedure, s7_pointer args,
                               const char **grammar, uint32_t *start, uint32_t *end)
{
    s7_pointer name = s7_car(args), start_value = s7_cadr(args), end_value = s7_caddr(args);
    if (!s7_is_string(name)) {
        s7_wrong_type_arg_error(sc, procedure, 1, name, "a string");
        return false;
    }
    if (!s7_is_integer(start_value) || !s7_is_integer(end_value)) {
        core_error(sc, "invalid-range", "syntax byte offsets must be integers");
        return false;
    }
    s7_int a = s7_integer(start_value), b = s7_integer(end_value);
    if (a < 0 || b < a || (uint64_t)b > current->length || (uint64_t)b > UINT32_MAX) {
        core_error(sc, "invalid-range", "syntax byte range is outside the buffer");
        return false;
    }
    *grammar = s7_string(name);
    *start = (uint32_t)a;
    *end = (uint32_t)b;
    return true;
}

static s7_pointer core_ts_node_at(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args), offset_value = s7_cadr(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-ts-node-at", 1, name, "a string");
    if (!s7_is_integer(offset_value))
        return s7_wrong_type_arg_error(sc, "core-ts-node-at", 2, offset_value, "an integer");
    s7_int offset = s7_integer(offset_value);
    if (offset < 0 || (uint64_t)offset > current->length || (uint64_t)offset > UINT32_MAX)
        return core_error(sc, "invalid-range", "syntax byte offset is outside the buffer");
    TSTree *tree = ts_parse_active(sc, s7_string(name));
    if (!tree)
        return s7_f(sc);
    TSNode node = ts_node_named_descendant_for_byte_range(
        ts_tree_root_node(tree), (uint32_t)offset, (uint32_t)offset);
    s7_pointer result = ts_node_record(sc, node);
    return result;
}

static s7_pointer core_ts_expand(s7_scheme *sc, s7_pointer args)
{
    const char *grammar = NULL;
    uint32_t start = 0, end = 0;
    if (!ts_byte_range_args(sc, "core-ts-expand", args, &grammar, &start, &end))
        return s7_f(sc);
    TSTree *tree = ts_parse_active(sc, grammar);
    if (!tree)
        return s7_f(sc);
    TSNode node = ts_node_named_descendant_for_byte_range(ts_tree_root_node(tree), start, end);
    if (!ts_node_is_null(node) && ts_node_start_byte(node) == start &&
        ts_node_end_byte(node) == end) {
        do { node = ts_node_parent(node); }
        while (!ts_node_is_null(node) && !ts_node_is_named(node));
    }
    s7_pointer result = ts_node_record(sc, node);
    return result;
}

static s7_pointer core_ts_children(s7_scheme *sc, s7_pointer args)
{
    const char *grammar = NULL;
    uint32_t start = 0, end = 0;
    if (!ts_byte_range_args(sc, "core-ts-children", args, &grammar, &start, &end))
        return s7_f(sc);
    TSTree *tree = ts_parse_active(sc, grammar);
    if (!tree)
        return s7_f(sc);
    TSNode node = ts_node_named_descendant_for_byte_range(ts_tree_root_node(tree), start, end);
    ListBuilder result;
    list_builder_open(sc, &result);
    uint32_t count = ts_node_named_child_count(node);
    for (uint32_t i = count; i > 0; --i)
        list_builder_push(sc, &result,
                          ts_node_record(sc, ts_node_named_child(node, i - 1)));
    return list_builder_close(sc, &result);
}

static s7_pointer core_ts_status(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-ts-status", 1, name, "a string");
    int index = ts_grammar_index(s7_string(name));
    if (index < 0)
        return core_error(sc, "unknown-grammar", "tree-sitter grammar is not registered");
    return s7_list(sc, 8,
                   s7_make_integer(sc, active_buffer->syntax_versions[index]),
                   s7_make_integer(sc, (s7_int)active_buffer->syntax_full_parses[index]),
                   s7_make_integer(sc, (s7_int)active_buffer->syntax_incremental_parses[index]),
                   s7_make_integer(sc, (s7_int)active_buffer->syntax_incremental_edits[index]),
                   s7_make_integer(sc,
                     (s7_int)active_buffer->syntax_incremental_source_rebuilds[index]),
                   s7_make_integer(sc,
                     (s7_int)active_buffer->syntax_incremental_point_passes[index]),
                   s7_make_integer(sc, (s7_int)active_buffer->syntax_query_executions[index]),
                   s7_make_integer(sc, (s7_int)active_buffer->syntax_query_captures[index]));
}

static s7_pointer core_ts_changed_ranges(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-ts-changed-ranges", 1, name, "a string");
    int index = ts_grammar_index(s7_string(name));
    if (index < 0)
        return core_error(sc, "unknown-grammar", "tree-sitter grammar is not registered");
    if (!ts_tree_active(sc, s7_string(name)))
        return s7_f(sc);
    ListBuilder ranges;
    list_builder_open(sc, &ranges);
    for (uint32_t i = active_buffer->syntax_changed_range_counts[index]; i > 0; --i) {
        TSRange *range = &active_buffer->syntax_changed_ranges[index][i - 1];
        list_builder_push(sc, &ranges,
          s7_list(sc, 6, s7_make_integer(sc, range->start_byte),
                  s7_make_integer(sc, range->end_byte),
                  s7_make_integer(sc, range->start_point.row),
                  s7_make_integer(sc, range->start_point.column),
                  s7_make_integer(sc, range->end_point.row),
                  s7_make_integer(sc, range->end_point.column)));
    }
    /* built while still protected, released only afterwards */
    s7_pointer result =
        s7_list(sc, 3,
                s7_make_integer(sc, active_buffer->syntax_changed_from_versions[index]),
                s7_make_integer(sc, active_buffer->syntax_changed_to_versions[index]),
                ranges.list);
    list_builder_close(sc, &ranges);
    return result;
}

static void notify_job(s7_scheme *sc, s7_int id, const char *bytes, size_t length,
                       bool done, int status)
{
    s7_pointer procedure = s7_name_to_value(sc, "job-output");
    if (procedure != s7_undefined(sc) && s7_is_procedure(procedure))
        s7_call(sc, procedure,
                s7_list(sc, 4, s7_make_integer(sc, id),
                        s7_make_string_with_length(sc, bytes, (s7_int)length),
                        s7_make_boolean(sc, done),
                        done ? s7_make_integer(sc, status) : s7_f(sc)));
}

/* --- outliving the editor ----------------------------------------------------

   A job is `sh -c <command>`, so a pipeline, or a command the shell does not
   exec into, is TWO processes or more. Signalling only the pid we forked kills
   the shell and orphans everything it started, which is why every job leads
   its own PROCESS GROUP and every kill targets the group.

   That covers the deaths we can run code for. It does not cover being
   SIGKILLed or segfaulting, and PR_SET_PDEATHSIG -- which used to be the
   answer -- only half covers it: it is not inherited across fork, so it
   reaches the shell we forked and nothing that shell went on to fork. Six jobs
   left twelve orphans. For an agent that is not a stray process, it is a model
   session nobody will ever close.

   So each job is now run under a SUPERVISOR: a forked copy of us that leads
   the job's process group, forks the shell into it, and waits. It watches two
   things at once -- the shell exiting, and a LIFELINE.

   The lifeline is a pipe the editor holds the write end of and nothing else
   ever does: it is created O_CLOEXEC so no exec'd child inherits it, and the
   supervisor closes its own copy of the write end before forking. So the read
   end reports end-of-file when, and only when, the editor's last file
   descriptor is gone -- which the kernel guarantees however the editor died,
   including SIGKILL, a segfault, or the OOM killer. On end-of-file the
   supervisor kills its whole group, which is the shell AND everything the
   shell started.

   A pipe rather than PR_SET_PDEATHSIG for the supervisor itself, for three
   reasons: it needs no signal disposition, it has no fork race to close with a
   getppid re-check, and it is ordinary POSIX rather than Linux-only. */

static int lifeline_read = -1;
static int lifeline_write = -1;

static void install_lifeline(void)
{
    int fds[2];
#if defined(__linux__)
    if (pipe2(fds, O_CLOEXEC) < 0)
        return;
#else
    if (pipe(fds) < 0)
        return;
    (void)fcntl(fds[0], F_SETFD, FD_CLOEXEC);
    (void)fcntl(fds[1], F_SETFD, FD_CLOEXEC);
#endif
    lifeline_read = fds[0];
    lifeline_write = fds[1];
}

/* Deliberately does nothing. Its only job is to EXIST: a handled signal
   interrupts poll with EINTR, and SIG_IGN would not. */
static void supervisor_note_child(int signal_number)
{
    (void)signal_number;
}

/* The supervisor's whole life. Never returns. */
static void supervise(pid_t worker)
{
    /* SIGCHLD so that the shell exiting interrupts the poll below rather than
       leaving it blocked until the editor happens to die. Installing it before
       the first wait is what makes the loop race free: a child that exits in
       the gap sets a pending signal, poll returns EINTR, and the next turn of
       the loop reaps it. No SA_RESTART, for the same reason. */
    struct sigaction child_action = {0};
    child_action.sa_handler = supervisor_note_child;
    sigemptyset(&child_action.sa_mask);
    sigaction(SIGCHLD, &child_action, NULL);
    /* IGNORED, not defaulted. A supervisor that dies on the group SIGTERM the
       editor sends at shutdown is a watchdog decapitated by the very signal it
       is there to survive: the shell it was watching then has nothing left
       watching it. The job still receives that SIGTERM directly -- the kill is
       to the group -- and stop_jobs escalates to SIGKILL if it is ignored. */
    signal(SIGTERM, SIG_IGN);
    signal(SIGINT, SIG_IGN);
    signal(SIGHUP, SIG_IGN);

    struct pollfd probe = {.fd = lifeline_read, .events = 0};
    for (;;) {
        int status = 0;
        pid_t done = waitpid(worker, &status, WNOHANG);
        if (done == worker) {
            /* Exit AS the shell did, so the editor's reaping arithmetic is
               unchanged by there being a process in between. */
            _exit(WIFEXITED(status) ? WEXITSTATUS(status) :
                  WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1);
        }
        /* POLLHUP arrives whatever `events` asks for: it is the read end
           learning that every write end is gone. */
        int ready = poll(&probe, 1, -1);
        if (ready > 0 && (probe.revents & (POLLHUP | POLLERR | POLLNVAL)))
            break;
        if (ready < 0 && errno != EINTR)
            break;
    }
    kill(0, SIGKILL);                   /* our group: the shell and its children */
    _exit(0);
}

/* What the shell needs done to its descriptors before exec. Each site fills
   this in rather than running its own code in the child, because the
   SUPERVISOR has to drop exactly the same pipe ends -- one of them holding a
   job's stdout open would mean the editor never saw end-of-file on it, and the
   job would look like it was still running forever. */
typedef struct ChildPlan {
    int stdin_fd;                       /* dup2 onto stdin, or -1 */
    int stdout_fd;
    int stderr_fd;
    bool stdin_null;                    /* /dev/null on stdin instead */
    int close_fds[8];                   /* every pipe end this site created */
    int close_count;
} ChildPlan;

static void plan_close_all(const ChildPlan *plan)
{
    for (int index = 0; index < plan->close_count; ++index)
        if (plan->close_fds[index] >= 0)
            close(plan->close_fds[index]);
}

/* Everything a job must not keep, which was everything.

   A forked child inherits every descriptor the editor holds -- the LISTENING
   SOCKET, every attached client's socket, the journal, and other jobs' pipes
   -- and none of them is close-on-exec. So the shell running `git status` was
   holding the session's listening socket open: a client connecting after the
   editor exited would find something still bound there and hang instead of
   failing fast, and a job's pipe held by an unrelated job never reported
   end-of-file. The supervisor makes it durable rather than momentary, which is
   what turned a latent leak into one worth closing.

   The directory is read to the end BEFORE anything is closed, because closing
   descriptors while its own stream is open invalidates the walk. */
static void close_inherited_fds(int keep)
{
    int doomed[256];
    int count = 0;
    DIR *directory = opendir("/proc/self/fd");
    if (directory) {
        struct dirent *entry;
        bool overflowed = false;
        while ((entry = readdir(directory)) != NULL) {
            int fd = atoi(entry->d_name);
            if (fd <= 2 || fd == keep || fd == dirfd(directory))
                continue;
            if (count == (int)(sizeof doomed / sizeof *doomed)) {
                overflowed = true;
                break;
            }
            doomed[count++] = fd;
        }
        closedir(directory);
        if (!overflowed) {
            for (int index = 0; index < count; ++index)
                close(doomed[index]);
            return;
        }
    }
    long limit = sysconf(_SC_OPEN_MAX);
    if (limit < 3 || limit > 4096)
        limit = 4096;
    for (int fd = 3; fd < (int)limit; ++fd)
        if (fd != keep)
            close(fd);
}

/* Fork a supervised job. Returns the SUPERVISOR's pid -- which is what the
   editor waits on, kills by group, and stores as the job's pid. */
static pid_t fork_supervised(const ChildPlan *plan, const char *command)
{
    pid_t pid = fork();
    if (pid != 0)
        return pid;                     /* the editor, or -1 */

    /* --- supervisor --- */
    setpgid(0, 0);
    if (lifeline_write >= 0)
        close(lifeline_write);          /* or end-of-file would never come */
    pid_t worker = fork();
    if (worker < 0)
        _exit(127);
    if (worker == 0) {
        if (lifeline_read >= 0)
            close(lifeline_read);
        if (plan->stdin_null) {
            int null_fd = open("/dev/null", O_RDONLY);
            if (null_fd >= 0) {
                dup2(null_fd, STDIN_FILENO);
                close(null_fd);
            }
        } else if (plan->stdin_fd >= 0) {
            dup2(plan->stdin_fd, STDIN_FILENO);
        }
        if (plan->stdout_fd >= 0)
            dup2(plan->stdout_fd, STDOUT_FILENO);
        if (plan->stderr_fd >= 0)
            dup2(plan->stderr_fd, STDERR_FILENO);
        plan_close_all(plan);
        close_inherited_fds(-1);
        execl("/bin/sh", "sh", "-c", command, (char *)NULL);
        _exit(127);
    }
    plan_close_all(plan);
    close_inherited_fds(lifeline_read);
    supervise(worker);
    _exit(0);                           /* not reached */
}

static s7_pointer core_spawn_job(s7_scheme *sc, s7_pointer args)
{
    s7_pointer command = s7_car(args);
    if (!s7_is_string(command))
        return s7_wrong_type_arg_error(sc, "core-spawn-job", 1, command, "a string");
    size_t slot = 0;
    while (slot < MAX_JOBS && jobs[slot].pid > 0)
        ++slot;
    if (slot == MAX_JOBS)
        return core_error(sc, "job-limit", "too many asynchronous jobs");
    int descriptors[2];
    if (pipe(descriptors) < 0)
        return core_error(sc, "process-error", strerror(errno));
    ChildPlan plan = {.stdin_fd = -1,
                      .stdout_fd = descriptors[1],
                      .stderr_fd = descriptors[1],
                      .close_fds = {descriptors[0], descriptors[1]},
                      .close_count = 2};
    pid_t pid = fork_supervised(&plan, s7_string(command));
    if (pid < 0) {
        int saved = errno;
        close(descriptors[0]);
        close(descriptors[1]);
        return core_error(sc, "process-error", strerror(saved));
    }
    setpgid(pid, pid);                  /* also here; the child races us */
    close(descriptors[1]);
    int flags = fcntl(descriptors[0], F_GETFL, 0);
    if (flags >= 0)
        (void)fcntl(descriptors[0], F_SETFL, flags | O_NONBLOCK);
    s7_int id = next_job_id++;
    jobs[slot] = (AsyncJob){.fd = descriptors[0], .in_fd = -1, .pid = pid, .id = id};
    return s7_make_integer(sc, id);
}

static bool write_all(int fd, const char *data, size_t length);

/* A long-lived subprocess with a writable stdin and a clean stdout: the
   transport a request/response protocol (LSP) needs. stdout is delivered on the
   same job-output path as core-spawn-job, so Scheme frames it; stderr is left
   inherited so a server's logs are visible without corrupting the stdout
   stream. */
static s7_pointer core_spawn_process(s7_scheme *sc, s7_pointer args)
{
    s7_pointer command = s7_car(args);
    if (!s7_is_string(command))
        return s7_wrong_type_arg_error(sc, "core-spawn-process", 1, command, "a string");
    size_t slot = 0;
    while (slot < MAX_JOBS && jobs[slot].pid > 0)
        ++slot;
    if (slot == MAX_JOBS)
        return core_error(sc, "job-limit", "too many asynchronous jobs");
    int out_pipe[2];
    int in_pipe[2];
    if (pipe(out_pipe) < 0)
        return core_error(sc, "process-error", strerror(errno));
    if (pipe(in_pipe) < 0) {
        int saved = errno;
        close(out_pipe[0]);
        close(out_pipe[1]);
        return core_error(sc, "process-error", strerror(saved));
    }
    ChildPlan plan = {.stdin_fd = in_pipe[0],
                      .stdout_fd = out_pipe[1],
                      .stderr_fd = -1,
                      .close_fds = {in_pipe[0], in_pipe[1],
                                    out_pipe[0], out_pipe[1]},
                      .close_count = 4};
    pid_t pid = fork_supervised(&plan, s7_string(command));
    if (pid < 0) {
        int saved = errno;
        close(out_pipe[0]);
        close(out_pipe[1]);
        close(in_pipe[0]);
        close(in_pipe[1]);
        return core_error(sc, "process-error", strerror(saved));
    }
    setpgid(pid, pid);                  /* also here; the child races us */
    close(out_pipe[1]);
    close(in_pipe[0]);
    int flags = fcntl(out_pipe[0], F_GETFL, 0);
    if (flags >= 0)
        (void)fcntl(out_pipe[0], F_SETFL, flags | O_NONBLOCK);
    flags = fcntl(in_pipe[1], F_GETFL, 0);
    if (flags >= 0)
        (void)fcntl(in_pipe[1], F_SETFL, flags | O_NONBLOCK);
    s7_int id = next_job_id++;
    jobs[slot] = (AsyncJob){.fd = out_pipe[0], .in_fd = in_pipe[1], .pid = pid, .id = id};
    return s7_make_integer(sc, id);
}

static AsyncJob *find_job(s7_int id)
{
    for (size_t i = 0; i < MAX_JOBS; ++i)
        if (jobs[i].pid > 0 && jobs[i].id == id)
            return &jobs[i];
    return NULL;
}

static bool flush_job_input(AsyncJob *job)
{
    while (job->input_offset < job->input_length) {
        ssize_t count = write(job->in_fd, job->input + job->input_offset,
                              job->input_length - job->input_offset);
        if (count > 0) {
            job->input_offset += (size_t)count;
            continue;
        }
        if (count < 0 && errno == EINTR)
            continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            return true;
        close(job->in_fd);
        job->in_fd = -1;
        return false;
    }
    job->input_offset = 0;
    job->input_length = 0;
    return true;
}

static s7_pointer core_job_write(s7_scheme *sc, s7_pointer args)
{
    s7_pointer id_value = s7_car(args);
    s7_pointer data = s7_cadr(args);
    if (!s7_is_integer(id_value))
        return s7_wrong_type_arg_error(sc, "core-job-write", 1, id_value, "an integer");
    if (!s7_is_string(data))
        return s7_wrong_type_arg_error(sc, "core-job-write", 2, data, "a string");
    AsyncJob *job = find_job(s7_integer(id_value));
    if (!job)
        return core_error(sc, "unknown-job", "no such job");
    if (job->in_fd < 0)
        return core_error(sc, "no-stdin", "job has no writable input");
    size_t length = (size_t)s7_string_length(data);
    size_t queued = job->input_length - job->input_offset;
    if (length > MAX_JOB_INPUT - queued)
        return core_error(sc, "job-input-full", "queued process input exceeds 16 MiB");
    if (job->input_offset && queued)
        memmove(job->input, job->input + job->input_offset, queued);
    job->input_offset = 0;
    job->input_length = queued;
    size_t needed = queued + length;
    if (needed > job->input_capacity) {
        job->input_capacity = needed;
        job->input = checked_realloc(job->input, needed);
    }
    if (length)
        memcpy(job->input + queued, s7_string(data), length);
    job->input_length = needed;
    if (!flush_job_input(job))
        return core_error(sc, "process-error", strerror(errno));
    return s7_make_integer(sc, (s7_int)length);
}

static s7_pointer core_job_kill(s7_scheme *sc, s7_pointer args)
{
    s7_pointer id_value = s7_car(args);
    if (!s7_is_integer(id_value))
        return s7_wrong_type_arg_error(sc, "core-job-kill", 1, id_value, "an integer");
    AsyncJob *job = find_job(s7_integer(id_value));
    if (!job)
        return s7_f(sc);
    /* the GROUP: `sh -c` may not have exec'd into the command, and a pipeline
       is several processes -- signalling the shell alone orphans the rest */
    kill(-job->pid, SIGTERM);
    kill(job->pid, SIGTERM);
    return s7_t(sc);
}

/* Milliseconds a captured command may run before it is killed. This call
   blocks the event loop, so an unbounded one lets a slow or wedged tool freeze
   every client of a session; the cap turns that into a reportable status. */
#define CAPTURE_DEFAULT_TIMEOUT_MS 10000
#define CAPTURE_TIMEOUT_STATUS 124      /* the convention timeout(1) uses */

static long monotonic_millis(void)
{
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (long)now.tv_sec * 1000L + now.tv_nsec / 1000000L;
}

static s7_pointer core_capture(s7_scheme *sc, s7_pointer args)
{
    s7_pointer command = s7_car(args);
    if (!s7_is_string(command))
        return s7_wrong_type_arg_error(sc, "core-capture", 1, command, "a string");
    long timeout_ms = CAPTURE_DEFAULT_TIMEOUT_MS;
    if (s7_is_pair(s7_cdr(args))) {
        s7_pointer given = s7_cadr(args);
        if (!s7_is_integer(given))
            return s7_wrong_type_arg_error(sc, "core-capture", 2, given, "an integer");
        timeout_ms = (long)s7_integer(given);
        if (timeout_ms <= 0)
            timeout_ms = CAPTURE_DEFAULT_TIMEOUT_MS;
    }
    int descriptors[2];
    if (pipe(descriptors) < 0)
        return core_error(sc, "process-error", strerror(errno));
    /* Supervised like an asynchronous job, and for the same reason even though
       this one is short and the editor waits for it: "the editor was killed
       during a two-second `git status`" is a narrow window, but it is the same
       window that used to be argued away for everything else.

       stdin is /dev/null because a captured command is non-interactive by
       definition and this call blocks the event loop until it exits.
       Inheriting stdin lets a tool that reads it when not on a terminal --
       ripgrep searches stdin rather than the tree -- block the whole session
       forever. A pipeline inside the command still supplies its own stdin. */
    ChildPlan plan = {.stdin_fd = -1,
                      .stdout_fd = descriptors[1],
                      .stderr_fd = descriptors[1],
                      .stdin_null = true,
                      .close_fds = {descriptors[0], descriptors[1]},
                      .close_count = 2};
    pid_t pid = fork_supervised(&plan, s7_string(command));
    if (pid < 0) {
        int saved = errno;
        close(descriptors[0]);
        close(descriptors[1]);
        return core_error(sc, "process-error", strerror(saved));
    }
    close(descriptors[1]);
    setpgid(pid, pid);                  /* also set here; the child races us */
    char *output = NULL;
    size_t length = 0;
    size_t capacity = 0;
    char chunk[4096];
    long deadline = monotonic_millis() + timeout_ms;
    bool timed_out = false;
    for (;;) {
        long remaining = deadline - monotonic_millis();
        if (remaining <= 0) {
            timed_out = true;
            break;
        }
        struct pollfd waiting = {.fd = descriptors[0], .events = POLLIN};
        int ready = poll(&waiting, 1, (int)remaining);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (ready == 0) {
            timed_out = true;
            break;
        }
        ssize_t got = read(descriptors[0], chunk, sizeof(chunk));
        if (got < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (got == 0)
            break;
        if (length + (size_t)got > capacity) {
            capacity = (length + (size_t)got) * 2;
            output = checked_realloc(output, capacity);
        }
        memcpy(output + length, chunk, (size_t)got);
        length += (size_t)got;
    }
    /* A timed-out child is killed rather than left behind holding the pipe;
       whatever it produced before the deadline is still returned. */
    if (timed_out) {
        kill(-pid, SIGKILL);            /* the whole group */
        kill(pid, SIGKILL);             /* and the shell, if setpgid lost the race */
    }
    close(descriptors[0]);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR)
        ;
    int code = timed_out ? CAPTURE_TIMEOUT_STATUS
                         : (WIFEXITED(status) ? WEXITSTATUS(status)
                            : (WIFSIGNALED(status) ? 128 + WTERMSIG(status) : -1));
    s7_pointer text =
        s7_make_string_with_length(sc, output ? output : "", (s7_int)length);
    free(output);
    return s7_list(sc, 2, s7_make_integer(sc, code), text);
}

/* Move another connected client's view; defined below the session client
   type it manipulates. Returns 0 ok, 1 unknown buffer, 2 unknown/disconnected
   client, 3 no active session. */
static int steer_client(const char *target, const char *buffer_name);

static s7_pointer core_steer_client(s7_scheme *sc, s7_pointer args)
{
    s7_pointer target = s7_car(args);
    s7_pointer buffer_name = s7_cadr(args);
    if (!s7_is_string(target))
        return s7_wrong_type_arg_error(sc, "core-steer-client", 1, target, "a string");
    if (!s7_is_string(buffer_name))
        return s7_wrong_type_arg_error(sc, "core-steer-client", 2, buffer_name, "a string");
    switch (steer_client(s7_string(target), s7_string(buffer_name))) {
    case 0:
        return s7_make_string(sc, s7_string(buffer_name));
    case 1:
        return core_error(sc, "unknown-buffer", "buffer does not exist");
    case 2:
        return s7_f(sc);
    default:
        return core_error(sc, "no-session", "steering requires the session event loop");
    }
}

static void define_primitives(s7_scheme *sc)
{
    s7_define_function(sc, "core-buffer-text", core_buffer_text, 0, 0, false,
                       "Return the current immutable buffer snapshot as text.");
    s7_define_function(sc, "core-buffer-version", core_buffer_version, 0, 0, false,
                       "Return the monotonically increasing buffer version.");
    s7_define_function(sc, "core-buffer-length", core_buffer_length, 0, 0, false,
                       "Return the current buffer length in bytes.");
    s7_define_function(sc, "core-buffer-name", core_buffer_name, 0, 0, false,
                       "Return the current client's buffer name.");
    s7_define_function(sc, "core-buffer-names", core_buffer_names, 0, 0, false,
                       "Return all named buffers in creation order.");
    s7_define_function(sc, "core-buffer-path", core_buffer_path, 0, 0, false,
                       "Return the current buffer's backing path or false.");
    s7_define_function(sc, "core-buffer-modified?", core_buffer_modified, 0, 0, false,
                       "Return whether the current buffer has unsaved edits.");
    s7_define_function(sc, "core-buffer-saved-text", core_buffer_saved_text, 0, 0, false,
                       "Return the current file buffer's last-saved baseline or false.");
    s7_define_function(sc, "core-buffer-disk-text", core_buffer_disk_text, 0, 0, false,
                       "Read the current file buffer's bytes from disk.");
    s7_define_function(sc, "core-buffer-create", core_buffer_create, 2, 0, false,
                       "Create a named buffer without switching clients.");
    s7_define_function(sc, "core-buffer-switch", core_buffer_switch, 1, 0, false,
                       "Switch the requesting client to a named buffer.");
    s7_define_function(sc, "core-buffer-fork", core_buffer_fork, 1, 0, false,
                       "Fork the current immutable snapshot and switch the requesting client.");
    s7_define_function(sc, "core-buffer-delete", core_buffer_delete, 1, 0, false,
                       "Delete an unviewed named buffer.");
    s7_define_function(sc, "core-buffer-open", core_buffer_open, 1, 0, false,
                       "Open a file into a named buffer and switch the requesting client.");
    s7_define_function(sc, "core-buffer-save", core_buffer_save, 0, 0, false,
                       "Atomically save the current file-backed buffer.");
    s7_define_function(sc, "core-buffer-reload", core_buffer_reload, 0, 0, false,
                       "Reload a clean file-backed buffer as a disk transaction.");
    s7_define_function(sc, "core-buffer-merge-commit", core_buffer_merge_commit, 3, 0, false,
                       "Atomically commit a checked disk merge and update its baseline.");
    s7_define_function(sc, "core-storage-stats", core_storage_stats, 0, 0, false,
                       "Return live rope nodes, leaves, leaf bytes, and snapshots.");
    s7_define_function(sc, "core-byte-length", core_byte_length, 1, 0, false,
                       "Return a string's byte length.");
    s7_define_function(sc, "core-buffer-slice", core_buffer_slice, 2, 0, false,
                       "Return the text in a half-open byte range.");
    s7_define_function(sc, "core-buffer-codepoints", core_buffer_codepoints, 0, 0, false,
                       "Return decoded (codepoint start-byte end-byte) records.");
    s7_define_function(sc, "core-line-starts", core_line_starts, 1, 0, false,
                       "Return a vector of the byte offsets at which a string's lines begin.");
    s7_define_function(sc, "core-apply-transaction", core_apply_transaction, 3, 0, false,
                       "Atomically apply (start end text) edits at an exact base version.");
    s7_define_function(sc, "core-apply-changeset", core_apply_changeset, 2, 0, false,
                       "Atomically apply exact-version edits across named buffers.");
    s7_define_function(sc, "core-rebase-transaction", core_rebase_transaction, 3, 0, false,
                       "Forward-map and atomically apply edits from an older version.");
    s7_define_function(sc, "core-undo", core_undo, 1, 0, false,
                       "Restore the previous immutable snapshot and advance the version.");
    s7_define_function(sc, "core-redo", core_redo, 1, 0, false,
                       "Restore the next immutable snapshot and advance the version.");
    s7_define_function(sc, "core-transactions", core_transactions, 0, 0, false,
                       "Return (version author kind) entries in commit order.");
    s7_define_function(sc, "core-changes-since", core_changes_since, 1, 0, false,
                       "Return content-bearing transactions after a buffer version.");
    s7_define_function(sc, "core-journal-enable", core_journal_enable, 1, 0, false,
                       "Start a flushed write-ahead journal for the current buffer.");
    s7_define_function(sc, "core-journal-ledger-enable", core_journal_ledger_enable, 1, 0, false,
                       "Create the durable session commit ledger for journaled changesets.");
    s7_define_function(sc, "core-journal-disable", core_journal_disable, 0, 0, false,
                       "Close the current buffer's write-ahead journal.");
    s7_define_function(sc, "core-journal-recover", core_journal_recover, 2, 0, false,
                       "Replay a write-ahead journal into a new named buffer.");
    s7_define_function(sc, "core-shared-register-configure", core_shared_register_configure,
                       1, 0, false, "Configure an owner-only shared register bank.");
    s7_define_function(sc, "core-shared-register-write", core_shared_register_write,
                       2, 0, false, "Atomically write a bounded shared register payload.");
    s7_define_function(sc, "core-shared-register-read", core_shared_register_read,
                       1, 0, false, "Read a bounded shared register payload.");
    s7_define_function(sc, "core-workspace-announce", core_workspace_announce,
                       1, 0, false, "Atomically advertise this session's workspace metadata.");
    s7_define_function(sc, "core-workspace-sessions", core_workspace_sessions,
                       0, 0, false, "List live sibling session sockets and workspace metadata.");
    s7_define_function(sc, "core-workspace-reap", core_workspace_reap,
                       0, 0, false, "Remove advertisements whose session socket is missing.");
    s7_define_function(sc, "core-stop", core_stop, 0, 0, false,
                       "Request a clean stop of the current session event loop.");
    s7_define_function(sc, "core-view-changed", core_view_changed, 0, 0, false,
                       "Notify subscribed viewers that non-text rendered state changed.");
    s7_define_function(sc, "core-client-view-changed", core_client_view_changed, 1, 0, false,
                       "Notify one client that its non-text rendered state changed.");
    s7_define_function(sc, "core-all-views-changed", core_all_views_changed, 0, 0, false,
                       "Notify every client that session-wide rendered state changed.");
    s7_define_function(sc, "core-current-client", core_current_client, 0, 0, false,
                       "Return the identity bound to the request currently being evaluated.");
    s7_define_function(sc, "core-current-profile", core_current_profile, 0, 0, false,
                       "Return the server-assigned capability profile for the current request.");
    s7_define_function(sc, "core-ts-languages", core_ts_languages, 0, 0, false,
                       "Return registered in-process tree-sitter grammar names.");
    s7_define_function(sc, "core-ts-parse", core_ts_parse, 1, 0, false,
                       "Parse the current buffer and return its root node type.");
    s7_define_function(sc, "core-ts-query", core_ts_query, 2, 0, false,
                       "Run a tree-sitter query and return capture/type/byte ranges.");
    s7_define_function(sc, "core-ts-query-range", core_ts_query_range, 4, 0, false,
                       "Run a tree-sitter query inside a current-buffer byte range.");
    s7_define_function(sc, "core-ts-node-at", core_ts_node_at, 2, 0, false,
                       "Return the innermost named node at a byte offset.");
    s7_define_function(sc, "core-ts-expand", core_ts_expand, 3, 0, false,
                       "Return the next named node containing a byte range.");
    s7_define_function(sc, "core-ts-children", core_ts_children, 3, 0, false,
                       "Return named children of the node spanning a byte range.");
    s7_define_function(sc, "core-ts-status", core_ts_status, 1, 0, false,
                       "Return parse, incremental replay, and query work counters.");
    s7_define_function(sc, "core-ts-changed-ranges", core_ts_changed_ranges, 1, 0, false,
                       "Return version-stamped ranges changed by the last syntax reparse.");
    s7_define_function(sc, "core-spawn-job", core_spawn_job, 1, 0, false,
                       "Spawn a shell job whose output is delivered on the server event loop.");
    s7_define_function(sc, "core-spawn-process", core_spawn_process, 1, 0, false,
                       "Spawn a long-lived shell process with writable stdin and clean stdout.");
    s7_define_function(sc, "core-job-write", core_job_write, 2, 0, false,
                       "Write bytes to a spawned process's stdin; return the byte count.");
    s7_define_function(sc, "core-job-kill", core_job_kill, 1, 0, false,
                       "Terminate a spawned job; #f if the id is not live.");
    s7_define_function(sc, "core-capture", core_capture, 1, 1, false,
                       "Run a shell command under a timeout; return (exit-code merged-output).");
    s7_define_function(sc, "core-steer-client", core_steer_client, 2, 0, false,
                       "Move another client's view to a buffer and notify it; #f if not connected.");
}

static void cleanup(void)
{
    if (changeset_ledger)
        fclose(changeset_ledger);
    changeset_ledger = NULL;
    free(changeset_ledger_path);
    free(changeset_ledger_id);
    changeset_ledger_path = NULL;
    changeset_ledger_id = NULL;
    free(shared_register_dir);
    shared_register_dir = NULL;
    free(session_socket_path);
    session_socket_path = NULL;
    ts_parser_delete(ts_c_parser);
    ts_parser_delete(ts_scheme_parser);
    ts_c_parser = NULL;
    ts_scheme_parser = NULL;
    for (size_t grammar = 0; grammar < 2; ++grammar) {
        ts_query_delete(ts_cached_queries[grammar]);
        free(ts_cached_query_sources[grammar]);
        ts_cached_queries[grammar] = NULL;
        ts_cached_query_sources[grammar] = NULL;
    }
    for (size_t i = 0; i < buffer_count; ++i)
        destroy_buffer(buffers[i]);
    free(buffers);
    buffers = NULL;
    buffer_count = 0;
    buffer_capacity = 0;
    active_buffer = NULL;
}

static s7_scheme *load_image(const char *image, const char *initial_text)
{
    active_buffer = create_buffer("*scratch*", initial_text, strlen(initial_text));
    s7_scheme *sc = s7_init();
    define_primitives(sc);
    const char *slash = strrchr(image, '/');
    size_t runtime_length = slash ? (size_t)(slash - image) : 1;
    const char *runtime_source = slash ? image : ".";
    char *runtime = checked_realloc(NULL, runtime_length + 1);
    memcpy(runtime, runtime_source, runtime_length);
    runtime[runtime_length] = '\0';
    s7_define_variable(sc, "*kmacs-runtime*", s7_make_string(sc, runtime));
    free(runtime);
    if (!s7_load(sc, image)) {
        fprintf(stderr, "kmacs-core: cannot load %s\n", image);
        cleanup();
        s7_free(sc);
        return NULL;
    }
    /* s7_load only reports whether the file could be opened, so a module that
       raises part-way through would otherwise leave a half-built image that
       fails much later and far less clearly. The image sets this sentinel once
       every stock module has loaded. */
    s7_pointer ready = s7_name_to_value(sc, "*kmacs-image-ready*");
    if (ready == s7_undefined(sc) || !s7_is_boolean(ready) || !s7_boolean(sc, ready)) {
        fprintf(stderr, "kmacs-core: %s did not finish loading\n", image);
        cleanup();
        s7_free(sc);
        return NULL;
    }
    return sc;
}

static char *evaluate(s7_scheme *sc, const char *expression)
{
    s7_pointer result = s7_eval_c_string(sc, expression);
    return s7_object_to_c_string(sc, result);
}

static int run_batch(const char *image, const char *initial_text, const char *expression)
{
    s7_scheme *sc = load_image(image, initial_text);
    if (!sc)
        return 1;
    current_client_name = "batch";
    current_client_profile = "trusted";
    EditorBuffer *batch_buffer = active_buffer;
    batch_buffer->viewers++;
    active_client_buffer_slot = &batch_buffer;
    char *rendered = evaluate(sc, expression);
    active_client_buffer_slot = NULL;
    current_client_name = NULL;
    current_client_profile = NULL;
    puts(rendered);
    free(rendered);
    cleanup();
    s7_free(sc);
    return 0;
}

#define MAX_CLIENTS 32
#define MAX_FRAME_SIZE (16u * 1024u * 1024u)
#define MAX_FRAME_HEADER 63u
#define MAX_BUFFERED_INPUT (MAX_FRAME_SIZE + MAX_FRAME_HEADER + 1u)

typedef struct SessionClient {
    int fd;
    char *input;
    char *name;
    char *profile;
    EditorBuffer *buffer;
    size_t length;
    size_t capacity;
    size_t expected;
    bool watching;
    bool view_pending;
    enum { FRAME_NONE, FRAME_HELLO, FRAME_EVAL, FRAME_WATCH } frame;
} SessionClient;

static s7_pointer core_client_view_changed(s7_scheme *sc, s7_pointer args)
{
    s7_pointer name = s7_car(args);
    if (!s7_is_string(name))
        return s7_wrong_type_arg_error(sc, "core-client-view-changed", 1, name, "a string");
    if (!session_clients)
        return s7_f(sc);
    for (size_t i = 0; i < MAX_CLIENTS; ++i) {
        SessionClient *client = &session_clients[i];
        if (client->fd >= 0 && client->name && strcmp(client->name, s7_string(name)) == 0) {
            client->view_pending = true;
            session_change_serial++;
            return s7_t(sc);
        }
    }
    return s7_f(sc);
}

static s7_pointer core_all_views_changed(s7_scheme *sc, s7_pointer args)
{
    (void)args;
    if (!session_clients)
        return s7_f(sc);
    bool found = false;
    for (size_t i = 0; i < MAX_CLIENTS; ++i) {
        if (session_clients[i].fd < 0)
            continue;
        session_clients[i].view_pending = true;
        found = true;
    }
    if (found)
        session_change_serial++;
    return s7_make_boolean(sc, found);
}

static bool write_all(int fd, const char *data, size_t length)
{
    while (length) {
        ssize_t written = write(fd, data, length);
        if (written < 0) {
            if (errno == EINTR)
                continue;
            return false;
        }
        data += written;
        length -= (size_t)written;
    }
    return true;
}

static bool send_result(int fd, const char *kind, const char *result)
{
    size_t length = strlen(result);
    char header[64];
    int header_length = snprintf(header, sizeof(header), "%s %zu\n", kind, length);
    return header_length > 0 && write_all(fd, header, (size_t)header_length) &&
           write_all(fd, result, length);
}

static char *evaluate_session(s7_scheme *sc, const char *expression, bool *success)
{
    s7_pointer procedure = s7_name_to_value(sc, "session-evaluate");
    if (procedure == s7_undefined(sc) || !s7_is_procedure(procedure)) {
        *success = true;
        return evaluate(sc, expression);
    }
    s7_pointer wrapped = s7_call(sc, procedure,
                                 s7_list(sc, 1, s7_make_string(sc, expression)));
    if (!s7_is_list(sc, wrapped) || s7_list_length(sc, wrapped) != 2 ||
        !s7_is_boolean(s7_car(wrapped))) {
        *success = false;
        return copy_c_string("(invalid session-evaluate result)");
    }
    *success = s7_boolean(sc, s7_car(wrapped));
    return s7_object_to_c_string(sc, s7_cadr(wrapped));
}

static void notify_client(s7_scheme *sc, const char *procedure_name, const char *name)
{
    s7_pointer procedure = s7_name_to_value(sc, procedure_name);
    if (procedure != s7_undefined(sc) && s7_is_procedure(procedure))
        s7_call(sc, procedure, s7_list(sc, 1, s7_make_string(sc, name)));
}

static void notify_client_connected(s7_scheme *sc, const char *name, const char *profile)
{
    s7_pointer procedure = s7_name_to_value(sc, "client-connected");
    if (procedure != s7_undefined(sc) && s7_is_procedure(procedure))
        s7_call(sc, procedure,
                s7_list(sc, 2, s7_make_string(sc, name), s7_make_string(sc, profile)));
}

static bool client_name_available(s7_scheme *sc, const char *name)
{
    s7_pointer procedure = s7_name_to_value(sc, "client-name-available?");
    if (procedure == s7_undefined(sc) || !s7_is_procedure(procedure))
        return true;
    return s7_boolean(sc, s7_call(sc, procedure,
                                  s7_list(sc, 1, s7_make_string(sc, name))));
}

static bool capability_profile_exists(s7_scheme *sc, const char *profile)
{
    if (strcmp(profile, "trusted") == 0)
        return true;
    s7_pointer procedure = s7_name_to_value(sc, "capability-profile?");
    if (procedure == s7_undefined(sc) || !s7_is_procedure(procedure))
        return false;
    return s7_boolean(sc, s7_call(sc, procedure,
                                  s7_list(sc, 1, s7_make_string(sc, profile))));
}

static bool valid_client_name(const char *name, size_t length)
{
    if (!length || length > 128)
        return false;
    for (size_t i = 0; i < length; ++i) {
        unsigned char c = (unsigned char)name[i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
              (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.'))
            return false;
    }
    return true;
}

static void consume_input(SessionClient *client, size_t count)
{
    memmove(client->input, client->input + count, client->length - count);
    client->length -= count;
}

static bool process_client(SessionClient *client, s7_scheme *sc)
{
    while (true) {
        if (!client->expected) {
            char *newline = memchr(client->input, '\n', client->length);
            if (!newline)
                return true;
            size_t header_length = (size_t)(newline - client->input);
            char header[64];
            if (header_length >= sizeof(header))
                return false;
            memcpy(header, client->input, header_length);
            header[header_length] = '\0';
            size_t expected = 0;
            char extra = '\0';
            int eval_fields = sscanf(header, "EVAL %zu%c", &expected, &extra);
            int hello_fields = sscanf(header, "HELLO %zu%c", &expected, &extra);
            int watch_fields = sscanf(header, "WATCH %zu%c", &expected, &extra);
            if (eval_fields == 1)
                client->frame = FRAME_EVAL;
            else if (hello_fields == 1)
                client->frame = FRAME_HELLO;
            else if (watch_fields == 1)
                client->frame = FRAME_WATCH;
            else
                return false;
            if (expected == 0 || expected > MAX_FRAME_SIZE ||
                (client->frame == FRAME_EVAL && !client->name) ||
                (client->frame == FRAME_WATCH && !client->name) ||
                (client->frame == FRAME_HELLO && client->name))
                return false;
            client->expected = expected;
            consume_input(client, header_length + 1);
        }
        if (client->length < client->expected)
            return true;
        size_t payload_length = client->expected;
        char *payload = checked_realloc(NULL, payload_length + 1);
        memcpy(payload, client->input, payload_length);
        payload[payload_length] = '\0';
        consume_input(client, client->expected);
        client->expected = 0;
        bool sent = false;
        if (client->frame == FRAME_HELLO) {
            const char *profile = profile_for_identity(payload);
            if (!valid_client_name(payload, payload_length) ||
                !client_name_available(sc, payload) || !profile) {
                free(payload);
                return false;
            }
            if (!capability_profile_exists(sc, profile)) {
                free(payload);
                return false;
            }
            client->name = payload;
            client->profile = copy_c_string(profile);
            client->buffer = buffers[0];
            client->buffer->viewers++;
            active_buffer = client->buffer;
            notify_client_connected(sc, client->name, client->profile);
            sent = send_result(client->fd, "OK", "#t");
        } else if (client->frame == FRAME_WATCH) {
            if (strcmp(payload, "version") != 0) {
                free(payload);
                return false;
            }
            free(payload);
            client->watching = true;
            sent = send_result(client->fd, "OK", "#t");
        } else {
            active_buffer = client->buffer;
            active_client_buffer_slot = &client->buffer;
            current_client_name = client->name;
            current_client_profile = client->profile;
            bool success = false;
            char *result = evaluate_session(sc, payload, &success);
            current_client_name = NULL;
            current_client_profile = NULL;
            active_client_buffer_slot = NULL;
            free(payload);
            sent = send_result(client->fd, success ? "OK" : "ERR", result);
            free(result);
        }
        client->frame = FRAME_NONE;
        if (!sent)
            return false;
    }
}

static bool send_version_event(SessionClient *client, EditorBuffer *buffer)
{
    char version[64];
    int length = snprintf(version, sizeof(version), "%lld", (long long)buffer->version);
    return length > 0 && send_result(client->fd, "EVENT", version);
}

/* Point another client's buffer slot at a named buffer and, if it is watching,
   push it a view event so it repaints. Selection is Scheme policy keyed by
   (client, buffer), so the steering layer seeds the destination cursor before
   calling this; on repaint the target restores that context. */
static int steer_client(const char *target, const char *buffer_name)
{
    if (!session_clients)
        return 3;
    EditorBuffer *buffer = find_buffer(buffer_name);
    if (!buffer)
        return 1;
    for (size_t i = 0; i < MAX_CLIENTS; ++i) {
        SessionClient *client = &session_clients[i];
        if (client->fd < 0 || !client->name || strcmp(client->name, target) != 0)
            continue;
        if (client->buffer != buffer) {
            if (client->buffer && client->buffer->viewers)
                client->buffer->viewers--;
            buffer->viewers++;
            client->buffer = buffer;
            if (current_client_name && strcmp(target, current_client_name) == 0)
                active_buffer = buffer;
        }
        if (client->watching)
            (void)send_version_event(client, buffer);
        return 0;
    }
    return 2;
}

static void close_client(SessionClient *client, s7_scheme *sc)
{
    if (client->name)
        notify_client(sc, "client-disconnected", client->name);
    if (client->buffer && client->buffer->viewers)
        client->buffer->viewers--;
    close(client->fd);
    free(client->input);
    free(client->name);
    free(client->profile);
    *client = (SessionClient){.fd = -1};
}

static void broadcast_version_events(SessionClient clients[MAX_CLIENTS],
                                     EditorBuffer *buffer, s7_scheme *sc)
{
    if (!buffer)
        return;
    for (size_t watcher = 0; watcher < MAX_CLIENTS; ++watcher) {
        if (clients[watcher].fd >= 0 && clients[watcher].watching &&
            clients[watcher].buffer == buffer &&
            !send_version_event(&clients[watcher], buffer))
            close_client(&clients[watcher], sc);
    }
}

static void broadcast_pending_version_events(SessionClient clients[MAX_CLIENTS],
                                             s7_scheme *sc)
{
    for (size_t i = 0; i < buffer_count; ++i) {
        if (!buffers[i]->notify_pending)
            continue;
        buffers[i]->notify_pending = false;
        broadcast_version_events(clients, buffers[i], sc);
    }
    for (size_t i = 0; i < MAX_CLIENTS; ++i) {
        if (clients[i].fd < 0 || !clients[i].view_pending)
            continue;
        clients[i].view_pending = false;
        if (clients[i].watching && !send_version_event(&clients[i], clients[i].buffer))
            close_client(&clients[i], sc);
    }
}

static int create_listener(const char *socket_path)
{
    if (strlen(socket_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        fprintf(stderr, "kmacs-core: socket path is too long\n");
        return -1;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("kmacs-core: socket");
        return -1;
    }
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    strcpy(address.sun_path, socket_path);
    unlink(socket_path);
    if (bind(fd, (struct sockaddr *)&address, sizeof(address)) < 0) {
        perror("kmacs-core: bind");
        close(fd);
        return -1;
    }
    if (chmod(socket_path, S_IRUSR | S_IWUSR) < 0 || listen(fd, 16) < 0) {
        perror("kmacs-core: chmod/listen");
        close(fd);
        unlink(socket_path);
        return -1;
    }
    return fd;
}

static bool peer_is_session_owner(int fd)
{
#if defined(__linux__)
    struct ucred credentials;
    socklen_t length = sizeof(credentials);
    return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &credentials, &length) == 0 &&
           length == sizeof(credentials) && credentials.uid == geteuid();
#elif defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
    uid_t uid;
    gid_t gid;
    return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid();
#else
#error "kmacs-core needs Unix peer credential support on this platform"
#endif
}

static void read_job_output(AsyncJob *job, s7_scheme *sc)
{
    char chunk[4096];
    while (!job->output_closed) {
        ssize_t count = read(job->fd, chunk, sizeof(chunk));
        if (count > 0) {
            notify_job(sc, job->id, chunk, (size_t)count, false, 0);
            continue;
        }
        if (count < 0 && errno == EINTR)
            continue;
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
            break;
        close(job->fd);
        job->fd = -1;
        job->output_closed = true;
    }
}

static void reap_jobs(s7_scheme *sc)
{
    for (size_t i = 0; i < MAX_JOBS; ++i) {
        if (jobs[i].pid <= 0)
            continue;
        int wait_status = 0;
        pid_t result = waitpid(jobs[i].pid, &wait_status, WNOHANG);
        if (result <= 0)
            continue;
        if (!jobs[i].output_closed)
            read_job_output(&jobs[i], sc);
        int status = WIFEXITED(wait_status) ? WEXITSTATUS(wait_status) :
                     WIFSIGNALED(wait_status) ? 128 + WTERMSIG(wait_status) : 1;
        if (jobs[i].in_fd >= 0)
            close(jobs[i].in_fd);
        free(jobs[i].input);
        notify_job(sc, jobs[i].id, "", 0, true, status);
        jobs[i] = (AsyncJob){.fd = -1, .in_fd = -1};
    }
}

/* How long a job may take to honour SIGTERM before it is taken by force. Long
   enough for a language server to finish the shutdown it was already asked for
   through its own protocol, short enough that quitting the editor never feels
   like it hung. */
#define STOP_GRACE_MS 300

/* Every child, by process group, on the way out.

   Politely first, then not. The blocking wait used to be unconditional, so a
   job that ignored SIGTERM hung the editor's exit FOREVER -- and the
   supervisor makes that easier to reach on purpose, since it ignores SIGTERM
   rather than letting a stray one decapitate the watchdog. Escalating is also
   what makes the supervisor unnecessary here: on a clean exit this reaps
   everything before the lifeline is ever closed. */
static void stop_jobs(void)
{
    bool finished[MAX_JOBS] = {false};
    for (size_t i = 0; i < MAX_JOBS; ++i)
        if (jobs[i].pid > 0) {
            kill(-jobs[i].pid, SIGTERM);
            kill(jobs[i].pid, SIGTERM);
        }
    long deadline = monotonic_millis() + STOP_GRACE_MS;
    for (;;) {
        bool waiting = false;
        for (size_t i = 0; i < MAX_JOBS; ++i) {
            if (jobs[i].pid <= 0 || finished[i])
                continue;
            if (waitpid(jobs[i].pid, NULL, WNOHANG) > 0)
                finished[i] = true;
            else
                waiting = true;
        }
        if (!waiting || monotonic_millis() >= deadline)
            break;
        poll(NULL, 0, 10);
    }
    for (size_t i = 0; i < MAX_JOBS; ++i) {
        if (jobs[i].pid <= 0)
            continue;
        if (!finished[i]) {
            kill(-jobs[i].pid, SIGKILL);
            kill(jobs[i].pid, SIGKILL);
        }
        if (jobs[i].fd >= 0)
            close(jobs[i].fd);
        if (jobs[i].in_fd >= 0)
            close(jobs[i].in_fd);
        free(jobs[i].input);
        if (!finished[i])
            (void)waitpid(jobs[i].pid, NULL, 0);
        jobs[i] = (AsyncJob){.fd = -1, .in_fd = -1};
    }
}

static void notify_disk_changed(s7_scheme *sc, EditorBuffer *buffer, bool exists)
{
    s7_pointer procedure = s7_name_to_value(sc, "buffer-disk-changed");
    if (procedure == s7_undefined(sc) || !s7_is_procedure(procedure))
        return;
    EditorBuffer *previous = active_buffer;
    active_buffer = buffer;
    s7_call(sc, procedure,
            s7_list(sc, 3, s7_make_string(sc, buffer->name),
                    s7_make_boolean(sc, exists),
                    s7_make_boolean(sc, buffer->modified)));
    active_buffer = previous;
}

static void check_disk_changes(s7_scheme *sc)
{
    static uint64_t next_check;
    struct timespec now;
    if (clock_gettime(CLOCK_MONOTONIC, &now) < 0)
        return;
    uint64_t milliseconds = (uint64_t)now.tv_sec * 1000u + (uint64_t)now.tv_nsec / 1000000u;
    if (milliseconds < next_check)
        return;
    next_check = milliseconds + 250u;
    for (size_t i = 0; i < buffer_count; ++i) {
        EditorBuffer *buffer = buffers[i];
        if (!buffer->path)
            continue;
        struct stat metadata;
        if (stat(buffer->path, &metadata) < 0) {
            if (!buffer->disk_missing) {
                buffer->disk_state_valid = false;
                buffer->disk_missing = true;
                notify_disk_changed(sc, buffer, false);
            }
            continue;
        }
        bool changed = !buffer->disk_state_valid || buffer->disk_missing ||
                       buffer->disk_device != metadata.st_dev ||
                       buffer->disk_inode != metadata.st_ino ||
                       buffer->disk_size != metadata.st_size ||
                       buffer->disk_mtime != metadata.st_mtime ||
                       buffer->disk_mtime_nsec != metadata.st_mtim.tv_nsec;
        if (!changed)
            continue;
        buffer->disk_device = metadata.st_dev;
        buffer->disk_inode = metadata.st_ino;
        buffer->disk_size = metadata.st_size;
        buffer->disk_mtime = metadata.st_mtime;
        buffer->disk_mtime_nsec = metadata.st_mtim.tv_nsec;
        buffer->disk_state_valid = true;
        buffer->disk_missing = false;
        notify_disk_changed(sc, buffer, true);
    }
}

static int run_server(const char *image, const char *initial_text, const char *socket_path,
                      const char *capability_map)
{
    if (!load_capability_map(capability_map)) {
        cleanup_capability_map();
        return 1;
    }
    s7_scheme *sc = load_image(image, initial_text);
    if (!sc) {
        cleanup_capability_map();
        return 1;
    }
    int listener = create_listener(socket_path);
    if (listener < 0) {
        cleanup();
        s7_free(sc);
        cleanup_capability_map();
        return 1;
    }
    session_socket_path = copy_c_string(socket_path);
    SessionClient clients[MAX_CLIENTS];
    for (size_t i = 0; i < MAX_CLIENTS; ++i)
        clients[i] = (SessionClient){.fd = -1};
    session_clients = clients;
    /* Image initialization may mark render-only state dirty before any viewer
       exists. New clients fetch the complete initial model, so those marks are
       already observed and must not leak into the first targeted event. */
    for (size_t i = 0; i < buffer_count; ++i)
        buffers[i]->notify_pending = false;

    while (server_running) {
        struct pollfd descriptors[MAX_CLIENTS + MAX_JOBS * 2 + 1];
        descriptors[0] = (struct pollfd){.fd = listener, .events = POLLIN};
        for (size_t i = 0; i < MAX_CLIENTS; ++i)
            descriptors[i + 1] = (struct pollfd){.fd = clients[i].fd, .events = POLLIN};
        for (size_t i = 0; i < MAX_JOBS; ++i)
            descriptors[MAX_CLIENTS + 1 + i] =
                (struct pollfd){.fd = (jobs[i].pid > 0 && !jobs[i].output_closed) ? jobs[i].fd : -1,
                                .events = POLLIN};
        for (size_t i = 0; i < MAX_JOBS; ++i)
            descriptors[MAX_CLIENTS + MAX_JOBS + 1 + i] =
                (struct pollfd){.fd = (jobs[i].pid > 0 && jobs[i].in_fd >= 0 &&
                                       jobs[i].input_offset < jobs[i].input_length)
                                          ? jobs[i].in_fd : -1,
                                .events = POLLOUT};
        int ready = poll(descriptors, MAX_CLIENTS + MAX_JOBS * 2 + 1, 50);
        if (ready < 0) {
            if (errno == EINTR)
                continue;
            perror("kmacs-core: poll");
            break;
        }
        if (descriptors[0].revents & POLLIN) {
            int client_fd = accept(listener, NULL, NULL);
            if (client_fd >= 0) {
                /* A refused connection is a bare reset at the other end, which
                   is the whole diagnostic the user gets unless it is said here.
                   Both refusals are things an ordinary setup runs into -- a
                   viewer started under sudo, or one too many agents -- and
                   neither is guessable from "Connection reset by peer". */
                if (!peer_is_session_owner(client_fd)) {
                    fprintf(stderr, "kmacs-core: refused a connection from another user\n");
                    close(client_fd);
                    continue;
                }
                size_t slot = 0;
                while (slot < MAX_CLIENTS && clients[slot].fd >= 0)
                    ++slot;
                if (slot == MAX_CLIENTS) {
                    fprintf(stderr, "kmacs-core: refused a connection: %d clients already attached\n",
                            MAX_CLIENTS);
                    close(client_fd);
                } else {
                    clients[slot] = (SessionClient){.fd = client_fd};
                }
            }
        }
        for (size_t i = 0; i < MAX_JOBS; ++i) {
            short events = descriptors[MAX_CLIENTS + 1 + i].revents;
            if (jobs[i].pid > 0 && (events & (POLLIN | POLLHUP | POLLERR))) {
                size_t serial_before = session_change_serial;
                read_job_output(&jobs[i], sc);
                if (session_change_serial != serial_before)
                    broadcast_pending_version_events(clients, sc);
            }
            short input_events = descriptors[MAX_CLIENTS + MAX_JOBS + 1 + i].revents;
            if (jobs[i].pid > 0 && (input_events & POLLOUT))
                (void)flush_job_input(&jobs[i]);
            else if (jobs[i].pid > 0 && (input_events & (POLLHUP | POLLERR | POLLNVAL))) {
                close(jobs[i].in_fd);
                jobs[i].in_fd = -1;
            }
        }
        size_t serial_before_reap = session_change_serial;
        reap_jobs(sc);
        if (session_change_serial != serial_before_reap)
            broadcast_pending_version_events(clients, sc);
        size_t serial_before_disk = session_change_serial;
        check_disk_changes(sc);
        if (session_change_serial != serial_before_disk)
            broadcast_pending_version_events(clients, sc);
        for (size_t i = 0; i < MAX_CLIENTS && server_running; ++i) {
            if (clients[i].fd < 0)
                continue;
            short events = descriptors[i + 1].revents;
            if (events & (POLLERR | POLLNVAL)) {
                close_client(&clients[i], sc);
                continue;
            }
            if (!(events & POLLIN)) {
                if (events & POLLHUP)
                    close_client(&clients[i], sc);
                continue;
            }
            char chunk[4096];
            ssize_t count = read(clients[i].fd, chunk, sizeof(chunk));
            if (count <= 0) {
                close_client(&clients[i], sc);
                continue;
            }
            size_t needed = clients[i].length + (size_t)count;
            if (needed > MAX_BUFFERED_INPUT) {
                close_client(&clients[i], sc);
                continue;
            }
            if (needed > clients[i].capacity) {
                clients[i].capacity = needed * 2;
                clients[i].input = checked_realloc(clients[i].input, clients[i].capacity);
            }
            memcpy(clients[i].input + clients[i].length, chunk, (size_t)count);
            clients[i].length = needed;
            size_t serial_before = session_change_serial;
            bool valid = process_client(&clients[i], sc);
            if (valid && !clients[i].expected && clients[i].length > MAX_FRAME_HEADER &&
                !memchr(clients[i].input, '\n', clients[i].length))
                valid = false;
            if (!valid) {
                /* Same reasoning as the accept path: a third-party client that
                   frames a request wrongly is disconnected, and without this
                   line its author has a closed socket and no clue why. */
                fprintf(stderr, "kmacs-core: disconnected a client that broke the frame protocol\n");
                close_client(&clients[i], sc);
            }
            if (session_change_serial != serial_before)
                broadcast_pending_version_events(clients, sc);
        }
        /* HUP/read-zero disconnect paths run Scheme hooks outside an EVAL
           serial guard. Flush any roster/view marks they produced. */
        broadcast_pending_version_events(clients, sc);
    }

    for (size_t i = 0; i < MAX_CLIENTS; ++i)
        if (clients[i].fd >= 0)
            close_client(&clients[i], sc);
    session_clients = NULL;
    close(listener);
    unlink(socket_path);
    stop_jobs();
    cleanup();
    s7_free(sc);
    cleanup_capability_map();
    return 0;
}

static void request_shutdown(int signal_number)
{
    (void)signal_number;
    server_running = 0;
}

/* SA_RESETHAND so a second signal takes the default action: if the ordinary
   shutdown is itself wedged, the user's second ^C must still work rather than
   being swallowed by a handler that already ran. */
static void install_shutdown_handlers(void)
{
    struct sigaction action = {0};
    action.sa_handler = request_shutdown;
    action.sa_flags = SA_RESETHAND;
    sigemptyset(&action.sa_mask);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
}

int main(int argc, char **argv)
{
    signal(SIGPIPE, SIG_IGN);
    install_shutdown_handlers();
    install_lifeline();
    if (argc == 4)
        return run_batch(argv[1], argv[2], argv[3]);
    if (argc == 5 && strcmp(argv[1], "--server") == 0)
        return run_server(argv[2], argv[3], argv[4], NULL);
    if (argc == 6 && strcmp(argv[1], "--server") == 0)
        return run_server(argv[2], argv[3], argv[4], argv[5]);
    fprintf(stderr, "usage: %s <image.scm> <initial-text> <expression>\n"
                    "       %s --server <image.scm> <initial-text> <socket-path> [capability-map]\n",
            argv[0], argv[0]);
    return 2;
}
