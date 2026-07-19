#include "scheme.hh"

#include "buffer.hh"
#include "buffer_manager.hh"
#include "buffer_utils.hh"
#include "command_manager.hh"
#include "context.hh"
#include "display_buffer.hh"
#include "event_manager.hh"
#include "exception.hh"
#include "face_registry.hh"
#include "file.hh"
#include "diff.hh"
#include "highlighter.hh"
#include "remote.hh"
#include "option_manager.hh"
#include "parameters_parser.hh"
#include "register_manager.hh"
#include "selection.hh"
#include "string_utils.hh"
#include "utf8.hh"
#include "utils.hh"

#include "s7.h"
#include "tree_sitter/api.h"

#include <fcntl.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <netdb.h>
#include <csignal>
#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <set>

namespace Kakoune
{

String runtime_directory(); // main.cc

// kmacs §7.5: friend-of-Buffer shim — journal replay applies records at the
// raw do_* level, below insert()/erase() coordinate re-normalization, because
// that is the level the records were captured at (see buffer.hh)
struct JournalReplay
{
    static void insert(Buffer& b, BufferCoord pos, StringView content)
    { b.do_insert(pos, content); }
    static void erase(Buffer& b, BufferCoord begin, BufferCoord end)
    { b.do_erase(begin, end); }
};

namespace
{

s7_scheme* g_scheme = nullptr;
Context* g_context = nullptr; // context of the eval in flight

s7_pointer make_str(s7_scheme* sc, StringView sv)
{
    return s7_make_string_with_length(sc, sv.data(), (s7_int)(int)sv.length());
}

s7_pointer kak_error(s7_scheme* sc, StringView what)
{
    return s7_error(sc, s7_make_symbol(sc, "kak-error"),
                    s7_list(sc, 1, make_str(sc, what)));
}

Context& current_context(s7_scheme* sc)
{
    if (not g_context)
        throw runtime_error{"no active context"};
    return *g_context;
}

// C++ exceptions must not unwind through s7's C frames; every primitive
// converts them to s7 errors at the boundary.
#define KAK_PRIMITIVE_BEGIN try {
#define KAK_PRIMITIVE_END } catch (Kakoune::runtime_error& err) { return kak_error(sc, err.what()); }

s7_pointer kak_exec(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-exec", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        CommandManager::instance().execute(s7_string(s7_car(args)), current_context(sc));
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

s7_pointer kak_buffer_name(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        return make_str(sc, current_context(sc).buffer().name());
    KAK_PRIMITIVE_END
}

s7_pointer kak_buffer_text(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        Buffer& buffer = current_context(sc).buffer();
        String text;
        for (LineCount line = 0; line < buffer.line_count(); ++line)
            text += buffer[line];
        return make_str(sc, text);
    KAK_PRIMITIVE_END
}

s7_pointer kak_selections(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        s7_pointer res = s7_nil(sc);
        auto contents = current_context(sc).selections_content();
        for (int i = (int)contents.size() - 1; i >= 0; --i)
            res = s7_cons(sc, make_str(sc, contents[i]), res);
        return res;
    KAK_PRIMITIVE_END
}

// 0-based (anchor-line anchor-col cursor-line cursor-col) per selection
s7_pointer kak_selection_ranges(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        auto& sels = current_context(sc).selections();
        s7_pointer res = s7_nil(sc);
        for (int i = (int)sels.size() - 1; i >= 0; --i)
        {
            auto& sel = sels[i];
            s7_pointer range = s7_list(sc, 4,
                s7_make_integer(sc, (int)sel.anchor().line),
                s7_make_integer(sc, (int)sel.anchor().column),
                s7_make_integer(sc, (int)sel.cursor().line),
                s7_make_integer(sc, (int)sel.cursor().column));
            res = s7_cons(sc, range, res);
        }
        return res;
    KAK_PRIMITIVE_END
}

s7_pointer kak_replace_selections(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        Vector<String> strings;
        for (s7_pointer p = s7_car(args); s7_is_pair(p); p = s7_cdr(p))
        {
            if (not s7_is_string(s7_car(p)))
                return s7_wrong_type_arg_error(sc, "kak-replace-selections", 1, s7_car(p), "a list of strings");
            strings.push_back(String{s7_string(s7_car(p))});
        }
        Context& context = current_context(sc);
        ScopedEdition edition{context};
        context.selections().replace(strings);
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

s7_pointer kak_option(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-option", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        return make_str(sc, current_context(sc).options()[s7_string(s7_car(args))]
                                .get_as_string(Quoting::Raw));
    KAK_PRIMITIVE_END
}

// the edit journal's current-author state (§7.5, journal proper further
// below): authored edits announce their author for the duration of the
// buffer mutations they perform, so WAL records carry attribution. RAII;
// nesting restores the outer author. Default: "interactive".
String& journal_author() { static auto* s = new String{"interactive"}; return *s; }

struct ScopedJournalAuthor
{
    String prev;
    ScopedJournalAuthor(StringView author) : prev{journal_author()}
    { journal_author() = String{author}; }
    ~ScopedJournalAuthor() { journal_author() = prev; }
};

// ---- transactional edits with authorship (DESIGN §4.3, §8.1) --------------
// Kakoune already version-stamps buffers (timestamp() = change count) and
// records structured deltas (changes_since). This layer adds what agents
// need on top: an authored, atomic edit that carries the BASE VERSION it was
// computed against — the core rejects it if the buffer moved on (§8.1, the
// staleness race that hits agents worst) — recorded in a queryable log that
// doubles as the didChange source (§4.3) and the §7.5 journal substrate.

struct TxDelta { bool insert; BufferCoord begin; BufferCoord end; };
struct Transaction
{
    String buffer;
    String author;
    size_t base;      // buffer version the edit was computed against
    size_t result;    // buffer version after applying
    String changeset; // groups the per-buffer parts of one atomic changeset; "" if standalone
    Vector<TxDelta> deltas;
};

// session-level, heap-allocated and never destroyed (the streams() pattern);
// this is the write-ahead log §7.5 journals and §7.4 replays from
std::vector<Transaction>& tx_log()
{
    static auto* v = new std::vector<Transaction>;
    return *v;
}

s7_pointer kak_buffer_version(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        return s7_make_integer(sc, (s7_int)current_context(sc).buffer().timestamp());
    KAK_PRIMITIVE_END
}

struct TxEdit { BufferCoord begin; BufferCoord end; String text; };

// parse ((sl sc el ec text)...) into edits (unclamped, caller-space); throws
// runtime_error on malformed input (converted to an s7 error at the boundary)
Vector<TxEdit> parse_tx_edits(s7_scheme* sc, s7_pointer list)
{
    Vector<TxEdit> edits;
    for (s7_pointer p = list; s7_is_pair(p); p = s7_cdr(p))
    {
        s7_pointer e = s7_car(p);
        if (not (s7_is_pair(e) and s7_list_length(sc, e) == 5))
            throw runtime_error{"each edit is (start-line start-col end-line end-col text)"};
        s7_pointer t = s7_list_ref(sc, e, 4);
        if (not s7_is_string(t))
            throw runtime_error{"edit text must be a string"};
        edits.push_back({
            BufferCoord{(int)s7_integer(s7_list_ref(sc, e, 0)), (int)s7_integer(s7_list_ref(sc, e, 1))},
            BufferCoord{(int)s7_integer(s7_list_ref(sc, e, 2)), (int)s7_integer(s7_list_ref(sc, e, 3))},
            String{s7_string(t)}});
    }
    return edits;
}

size_t& changeset_counter() { static size_t n = 0; return n; }

// clamp + sort edits bottom-up so an earlier edit never shifts a later one
void prepare_tx_edits(Buffer& buffer, Vector<TxEdit>& edits)
{
    for (auto& e : edits) { e.begin = buffer.clamp(e.begin); e.end = buffer.clamp(e.end); }
    std::sort(edits.begin(), edits.end(),
              [](const TxEdit& a, const TxEdit& b) { return b.begin < a.begin; });
}

// record a transaction in the log (after its edits are applied); new version
void log_tx(Buffer& buffer, size_t before, StringView author, StringView changeset)
{
    Vector<TxDelta> deltas;
    for (auto& c : buffer.changes_since(before))
        deltas.push_back({c.type == Buffer::Change::Insert, c.begin, c.end});
    tx_log().push_back({buffer.name(), String{author}, before, buffer.timestamp(),
                        String{changeset}, std::move(deltas)});
}

// apply edits to the context's buffer as one undoable group (through the
// window's edition so the active view updates), log with author, new version
s7_int commit_tx_edits(Context& context, Vector<TxEdit>& edits, StringView author)
{
    Buffer& buffer = context.buffer();
    prepare_tx_edits(buffer, edits);
    size_t before = buffer.timestamp();
    {
        ScopedEdition edition{context};
        ScopedJournalAuthor ja{author}; // WAL records carry the author (§7.5)
        for (auto& e : edits)
            buffer.replace(e.begin, e.end, e.text);
    }
    log_tx(buffer, before, author, "");
    return (s7_int)buffer.timestamp();
}

// (kak-set-buffer-text text author) -> new version. Replace the WHOLE buffer
// content in one authored, undoable, journaled transaction — using the real
// end coordinate (not the clamped range kak-apply-transaction would use, which
// cannot reach past the last char). The whole-buffer write the 3-way merge
// (§9.3) applies, and generally useful.
s7_pointer kak_set_buffer_text(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-set-buffer-text", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-set-buffer-text", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Context& context = current_context(sc);
        Buffer& buffer = context.buffer();
        size_t before = buffer.timestamp();
        {
            ScopedEdition edition{context};
            ScopedJournalAuthor ja{s7_string(s7_cadr(args))};
            buffer.replace(BufferCoord{0,0}, buffer.end_coord(), s7_string(s7_car(args)));
        }
        log_tx(buffer, before, s7_string(s7_cadr(args)), "");
        return s7_make_integer(sc, (s7_int)buffer.timestamp());
    KAK_PRIMITIVE_END
}

// forward-map a coordinate through one recorded change — kakoune's own
// selection-update logic (update_insert / the reference update_erase in
// selection.cc), replicated here since those live in an anonymous namespace
BufferCoord tx_forward_insert(BufferCoord c, BufferCoord begin, BufferCoord end)
{
    if (c < begin) return c;
    if (begin.line == c.line) c.column += end.column - begin.column;
    c.line += end.line - begin.line;
    return c;
}
BufferCoord tx_forward_erase(BufferCoord c, BufferCoord begin, BufferCoord end)
{
    if (c < begin) return c;
    if (c <= end) return begin;
    if (end.line == c.line) c.column -= end.column - begin.column;
    c.line -= end.line - begin.line;
    return c;
}
BufferCoord tx_forward(BufferCoord c, ConstArrayView<Buffer::Change> changes)
{
    for (auto& ch : changes)
        c = ch.type == Buffer::Change::Insert ? tx_forward_insert(c, ch.begin, ch.end)
                                              : tx_forward_erase(c, ch.begin, ch.end);
    return c;
}

// (kak-apply-transaction author base-version edits) -> new version, or a
// structured 'stale error if base-version is an integer and no longer matches
// the buffer (optimistic concurrency; #f base skips the check). edits is a
// list of (start-line start-col end-line end-col text), 0-based, end
// exclusive; applied bottom-up as one undoable group, logged with author.
s7_pointer kak_apply_transaction(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-apply-transaction", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Context& context = current_context(sc);
        s7_pointer base = s7_cadr(args);
        if (s7_is_integer(base) and (size_t)s7_integer(base) != context.buffer().timestamp())
            return kak_error(sc, format("stale: base version {} != current {}",
                                        s7_integer(base), context.buffer().timestamp()));
        Vector<TxEdit> edits = parse_tx_edits(sc, s7_caddr(args));
        return s7_make_integer(sc, commit_tx_edits(context, edits, s7_string(s7_car(args))));
    KAK_PRIMITIVE_END
}

// (kak-rebase-transaction author base-version edits) -> new version, or a
// structured 'conflict error. Where apply rejects a stale edit, rebase
// REPLAYS it: the edit coordinates (computed against base-version) are
// forward-mapped through every intervening change to the current version,
// then applied — automatic recovery from the §8.1 staleness race. If an
// intervening change overlapped an edit's own region (the agent edited text
// that concurrently changed), that edit truly conflicts and the whole
// transaction is rejected rather than silently mis-applied.
s7_pointer kak_rebase_transaction(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-rebase-transaction", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Context& context = current_context(sc);
        Buffer& buffer = context.buffer();
        Vector<TxEdit> edits = parse_tx_edits(sc, s7_caddr(args));
        s7_pointer base = s7_cadr(args);
        if (s7_is_integer(base) and (size_t)s7_integer(base) < buffer.timestamp())
        {
            auto changes = buffer.changes_since((size_t)s7_integer(base));
            auto modified = compute_modified_ranges(buffer, (size_t)s7_integer(base));
            for (auto& e : edits)
            {
                BufferCoord fb = tx_forward(e.begin, changes);
                BufferCoord fe = tx_forward(e.end, changes);
                // conflict signal 1: a non-empty target that forward-maps to a
                // point had its text erased out from under the agent
                bool collapsed = e.begin < e.end and not (fb < fe);
                // conflict signal 2: the (mapped) target overlaps a region that
                // was concurrently changed (e.g. an insert split into it)
                bool overlaps = false;
                for (auto& m : modified)
                    if (fb <= m.max() and m.min() <= fe) { overlaps = true; break; }
                if (collapsed or overlaps)
                    return kak_error(sc, format(
                        "conflict: edit at {}.{} overlaps a concurrent change",
                        (int)e.begin.line, (int)e.begin.column));
                e.begin = fb;
                e.end = fe;
            }
        }
        return s7_make_integer(sc, commit_tx_edits(context, edits, s7_string(s7_car(args))));
    KAK_PRIMITIVE_END
}

// (kak-apply-changeset author entries) -> list of (buffer-name new-version).
// A workspace-scoped atomic edit spanning multiple buffers (DESIGN §9.2, the
// cross-repo-rename payoff): entries is a list of (buffer-name base-version
// edits). ALL base versions are validated first; only if every one matches are
// the edits applied — so a single stale part rejects the whole changeset with
// nothing changed. If any application throws mid-way, the already-applied
// buffers are rolled back (buffer.undo). All parts are logged under one shared
// changeset id. Kakoune's undo is per-buffer, so this composes buffer-level
// undo groups into an all-or-nothing changeset rather than one cross-buffer
// undo unit — the atomicity guarantee agents need for multi-file refactors.
s7_pointer kak_apply_changeset(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-apply-changeset", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        StringView author = s7_string(s7_car(args));
        struct Entry { Buffer* buffer; Vector<TxEdit> edits; };
        Vector<Entry> entries;
        // phase 1: resolve buffers, parse edits, validate every base version
        for (s7_pointer p = s7_cadr(args); s7_is_pair(p); p = s7_cdr(p))
        {
            s7_pointer e = s7_car(p);
            if (not (s7_is_pair(e) and s7_list_length(sc, e) == 3))
                return kak_error(sc, "kak-apply-changeset: each entry is (buffer-name base-version edits)");
            s7_pointer nm = s7_list_ref(sc, e, 0);
            if (not s7_is_string(nm))
                return s7_wrong_type_arg_error(sc, "kak-apply-changeset", 2, nm, "a buffer name string");
            Buffer* buffer = BufferManager::instance().get_buffer_ifp(s7_string(nm));
            if (not buffer)
                return kak_error(sc, format("kak-apply-changeset: buffer not open: {}", s7_string(nm)));
            for (auto& en : entries)
                if (en.buffer == buffer)
                    return kak_error(sc, format("kak-apply-changeset: duplicate buffer: {}", s7_string(nm)));
            s7_pointer base = s7_list_ref(sc, e, 1);
            if (s7_is_integer(base) and (size_t)s7_integer(base) != buffer->timestamp())
                return kak_error(sc, format("stale: {} base version {} != current {}",
                                            s7_string(nm), s7_integer(base), buffer->timestamp()));
            entries.push_back({buffer, parse_tx_edits(sc, s7_list_ref(sc, e, 2))});
        }
        // phase 2: apply all; roll back everything already applied on any throw
        String changeset = format("cs-{}", ++changeset_counter());
        Vector<std::pair<Buffer*, size_t>> applied; // buffer + its pre-edit version
        try
        {
            ScopedJournalAuthor ja{author}; // WAL records carry the author (§7.5)
            for (auto& en : entries)
            {
                size_t before = en.buffer->timestamp();
                prepare_tx_edits(*en.buffer, en.edits);
                for (auto& ed : en.edits)
                    en.buffer->replace(ed.begin, ed.end, ed.text);
                en.buffer->commit_undo_group();
                applied.push_back({en.buffer, before});
            }
        }
        catch (...)
        {
            for (auto it = applied.rbegin(); it != applied.rend(); ++it)
                it->first->undo();
            throw; // KAK_PRIMITIVE_END converts to an s7 error; nothing persisted
        }
        // all applied atomically: log each part under the shared changeset id
        s7_pointer res = s7_nil(sc);
        for (int i = (int)entries.size() - 1; i >= 0; --i)
        {
            log_tx(*entries[i].buffer, applied[i].second, author, changeset);
            res = s7_cons(sc, s7_list(sc, 2, make_str(sc, entries[i].buffer->name()),
                                      s7_make_integer(sc, (s7_int)entries[i].buffer->timestamp())), res);
        }
        return res;
    KAK_PRIMITIVE_END
}

// (kak-transactions since-version) -> the authored log for the current buffer
// with result version > since: (author base result changeset ((type sl sc el
// ec)...)), oldest first. The didChange stream and the authorship/undo trail,
// in one place.
//
// COMPLETE, not just API edits: authored transactions (kak-apply-transaction
// et al.) cover the version spans they created, but a human typing at the
// keyboard also advances the buffer version without touching this log. Rather
// than fire a hook on every keystroke, we DERIVE those edits — any version span
// between since and now not claimed by an authored transaction is unattributed
// input, recovered from the buffer's own native change stream (which retains
// every change) and labelled "interactive". The result is a gapless log where
// no edit is missing whatever its source, and it cannot double-count because
// the interactive spans are exactly the log's complement (DESIGN §4.3 — the
// authored log doubles as the didChange stream).
//
// Note: a file-backed buffer records its initial load as the change at version
// 0->1, so querying from since=0 yields that load as the first "interactive"
// span (from the empty buffer, loading content IS the first change). Agents and
// journals track from a known baseline version, where this does not arise.
s7_pointer kak_transactions(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_integer(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-transactions", 1, s7_car(args), "an integer");
    KAK_PRIMITIVE_BEGIN
        size_t since = (size_t)s7_integer(s7_car(args));
        Buffer& buffer = current_context(sc).buffer();
        StringView name = buffer.name();
        size_t now = buffer.timestamp();

        // authored transactions for this buffer touching (since, now], sorted
        // by base — their [base, result) intervals partition the version line;
        // whatever they leave uncovered is interactive input
        std::vector<const Transaction*> authored;
        for (auto& tx : tx_log())
            if (tx.buffer == name and tx.result > since)
                authored.push_back(&tx);
        std::sort(authored.begin(), authored.end(),
                  [](const Transaction* a, const Transaction* b) { return a->base < b->base; });

        auto interactive_deltas = [&](size_t a, size_t b) {
            Vector<TxDelta> d;
            auto all = buffer.changes_since(a);       // [a, now)
            for (size_t i = 0; i < b - a and i < all.size(); ++i) // truncate to [a, b)
                d.push_back({all[i].type == Buffer::Change::Insert, all[i].begin, all[i].end});
            return d;
        };

        // collect every row (C++ data) before touching s7, oldest first
        struct Row { String author; size_t base, result; String changeset; Vector<TxDelta> deltas; };
        std::vector<Row> rows;
        size_t cursor = since;
        for (auto* tx : authored)
        {
            if (tx->base > cursor)  // an interactive gap precedes this transaction
                rows.push_back({"interactive", cursor, tx->base, "", interactive_deltas(cursor, tx->base)});
            rows.push_back({tx->author, tx->base, tx->result, tx->changeset, tx->deltas});
            cursor = tx->result;
        }
        if (cursor < now)           // trailing interactive input after the last transaction
            rows.push_back({"interactive", cursor, now, "", interactive_deltas(cursor, now)});

        s7_pointer res = s7_nil(sc);
        for (auto it = rows.rbegin(); it != rows.rend(); ++it)
        {
            s7_pointer dl = s7_nil(sc);
            for (auto d = it->deltas.rbegin(); d != it->deltas.rend(); ++d)
                dl = s7_cons(sc, s7_list(sc, 5,
                    make_str(sc, d->insert ? "insert" : "erase"),
                    s7_make_integer(sc, (int)d->begin.line),
                    s7_make_integer(sc, (int)d->begin.column),
                    s7_make_integer(sc, (int)d->end.line),
                    s7_make_integer(sc, (int)d->end.column)), dl);
            res = s7_cons(sc, s7_list(sc, 5,
                make_str(sc, it->author),
                s7_make_integer(sc, (s7_int)it->base),
                s7_make_integer(sc, (s7_int)it->result),
                make_str(sc, it->changeset),
                dl), res);
        }
        return res;
    KAK_PRIMITIVE_END
}

// (kak-author-stats) -> ((author tx-count delta-count last-seq)...), the blame
// summary aggregated across every buffer's authored log (DESIGN §8.4). tx-count
// is how many transactions the author committed, delta-count the total changes
// they touched, and last-seq the 1-based position of their most recent
// transaction in the global log — a clock-free recency signal (higher = more
// recently active). This is the presence layer's activity source: the roster
// reads it to show who is actually editing, backed by the change record rather
// than self-reported status. Interactive edits are not in tx_log (they are
// derived per-buffer on demand), so this reflects authored/API activity —
// exactly the "who is an agent doing work" question the roster asks.
s7_pointer kak_author_stats(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        (void)args;
        struct Stat { size_t tx = 0, deltas = 0, last_seq = 0; };
        std::vector<std::pair<String, Stat>> stats; // insertion-ordered, small N
        auto& log = tx_log();
        for (size_t i = 0; i < log.size(); ++i)
        {
            auto& tx = log[i];
            auto found = std::find_if(stats.begin(), stats.end(),
                                      [&](auto& s) { return s.first == tx.author; });
            if (found == stats.end())
            {
                stats.push_back({tx.author, Stat{}});
                found = stats.end() - 1;
            }
            found->second.tx += 1;
            found->second.deltas += tx.deltas.size();
            found->second.last_seq = i + 1;
        }
        s7_pointer res = s7_nil(sc);
        for (auto it = stats.rbegin(); it != stats.rend(); ++it)
            res = s7_cons(sc, s7_list(sc, 4,
                make_str(sc, it->first),
                s7_make_integer(sc, (s7_int)it->second.tx),
                s7_make_integer(sc, (s7_int)it->second.deltas),
                s7_make_integer(sc, (s7_int)it->second.last_seq)), res);
        return res;
    KAK_PRIMITIVE_END
}

// ---- the edit journal (DESIGN §7.5): crash recovery from the WAL -----------
// The transaction layer made every edit observable; the journal makes every
// edit DURABLE. A hook at the buffer's single mutation choke point
// (g_edit_notify, buffer.{hh,cc}) appends each edit — keystrokes, API
// transactions, undo/redo — to a per-buffer write-ahead file as it happens:
// a full-content snapshot record when a buffer is first seen (the hook fires
// pre-change, so the snapshot is the true base), then one record per
// mutation, flushed per record. reload() rewrites content outside the choke
// point, so it re-baselines with a fresh snapshot. Recovery replays the WAL
// through kakoune's own buffer machinery (a real, unregistered Buffer at the
// raw do_* level the records were captured at), so the reconstructed content
// is byte-identical to the in-memory buffer at the moment of the crash — by
// construction, not by reimplementation. Records carry authorship whenever
// the transaction layer is the writer, so the WAL is the §4.3 authored log,
// persisted.
//
// Durability: records are fflush()ed, not fsync()ed — the journal survives
// an editor crash (kill -9) but not an OS crash or power loss. That is the
// §7.5 target, and per-keystroke fsync is not a hot-path cost worth paying
// (§8.4). v1 scope: file-backed buffers only (scratch/*debug* churn is not
// worth journaling); journals are per-session and truncated on enable.

String buffer_full_text(Buffer& buffer); // defined below (tree-sitter section)

struct JournalFile { FILE* fp; String author; }; // author = last A record written

std::map<std::string, JournalFile>& journal_files() // by buffer name; never destroyed
{
    static auto* m = new std::map<std::string, JournalFile>;
    return *m;
}
String& journal_dir() { static auto* s = new String; return *s; } // "" = off
bool& journal_replaying() { static bool b = false; return b; }

// buffer names are absolute paths; escape them injectively into one filename
String journal_escape(StringView name)
{
    String out;
    for (char c : name)
    {
        if (c == '%') out += "%%";
        else if (c == '/') out += "%_";
        else out += c;
    }
    return out;
}

String journal_path_for(StringView bufname)
{
    return format("{}/{}.wal", journal_dir(), journal_escape(bufname));
}

void journal_write_blob(FILE* fp, char tag, StringView payload)
{
    fprintf(fp, "%c %d\n", tag, (int)payload.length());
    fwrite(payload.data(), 1, (size_t)(int)payload.length(), fp);
    fputc('\n', fp);
}

// the g_edit_notify observer: called before every buffer mutation
void journal_notify(Buffer& buffer, EditNotify ev, BufferCoord begin,
                    BufferCoord end, StringView content)
{
    if (journal_dir().empty() or journal_replaying())
        return;
    if (not (buffer.flags() & Buffer::Flags::File))
        return;
    try
    {
        auto& files = journal_files();
        std::string key{buffer.name().c_str()};
        auto it = files.find(key);
        if (it == files.end())
        {
            FILE* fp = fopen(journal_path_for(buffer.name()).c_str(), "wb");
            if (not fp)
                return; // journaling must never break editing
            it = files.emplace(key, JournalFile{fp, ""}).first;
            journal_write_blob(fp, 'S', buffer_full_text(buffer)); // pre-change base
        }
        FILE* fp = it->second.fp;
        if (journal_author() != it->second.author)
        {
            it->second.author = journal_author();
            journal_write_blob(fp, 'A', it->second.author);
        }
        if (ev == EditNotify::Insert)
        {
            fprintf(fp, "I %d %d %d\n", (int)begin.line, (int)begin.column,
                    (int)content.length());
            fwrite(content.data(), 1, (size_t)(int)content.length(), fp);
            fputc('\n', fp);
        }
        else
            fprintf(fp, "E %d %d %d %d\n", (int)begin.line, (int)begin.column,
                    (int)end.line, (int)end.column);
        fflush(fp);
    }
    catch (...) {} // journaling must never break editing
}

// ---- tracked edit rings (§6.2: didChange falls out of the change stream) --
// The coordinate-only transaction log cannot feed LSP incremental sync —
// insert events need the inserted TEXT. The journal choke point sees every
// edit with content in hand, so a second consumer of the same hook keeps a
// per-buffer ring of content-carrying edit records, aligned 1:1 with the
// buffer's version stamps (each do_insert/do_erase is exactly one change).
// Anything that bypasses the funnel (reload) or misaligns the ring marks a
// GAP; consumers detect it and fall back to a full sync, so the ring can
// never silently produce wrong deltas.

struct EditRec { bool insert; BufferCoord begin; BufferCoord end; String text; };
struct EditTrack { size_t base = 0; bool gap = false; std::vector<EditRec> recs; };

std::map<std::string, EditTrack>& edit_tracks() // by buffer name; never destroyed
{
    static auto* m = new std::map<std::string, EditTrack>;
    return *m;
}

void track_notify(Buffer& buffer, EditNotify ev, BufferCoord begin,
                  BufferCoord end, StringView content)
{
    auto it = edit_tracks().find(std::string{buffer.name().c_str()});
    if (it == edit_tracks().end() or it->second.gap)
        return;
    auto& t = it->second;
    if (t.base + t.recs.size() != buffer.timestamp()) // a change bypassed the funnel
    {
        t.gap = true;
        t.recs.clear();
        return;
    }
    t.recs.push_back({ev == EditNotify::Insert, begin, end, String{content}});
}

// the single installed g_edit_notify handler (session lifetime): fan out to
// the journal (§7.5, gates itself on journal_dir) and the edit rings (§6.2)
void edit_notify(Buffer& buffer, EditNotify ev, BufferCoord begin,
                 BufferCoord end, StringView content)
{
    journal_notify(buffer, ev, begin, end, content);
    track_notify(buffer, ev, begin, end, content);
}

// pending per-agent disk attributions (§9.3): an agent that wrote a file
// tags it, so the NEXT reload attributes the external change to
// "disk/<agent>" instead of anonymous "disk". Consumed once, then cleared.
std::map<std::string, String>& disk_attributions()
{
    static auto* m = new std::map<std::string, String>;
    return *m;
}

// the g_reload_notify observer (§9.3, disk is just another author): reload()
// is the one path where content enters a buffer from OUTSIDE the editor — a
// git checkout, a build step, another process writing the file. Its diff
// lands in the native change stream like any edit, so attributing the span
// is one log entry: author "disk", or "disk/<agent>" when a writer tagged
// it (kak-disk-attribute). Always on (installed at scheme init, not gated on
// journaling) — an agent reading kak-transactions sees external changes
// attributed as such, not blurred into "interactive". Also re-baselines the
// WAL when journaling: reload rewrote lines outside the do_* funnel, so the
// journal needs a fresh snapshot to stay replayable.
void reload_notify(Buffer& buffer, size_t before)
{
    if (journal_replaying()) // recovery replays S records via reload()
        return;
    if (not (buffer.flags() & Buffer::Flags::File))
        return;
    try
    {
        std::string key{buffer.name().c_str()};
        String author = "disk";
        auto attr = disk_attributions().find(key);
        if (attr != disk_attributions().end())
        {
            author = format("disk/{}", attr->second); // a known writer
            disk_attributions().erase(attr);          // consumed once
        }
        if (buffer.timestamp() > before) // a forced reload may change nothing
            log_tx(buffer, before, author, "");
        auto tracked = edit_tracks().find(std::string{buffer.name().c_str()});
        if (tracked != edit_tracks().end()) // content bypassed the ring: gap
        {
            tracked->second.gap = true;
            tracked->second.recs.clear();
        }
        if (not journal_dir().empty())
        {
            auto it = journal_files().find(std::string{buffer.name().c_str()});
            if (it != journal_files().end()) // journaled: re-baseline
            {
                journal_write_blob(it->second.fp, 'S', buffer_full_text(buffer));
                fflush(it->second.fp);
            }
        }
    }
    catch (...) {} // observation must never break the reload
}

// (kak-disk-attribute path author) -> #t. Tag the next external reload of a
// file so its change is attributed to "disk/<author>" (§9.3): an agent that
// writes a file names itself, and when the editor reloads that file the
// transaction log shows WHICH agent's disk write it was, not just "disk".
// One-shot; if no reload follows, the tag simply expires unused.
s7_pointer kak_disk_attribute(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-disk-attribute", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-disk-attribute", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        disk_attributions()[std::string{s7_string(s7_car(args))}] = String{s7_string(s7_cadr(args))};
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

// (kak-track-edits) -> the current buffer version. Starts (or restarts) the
// content-carrying edit ring for the current buffer; pair with
// kak-edits-since to consume the deltas an incremental didChange needs.
s7_pointer kak_track_edits(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        Buffer& buffer = current_context(sc).buffer();
        auto& t = edit_tracks()[std::string{buffer.name().c_str()}];
        t.base = buffer.timestamp();
        t.gap = false;
        t.recs.clear();
        return s7_make_integer(sc, (s7_int)t.base);
    KAK_PRIMITIVE_END
}

// (kak-edits-since version) -> oldest-first list of content-carrying edits
// for the current buffer — ("insert" line col text) / ("erase" sl sc el ec),
// each in the coordinates of the buffer state it applied to (exactly LSP's
// incremental contentChanges semantics) — or the symbol 'gap when the ring
// cannot vouch for continuity (untracked, reload, misalignment): the caller
// must then fall back to a full sync. Wrong deltas are impossible; at worst
// the answer is "resync".
s7_pointer kak_edits_since(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_integer(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-edits-since", 1, s7_car(args), "an integer");
    KAK_PRIMITIVE_BEGIN
        Buffer& buffer = current_context(sc).buffer();
        auto it = edit_tracks().find(std::string{buffer.name().c_str()});
        size_t since = (size_t)s7_integer(s7_car(args));
        if (it == edit_tracks().end() or it->second.gap or since < it->second.base
            or it->second.base + it->second.recs.size() != buffer.timestamp())
            return s7_make_symbol(sc, "gap");
        auto& t = it->second;
        s7_pointer res = s7_nil(sc);
        for (size_t i = t.recs.size(); i > since - t.base; --i)
        {
            auto& r = t.recs[i - 1];
            s7_pointer item = r.insert
                ? s7_list(sc, 4, make_str(sc, "insert"),
                          s7_make_integer(sc, (int)r.begin.line),
                          s7_make_integer(sc, (int)r.begin.column),
                          make_str(sc, r.text))
                : s7_list(sc, 5, make_str(sc, "erase"),
                          s7_make_integer(sc, (int)r.begin.line),
                          s7_make_integer(sc, (int)r.begin.column),
                          s7_make_integer(sc, (int)r.end.line),
                          s7_make_integer(sc, (int)r.end.column));
            res = s7_cons(sc, item, res);
        }
        return res;
    KAK_PRIMITIVE_END
}

// (kak-journal-enable [dir]) -> the journal directory. Installs the edit
// observer; every file-backed buffer is journaled lazily from its next edit.
s7_pointer kak_journal_enable(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        String dir;
        if (s7_is_pair(args) and s7_is_string(s7_car(args)))
            dir = s7_string(s7_car(args));
        else
            dir = format("{}/{}.journal", session_directory(),
                         Server::instance().session());
        if (not file_exists(dir))
            make_directory(dir, 0700);
        journal_dir() = dir; // the session-lifetime edit_notify hook gates on this
        return make_str(sc, dir);
    KAK_PRIMITIVE_END
}

// (kak-journal-disable) -> #t; closes every WAL and stops observing
s7_pointer kak_journal_disable(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        journal_dir() = "";
        for (auto& [name, jf] : journal_files())
            fclose(jf.fp);
        journal_files().clear();
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

// (kak-journal-path buffer-name) -> where that buffer's WAL lives
s7_pointer kak_journal_path(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-journal-path", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        if (journal_dir().empty())
            return kak_error(sc, "kak-journal-path: journal not enabled");
        return make_str(sc, journal_path_for(s7_string(s7_car(args))));
    KAK_PRIMITIVE_END
}

// split '\n'-terminated in-memory buffer text back into buffer lines
BufferLines journal_lines(StringView content)
{
    BufferLines lines;
    const char* pos = content.begin();
    while (pos < content.end())
    {
        const char* eol = std::find(pos, content.end(), '\n');
        lines.push_back(StringData::create({StringView{pos, eol}, "\n"}));
        pos = eol + 1;
    }
    if (lines.empty())
        lines.push_back(StringData::create({"\n"}));
    return lines;
}

// cursor over the WAL byte stream; every malformation is a structured error
struct JournalCursor
{
    const char* p;
    const char* end;
    char tag()
    {
        if (p >= end) return 0;
        char t = *p++;
        if (p < end and *p == ' ') ++p;
        return t;
    }
    long num()
    {
        long v = 0; bool any = false;
        while (p < end and *p >= '0' and *p <= '9') { v = v * 10 + (*p - '0'); ++p; any = true; }
        if (not any) throw runtime_error("journal corrupt: expected a number");
        if (p < end and (*p == ' ' or *p == '\n')) ++p;
        return v;
    }
    StringView bytes(long n)
    {
        if (end - p < n + 1) throw runtime_error("journal corrupt: truncated payload");
        StringView s{p, p + n};
        p += n;
        if (*p != '\n') throw runtime_error("journal corrupt: bad payload terminator");
        ++p;
        return s;
    }
};

// (kak-journal-recover wal-path) -> the recovered buffer content, replayed
// from the WAL through kakoune's own buffer machinery. Works from any
// session — recovery does not need the crashed server.
s7_pointer kak_journal_recover(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-journal-recover", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        String data = read_file(s7_string(s7_car(args)));
        JournalCursor c{data.begin(), data.end()};
        if (c.tag() != 'S')
            throw runtime_error("journal corrupt: no snapshot header");
        journal_replaying() = true;
        auto guard = OnScopeEnd([] { journal_replaying() = false; });
        Buffer replay{"*journal-recover*", Buffer::Flags::NoUndo,
                      journal_lines(c.bytes(c.num()))};
        for (char t = c.tag(); t != 0; t = c.tag())
        {
            switch (t)
            {
            case 'S': // re-baseline (a reload happened)
                replay.reload(journal_lines(c.bytes(c.num())), ByteOrderMark::None,
                              EolFormat::Lf, {InvalidTime, {}, {}});
                break;
            case 'A': // attribution record; content-neutral
                c.bytes(c.num());
                break;
            case 'I':
            {
                long line = c.num(), col = c.num(), n = c.num();
                BufferCoord pos{(int)line, (int)col};
                if (not replay.is_valid(pos))
                    throw runtime_error("journal corrupt: invalid insert coord");
                JournalReplay::insert(replay, pos, c.bytes(n));
                break;
            }
            case 'E':
            {
                long bl = c.num(), bc = c.num(), el = c.num(), ec = c.num();
                BufferCoord b{(int)bl, (int)bc}, e{(int)el, (int)ec};
                if (not replay.is_valid(b) or not replay.is_valid(e))
                    throw runtime_error("journal corrupt: invalid erase range");
                JournalReplay::erase(replay, b, e);
                break;
            }
            default:
                throw runtime_error("journal corrupt: unknown record type");
            }
        }
        return make_str(sc, buffer_full_text(replay));
    KAK_PRIMITIVE_END
}

// ---- 3-way merge support (DESIGN §9.3: reload-as-rebase) -------------------
// The diff MECHANISM in core (kakoune's tested Myers diff), the merge POLICY
// in scheme (§8.4). kak-line-diff runs the line diff and returns the op
// stream; scm/merge.scm builds diff3 on it. kak-read-file reads disk content
// so the merge can compute base->disk without going through a reload.

Vector<String> split_into_lines(StringView s)
{
    Vector<String> out;
    const char* start = s.begin();
    for (const char* p = s.begin(); p != s.end(); ++p)
        if (*p == '\n') { out.push_back(String{start, p}); start = p + 1; }
    if (start != s.end()) out.push_back(String{start, s.end()}); // last, no \n
    return out;
}

// (kak-line-diff a b) -> ((op . len)...) with op one of keep/add/remove,
// walking a's lines to b's (Keep advances both, Remove drops an a-line, Add
// inserts a b-line). Line granularity: the natural unit for file merges.
s7_pointer kak_line_diff(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-line-diff", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-line-diff", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Vector<String> a = split_into_lines(s7_string(s7_car(args)));
        Vector<String> b = split_into_lines(s7_string(s7_cadr(args)));
        std::vector<std::pair<int,int>> ops; // (op, len): 0 keep, 1 add, 2 remove
        for_each_diff(a.begin(), (int)a.size(), b.begin(), (int)b.size(),
            [&](DiffOp op, int len) {
                ops.push_back({op == DiffOp::Keep ? 0 : op == DiffOp::Add ? 1 : 2, len});
            });
        s7_pointer res = s7_nil(sc);
        for (auto it = ops.rbegin(); it != ops.rend(); ++it)
            res = s7_cons(sc, s7_cons(sc,
                s7_make_symbol(sc, it->first == 0 ? "keep" : it->first == 1 ? "add" : "remove"),
                s7_make_integer(sc, it->second)), res);
        return res;
    KAK_PRIMITIVE_END
}

// UTF-8 byte columns <-> UTF-16 code-unit columns, per line (§6: LSP defaults
// to utf-16 positions; a legacy server that refuses our negotiated utf-8
// needs conversion, and only on non-ASCII lines). A 4-byte UTF-8 sequence
// (codepoint >= U+10000) is one surrogate PAIR = 2 utf-16 units; 1-3 byte
// sequences are 1 unit each. Per-byte work, so it lives in core.
int utf8_seq_len(unsigned char c)
{
    return c < 0x80 ? 1 : (c >> 5) == 0x6 ? 2 : (c >> 4) == 0xE ? 3
         : (c >> 3) == 0x1E ? 4 : 1; // lone continuation/invalid: treat as 1
}

// (kak-utf16-column line byte-col) -> the utf-16 column for a byte column
s7_pointer kak_utf16_column(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-utf16-column", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        const char* p = s7_string(s7_car(args));
        int len = (int)s7_string_length(s7_car(args));
        int bc = (int)s7_integer(s7_cadr(args));
        if (bc > len) bc = len;
        int units = 0;
        for (int i = 0; i < bc; )
        {
            int n = utf8_seq_len((unsigned char)p[i]);
            if (i + n > bc) break; // byte col inside a sequence: stop
            units += (n == 4) ? 2 : 1;
            i += n;
        }
        return s7_make_integer(sc, units);
    KAK_PRIMITIVE_END
}

// (kak-byte-column line utf16-col) -> the byte column for a utf-16 column
s7_pointer kak_byte_column(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-byte-column", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        const char* p = s7_string(s7_car(args));
        int len = (int)s7_string_length(s7_car(args));
        int target = (int)s7_integer(s7_cadr(args));
        int units = 0, i = 0;
        while (i < len and units < target)
        {
            int n = utf8_seq_len((unsigned char)p[i]);
            int u = (n == 4) ? 2 : 1;
            if (units + u > target) break; // target inside a surrogate pair
            units += u;
            i += n;
        }
        return s7_make_integer(sc, i);
    KAK_PRIMITIVE_END
}

// (kak-read-file path) -> the file's content as a string
s7_pointer kak_read_file(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-read-file", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        return make_str(sc, read_file(s7_string(s7_car(args))));
    KAK_PRIMITIVE_END
}

// ---- the LSP transport (DESIGN §6, §8.5): JSON-RPC over the event loop ----
// Language intelligence begins here. Per §6.2 the split is strict: CORE owns
// the transport — spawn the server as a persistent coprocess (§8.5 fix 1),
// frame and parse JSON-RPC (per-byte work, §8.4) — while the PROTOCOL lives
// in the extension language (scm/lsp.scm decides what to send and how to
// react). Messages arrive on kakoune's own event loop (§8.3: the hot path
// never awaits the wire; replies dispatch into scheme like stream events).
//
// JSON maps to s7 directly — one conversion, no intermediate tree:
//   object <-> alist of ("key" . value)     array <-> vector
//   null   <-> 'null                        true/false <-> #t/#f
//   number <-> integer or real              string <-> string
// (kakoune's own json.cc lacks null/floats, which real LSP traffic uses, so
// the converter lives here rather than patching the upstream parser.)

struct JsonCursor
{
    const char* p;
    const char* end;
    void ws() { while (p < end and (*p == ' ' or *p == '\t' or *p == '\n' or *p == '\r')) ++p; }
    [[noreturn]] void fail(const char* what) const
    { throw runtime_error(format("json: {}", what)); }
    char peek() const { if (p >= end) fail("truncated"); return *p; }
    void expect(char c) { if (peek() != c) fail("unexpected character"); ++p; }
    bool lit(const char* s)
    {
        size_t n = ::strlen(s);
        if ((size_t)(end - p) >= n and memcmp(p, s, n) == 0) { p += n; return true; }
        return false;
    }
    unsigned hex4()
    {
        if (end - p < 4) fail("truncated \\u escape");
        unsigned v = 0;
        for (int i = 0; i < 4; ++i)
        {
            char h = *p++;
            v <<= 4;
            if (h >= '0' and h <= '9') v += h - '0';
            else if (h >= 'a' and h <= 'f') v += h - 'a' + 10;
            else if (h >= 'A' and h <= 'F') v += h - 'A' + 10;
            else fail("bad \\u escape");
        }
        return v;
    }
};

// NOTE: callers must run this with s7 GC disabled — nested structures are
// built through many allocations and intermediate nodes are not yet rooted
s7_pointer json_to_s7(s7_scheme* sc, JsonCursor& c)
{
    c.ws();
    char ch = c.peek();
    if (ch == '{')
    {
        ++c.p;
        c.ws();
        if (c.peek() == '}') { ++c.p; return s7_nil(sc); }
        s7_pointer obj = s7_nil(sc); // built reversed
        while (true)
        {
            c.ws();
            if (c.peek() != '"') c.fail("object key must be a string");
            s7_pointer key = json_to_s7(sc, c);
            c.ws();
            c.expect(':');
            s7_pointer val = json_to_s7(sc, c);
            obj = s7_cons(sc, s7_cons(sc, key, val), obj);
            c.ws();
            if (c.peek() == ',') { ++c.p; continue; }
            c.expect('}');
            break;
        }
        return s7_reverse(sc, obj);
    }
    if (ch == '[')
    {
        ++c.p;
        c.ws();
        if (c.peek() == ']') { ++c.p; return s7_make_vector(sc, 0); }
        std::vector<s7_pointer> items;
        while (true)
        {
            items.push_back(json_to_s7(sc, c));
            c.ws();
            if (c.peek() == ',') { ++c.p; continue; }
            c.expect(']');
            break;
        }
        s7_pointer vec = s7_make_vector(sc, (s7_int)items.size());
        for (size_t i = 0; i < items.size(); ++i)
            s7_vector_set(sc, vec, (s7_int)i, items[i]);
        return vec;
    }
    if (ch == '"')
    {
        ++c.p;
        String out;
        while (true)
        {
            if (c.p >= c.end) c.fail("unterminated string");
            char x = *c.p++;
            if (x == '"') break;
            if (x != '\\') { out += x; continue; }
            if (c.p >= c.end) c.fail("truncated escape");
            char e = *c.p++;
            switch (e)
            {
            case '"': out += '"'; break;
            case '\\': out += '\\'; break;
            case '/': out += '/'; break;
            case 'n': out += '\n'; break;
            case 't': out += '\t'; break;
            case 'r': out += '\r'; break;
            case 'b': out += '\b'; break;
            case 'f': out += '\f'; break;
            case 'u':
            {
                unsigned cp = c.hex4();
                if (cp >= 0xD800 and cp <= 0xDBFF and c.end - c.p >= 6
                    and c.p[0] == '\\' and c.p[1] == 'u')
                {
                    JsonCursor probe{c.p + 2, c.end};
                    unsigned lo = probe.hex4();
                    if (lo >= 0xDC00 and lo <= 0xDFFF)
                    {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                        c.p = probe.p;
                    }
                }
                utf8::dump(std::back_inserter(out), (Codepoint)cp);
                break;
            }
            default: c.fail("unknown escape");
            }
        }
        return make_str(sc, out);
    }
    if (c.lit("true")) return s7_t(sc);
    if (c.lit("false")) return s7_f(sc);
    if (c.lit("null")) return s7_make_symbol(sc, "null");
    const char* start = c.p;
    if (ch == '-') ++c.p;
    while (c.p < c.end and *c.p >= '0' and *c.p <= '9') ++c.p;
    bool real = false;
    if (c.p < c.end and *c.p == '.')
    {
        real = true;
        ++c.p;
        while (c.p < c.end and *c.p >= '0' and *c.p <= '9') ++c.p;
    }
    if (c.p < c.end and (*c.p == 'e' or *c.p == 'E'))
    {
        real = true;
        ++c.p;
        if (c.p < c.end and (*c.p == '+' or *c.p == '-')) ++c.p;
        while (c.p < c.end and *c.p >= '0' and *c.p <= '9') ++c.p;
    }
    if (c.p == start or (ch == '-' and c.p == start + 1))
        c.fail("expected a value");
    String num{start, c.p};
    if (real)
        return s7_make_real(sc, strtod(num.c_str(), nullptr));
    return s7_make_integer(sc, strtoll(num.c_str(), nullptr, 10));
}

void s7_to_json(s7_scheme* sc, s7_pointer v, String& out)
{
    if (s7_is_string(v))
    {
        out += '"';
        StringView sv{s7_string(v), s7_string(v) + s7_string_length(v)};
        for (char x : sv)
        {
            if (x == '"') out += "\\\"";
            else if (x == '\\') out += "\\\\";
            else if (x == '\n') out += "\\n";
            else if (x == '\t') out += "\\t";
            else if (x == '\r') out += "\\r";
            else if ((unsigned char)x < 0x20)
            {
                char buf[8];
                snprintf(buf, sizeof buf, "\\u%04x", (unsigned char)x);
                out += buf;
            }
            else out += x;
        }
        out += '"';
    }
    else if (s7_is_boolean(v))
        out += s7_boolean(sc, v) ? "true" : "false";
    else if (s7_is_integer(v))
        out += std::to_string((long long)s7_integer(v)).c_str();
    else if (s7_is_real(v))
    {
        char buf[32];
        snprintf(buf, sizeof buf, "%.17g", s7_real(v));
        out += buf;
    }
    else if (s7_is_symbol(v) and StringView{s7_symbol_name(v)} == "null")
        out += "null";
    else if (s7_is_null(sc, v))
        out += "{}"; // empty alist: the empty object
    else if (s7_is_pair(v)) // alist -> object
    {
        out += '{';
        bool first = true;
        for (s7_pointer q = v; s7_is_pair(q); q = s7_cdr(q))
        {
            s7_pointer entry = s7_car(q);
            if (not s7_is_pair(entry) or not s7_is_string(s7_car(entry)))
                throw runtime_error("json: objects are alists of (\"key\" . value)");
            if (not first) out += ',';
            first = false;
            s7_to_json(sc, s7_car(entry), out);
            out += ':';
            s7_to_json(sc, s7_cdr(entry), out);
        }
        out += '}';
    }
    else if (s7_is_vector(v)) // vector -> array
    {
        out += '[';
        s7_int len = s7_vector_length(v);
        for (s7_int i = 0; i < len; ++i)
        {
            if (i > 0) out += ',';
            s7_to_json(sc, s7_vector_ref(sc, v, i), out);
        }
        out += ']';
    }
    else
        throw runtime_error("json: unserializable value (use alist/vector/string/number/boolean/'null)");
}

struct LspConn
{
    pid_t pid = -1;
    int to_child = -1;   // requests are written here (the server's stdin)
    int from_child = -1; // the watcher fd (the server's stdout)
    std::string inbuf;
    std::unique_ptr<FDWatcher> watcher;
    bool dead = false;
};

std::map<int, LspConn>& lsp_conns() // keyed by from_child fd; never destroyed
{
    static auto* m = new std::map<int, LspConn>;
    return *m;
}

void lsp_write_all(int fd, StringView data)
{
    const char* p = data.data();
    size_t left = (size_t)(int)data.length();
    while (left > 0)
    {
        ssize_t n = ::write(fd, p, left);
        if (n < 0)
        {
            if (errno == EINTR)
                continue;
            throw runtime_error(format("lsp: write failed: {}", strerror(errno)));
        }
        p += n;
        left -= (size_t)n;
    }
}

// parse one framed body and hand it to scheme (kmacs--lsp-dispatch), in an
// empty context like stream events; errors are logged, never thrown — there
// is no caller on the event loop to catch them
void lsp_dispatch_message(int fd, const std::string& body)
{
    Context empty_context{Context::EmptyContextFlag{}};
    Context* prev = g_context;
    g_context = &empty_context;
    auto restore = on_scope_end([prev] { g_context = prev; });
    try
    {
        s7_gc_on(g_scheme, false); // json_to_s7 builds unrooted intermediates
        JsonCursor c{body.data(), body.data() + body.size()};
        s7_pointer msg = json_to_s7(g_scheme, c);
        s7_int loc = s7_gc_protect(g_scheme, msg);
        s7_gc_on(g_scheme, true);
        auto unprotect = on_scope_end([loc] { s7_gc_unprotect_at(g_scheme, loc); });
        s7_pointer res = s7_call(g_scheme, s7_name_to_value(g_scheme, "kmacs--lsp-dispatch"),
                                 s7_list(g_scheme, 2, s7_make_integer(g_scheme, fd), msg));
        if (s7_is_string(res) and s7_string(res)[0] != '\0')
            write_to_debug_buffer(format("s7 lsp: {}", s7_string(res)));
    }
    catch (std::exception& e)
    {
        s7_gc_on(g_scheme, true);
        write_to_debug_buffer(format("s7 lsp: bad message: {}", e.what()));
    }
}

// drain complete Content-Length frames from the connection's buffer; the
// connection is re-looked-up after every dispatch because a handler may
// legally kill the connection mid-drain
void lsp_pump(int fd)
{
    while (true)
    {
        auto it = lsp_conns().find(fd);
        if (it == lsp_conns().end() or it->second.dead)
            return;
        std::string& buf = it->second.inbuf;
        size_t hdr_end = buf.find("\r\n\r\n");
        if (hdr_end == std::string::npos)
            return;
        size_t cl = buf.find("Content-Length:");
        if (cl == std::string::npos or cl > hdr_end)
        {
            write_to_debug_buffer("s7 lsp: frame without Content-Length; dropping buffer");
            buf.clear();
            return;
        }
        long len = strtol(buf.c_str() + cl + 15, nullptr, 10);
        size_t body_start = hdr_end + 4;
        if (len < 0 or buf.size() < body_start + (size_t)len)
            return; // incomplete: wait for more bytes
        std::string body = buf.substr(body_start, (size_t)len);
        buf.erase(0, body_start + (size_t)len);
        lsp_dispatch_message(fd, body);
    }
}

void lsp_teardown(LspConn& conn) // close + reap; idempotent
{
    if (conn.dead)
        return;
    conn.dead = true;
    conn.watcher->disable();
    if (conn.to_child >= 0) { ::close(conn.to_child); conn.to_child = -1; }
    if (conn.from_child >= 0) { ::close(conn.from_child); conn.from_child = -1; }
    if (conn.pid > 0)
    {
        if (waitpid(conn.pid, nullptr, WNOHANG) == 0)
        {
            kill(conn.pid, SIGTERM);
            if (waitpid(conn.pid, nullptr, WNOHANG) == 0)
            {
                kill(conn.pid, SIGKILL);
                waitpid(conn.pid, nullptr, 0); // KILL guarantees prompt exit
            }
        }
        conn.pid = -1;
    }
}

// (kak-lsp-spawn command) -> connection id. Spawns the server as a
// persistent coprocess with piped stdin/stdout (stderr -> /dev/null);
// replies arrive on the editor's event loop as framed JSON-RPC messages
// dispatched to the handler registered with kak-lsp-on-message.
s7_pointer kak_lsp_spawn(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-lsp-spawn", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        for (auto it = lsp_conns().begin(); it != lsp_conns().end();) // reap outside dispatch
            it = it->second.dead ? lsp_conns().erase(it) : std::next(it);
        int to_child[2], from_child[2];
        if (pipe(to_child) != 0)
            return kak_error(sc, "kak-lsp-spawn: pipe failed");
        if (pipe(from_child) != 0)
        {
            ::close(to_child[0]); ::close(to_child[1]);
            return kak_error(sc, "kak-lsp-spawn: pipe failed");
        }
        pid_t pid = fork();
        if (pid < 0)
        {
            ::close(to_child[0]); ::close(to_child[1]);
            ::close(from_child[0]); ::close(from_child[1]);
            return kak_error(sc, "kak-lsp-spawn: fork failed");
        }
        if (pid == 0)
        {
            dup2(to_child[0], 0);
            dup2(from_child[1], 1);
            int devnull = open("/dev/null", O_WRONLY);
            if (devnull >= 0)
                dup2(devnull, 2);
            ::close(to_child[0]); ::close(to_child[1]);
            ::close(from_child[0]); ::close(from_child[1]);
            execl("/bin/sh", "sh", "-c", s7_string(s7_car(args)), (char*)nullptr);
            _exit(127);
        }
        ::close(to_child[0]);
        ::close(from_child[1]);
        int fd = from_child[0];
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        auto& conn = lsp_conns()[fd];
        conn.pid = pid;
        conn.to_child = to_child[1];
        conn.from_child = fd;
        conn.watcher = std::make_unique<FDWatcher>(fd, FdEvents::Read, EventMode::Normal,
            [fd](FDWatcher& watcher, FdEvents, EventMode)
            {
                char buf[16384];
                ssize_t n = read(fd, buf, sizeof buf);
                if (n > 0)
                {
                    auto it = lsp_conns().find(fd);
                    if (it != lsp_conns().end())
                    {
                        it->second.inbuf.append(buf, (size_t)n);
                        lsp_pump(fd);
                    }
                }
                else if (n == 0) // server exited
                {
                    auto it = lsp_conns().find(fd);
                    if (it != lsp_conns().end())
                        lsp_teardown(it->second);
                    Context empty_context{Context::EmptyContextFlag{}};
                    Context* prev = g_context;
                    g_context = &empty_context;
                    auto restore = on_scope_end([prev] { g_context = prev; });
                    s7_pointer res = s7_call(g_scheme,
                        s7_name_to_value(g_scheme, "kmacs--lsp-closed"),
                        s7_list(g_scheme, 1, s7_make_integer(g_scheme, fd)));
                    if (s7_is_string(res) and s7_string(res)[0] != '\0')
                        write_to_debug_buffer(format("s7 lsp: {}", s7_string(res)));
                }
            });
        return s7_make_integer(sc, fd);
    KAK_PRIMITIVE_END
}

// (kak-lsp-send id message) -> #t. message is the s7 shape of a JSON-RPC
// payload (alist object); it is framed with Content-Length and written to
// the server's stdin.
s7_pointer kak_lsp_send(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_integer(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-lsp-send", 1, s7_car(args), "an integer");
    KAK_PRIMITIVE_BEGIN
        auto it = lsp_conns().find((int)s7_integer(s7_car(args)));
        if (it == lsp_conns().end() or it->second.dead)
            return kak_error(sc, "kak-lsp-send: no such connection");
        String body;
        s7_to_json(sc, s7_cadr(args), body);
        String frame = format("Content-Length: {}\r\n\r\n{}", (int)body.length(), body);
        lsp_write_all(it->second.to_child, frame);
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

// (kak-lsp-kill id) -> #t. Transport teardown (the polite protocol goodbye —
// shutdown/exit — is the extension's job before calling this).
s7_pointer kak_lsp_kill(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_integer(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-lsp-kill", 1, s7_car(args), "an integer");
    KAK_PRIMITIVE_BEGIN
        auto it = lsp_conns().find((int)s7_integer(s7_car(args)));
        if (it == lsp_conns().end())
            return s7_f(sc);
        lsp_teardown(it->second);
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

String call_scheme_str(s7_scheme* sc, const char* fn, s7_pointer arglist, Context& context);

s7_pointer kak_register_get(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-register", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        auto values = RegisterManager::instance()[StringView{s7_string(s7_car(args))}]
                          .get(current_context(sc));
        s7_pointer res = s7_nil(sc);
        for (int i = (int)values.size() - 1; i >= 0; --i)
            res = s7_cons(sc, make_str(sc, values[i]), res);
        return res;
    KAK_PRIMITIVE_END
}

s7_pointer kak_register_set(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-set-register", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Vector<String> values;
        for (s7_pointer p = s7_cadr(args); s7_is_pair(p); p = s7_cdr(p))
        {
            if (not s7_is_string(s7_car(p)))
                return s7_wrong_type_arg_error(sc, "kak-set-register", 2, s7_car(p), "a list of strings");
            values.push_back(String{s7_string(s7_car(p))});
        }
        RegisterManager::instance()[StringView{s7_string(s7_car(args))}]
            .set(current_context(sc), values);
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

// ---- session registry (DESIGN §9.6) --------------------------------------
// Each session can advertise workspace identity/metadata in a small file
// beside its socket; discovery lists live sockets with their info.

s7_pointer kak_session_name(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        return make_str(sc, Server::instance().session());
    KAK_PRIMITIVE_END
}

s7_pointer kak_current_client(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        Context& c = current_context(sc);
        return make_str(sc, c.has_client() ? c.name() : StringView{""});
    KAK_PRIMITIVE_END
}

s7_pointer kmacs_session_file(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kmacs--session-file", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        return make_str(sc, format("{}/{}.kmacs", session_directory(), s7_string(s7_car(args))));
    KAK_PRIMITIVE_END
}

s7_pointer kak_workspace_sessions(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        s7_pointer res = s7_nil(sc);
        for (auto& name : list_files(session_directory()))
        {
            if (name.empty() or name.back() == '/')
                continue; // directory (e.g. shared-regs), not a session socket
            if (name.length() > 6 and StringView{name}.substr(name.length() - 6) == ".kmacs")
                continue; // registry file, not a socket
            String info_path = format("{}/{}.kmacs", session_directory(), name);
            s7_pointer info = s7_f(sc);
            if (regular_file_exists(info_path))
                info = make_str(sc, read_file(info_path));
            res = s7_cons(sc, s7_list(sc, 2, make_str(sc, name), info), res);
        }
        return res;
    KAK_PRIMITIVE_END
}

// (kak-workspace-reap) -> count of stale registry files removed (§9.6). A
// `.kmacs` file whose session socket is gone belongs to a dead session; the
// listing already hides these (it iterates live sockets), so this is disk
// hygiene, run opportunistically at announce time. Conservative by design:
// only a MISSING socket condemns a registry file — a stale socket left by a
// crash is kakoune's own concern, not ours, so we never reap on its account.
s7_pointer kak_workspace_reap(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        std::set<std::string> sockets;
        for (auto& name : list_files(session_directory()))
        {
            if (name.empty() or name.back() == '/')
                continue;
            if (name.length() > 6 and StringView{name}.substr(name.length() - 6) == ".kmacs")
                continue;
            sockets.insert(std::string{name.c_str()});
        }
        int reaped = 0;
        for (auto& name : list_files(session_directory()))
        {
            if (name.length() <= 6 or StringView{name}.substr(name.length() - 6) != ".kmacs")
                continue;
            std::string base{name.c_str()};
            base.resize(base.size() - 6); // strip ".kmacs"
            if (sockets.find(base) == sockets.end())
            {
                String path = format("{}/{}", session_directory(), name);
                if (::unlink(path.c_str()) == 0)
                    ++reaped;
            }
        }
        return s7_make_integer(sc, reaped);
    KAK_PRIMITIVE_END
}

// general filesystem primitives: features like the shared register bank
// are stock extensions composed from these, never core (DESIGN §5)
s7_pointer kak_session_dir(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        return make_str(sc, session_directory());
    KAK_PRIMITIVE_END
}

s7_pointer kak_mkdir(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-mkdir", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        make_directory(s7_string(s7_car(args)), 0700);
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

s7_pointer kak_file_exists(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-file-exists", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        return s7_make_boolean(sc, file_exists(s7_string(s7_car(args))));
    KAK_PRIMITIVE_END
}

// synchronous shell capture: run cmd, return stdout as a string. Blocking
// is acceptable here — this is the user-action band (git status, format),
// never the hot path (§8.3, which uses kak-stream-lines instead).
s7_pointer kak_capture(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-capture", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        FILE* p = popen(s7_string(s7_car(args)), "r");
        if (not p)
            return kak_error(sc, "kak-capture: popen failed");
        String out;
        char buf[4096];
        size_t n;
        while ((n = fread(buf, 1, sizeof buf, p)) > 0)
            out += StringView{buf, (ByteCount)(int)n};
        pclose(p);
        return make_str(sc, out);
    KAK_PRIMITIVE_END
}

// ---- tree-sitter: structural syntax as an in-process library service -----
// DESIGN §7.1/§8.2: tree-sitter is a pure-C library with no loop of its own,
// so it lives in-process and is called synchronously (unlike LSP/DAP, which
// are out-of-process protocol services). v1 does a full reparse on demand;
// incremental ts_tree_edit arrives with the §4.3 transaction/delta layer,
// which will feed didChange-style edits here. The payoff is Kakoune-native:
// selections × syntax trees = structural multi-selection.

extern "C" const TSLanguage* tree_sitter_c(void);
extern "C" const TSLanguage* tree_sitter_scheme(void);

// registered grammars: name -> language. Parsers are cached per language
// (reuse avoids per-call setup). Both maps are heap-allocated and never
// destroyed, like streams(): TSParser teardown at process exit would race
// static destruction order for no benefit.
const std::map<String, const TSLanguage*>& ts_languages()
{
    static auto* m = new std::map<String, const TSLanguage*>{
        {"c", tree_sitter_c()},
        {"scheme", tree_sitter_scheme()},
    };
    return *m;
}

std::map<String, TSParser*>& ts_parsers()
{
    static auto* m = new std::map<String, TSParser*>;
    return *m;
}

const TSLanguage* ts_language_for(StringView name)
{
    auto it = ts_languages().find(String{name});
    return it == ts_languages().end() ? nullptr : it->second;
}

TSParser* ts_parser_for(StringView name)
{
    const TSLanguage* lang = ts_language_for(name);
    if (not lang)
        return nullptr;
    auto& p = ts_parsers()[String{name}];
    if (not p)
    {
        p = ts_parser_new();
        ts_parser_set_language(p, lang);
    }
    return p;
}

String buffer_full_text(Buffer& buffer)
{
    String text;
    for (LineCount line = 0; line < buffer.line_count(); ++line)
        text += buffer[line];
    return text;
}

// A captured node reduced to plain data — collected before touching s7, so no
// GC can run while intermediate results live only in a C++ container. Points
// are (row, byte-column): tree-sitter and kakoune both index columns in bytes,
// so they map directly (the §7.2 typed-position boundary made concrete).
struct TSMatchRange { String type; TSPoint start; TSPoint end; };

// full reparse of the current buffer (see section note); caller owns the tree
TSTree* ts_parse_current(s7_scheme* sc, StringView lang)
{
    TSParser* parser = ts_parser_for(lang);
    if (not parser)
        throw runtime_error{format("tree-sitter: unknown grammar '{}'", lang)};
    String text = buffer_full_text(current_context(sc).buffer());
    TSTree* tree = ts_parser_parse_string(parser, nullptr, text.data(),
                                          (uint32_t)(int)text.length());
    if (not tree)
        throw runtime_error{"tree-sitter: parse failed"};
    return tree;
}

// node range -> selection: the exclusive node end becomes kakoune's inclusive
// cursor via a codepoint-correct char_prev, clamped into the buffer
Selection selection_for_node(Buffer& buffer, TSNode node)
{
    TSPoint s = ts_node_start_point(node), e = ts_node_end_point(node);
    BufferCoord anchor = buffer.clamp({(int)s.row, (int)s.column});
    BufferCoord end = buffer.clamp({(int)e.row, (int)e.column});
    BufferCoord cursor = end > anchor ? buffer.char_prev(end) : anchor;
    return Selection{anchor, cursor};
}

// smallest named node spanning a selection
TSNode ts_node_for_selection(TSNode root, const Selection& sel)
{
    TSPoint pmin{(uint32_t)(int)sel.min().line, (uint32_t)(int)sel.min().column};
    TSPoint pmax{(uint32_t)(int)sel.max().line, (uint32_t)(int)sel.max().column};
    return ts_node_named_descendant_for_point_range(root, pmin, pmax);
}

// run `query_src` against the current buffer, collect one entry per captured
// node. Throws on unknown grammar / query compile error.
void ts_collect_query(s7_scheme* sc, StringView lang, StringView query_src,
                      Vector<TSMatchRange>& out)
{
    TSTree* tree = ts_parse_current(sc, lang);
    auto tree_guard = on_scope_end([&] { ts_tree_delete(tree); });

    uint32_t erroff = 0;
    TSQueryError qerr = TSQueryErrorNone;
    TSQuery* query = ts_query_new(ts_language_for(lang), query_src.data(),
                                  (uint32_t)(int)query_src.length(), &erroff, &qerr);
    if (not query)
        throw runtime_error{format("tree-sitter: query error {} at offset {}",
                                   (int)qerr, erroff)};
    auto query_guard = on_scope_end([&] { ts_query_delete(query); });

    TSQueryCursor* cursor = ts_query_cursor_new();
    auto cursor_guard = on_scope_end([&] { ts_query_cursor_delete(cursor); });
    ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree));
    TSQueryMatch match;
    while (ts_query_cursor_next_match(cursor, &match))
        for (uint16_t i = 0; i < match.capture_count; ++i)
        {
            TSNode node = match.captures[i].node;
            out.push_back({String{ts_node_type(node)},
                           ts_node_start_point(node), ts_node_end_point(node)});
        }
}

s7_pointer kak_ts_languages(s7_scheme* sc, s7_pointer args)
{
    KAK_PRIMITIVE_BEGIN
        s7_pointer res = s7_nil(sc);
        auto& langs = ts_languages();
        for (auto it = langs.rbegin(); it != langs.rend(); ++it)
            res = s7_cons(sc, make_str(sc, it->first), res);
        return res;
    KAK_PRIMITIVE_END
}

// probe: parse the current buffer, return the root node type. Proves a grammar
// works against a buffer; handy at the REPL and in tests.
s7_pointer kak_ts_parse(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-parse", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        StringView lang = s7_string(s7_car(args));
        TSParser* parser = ts_parser_for(lang);
        if (not parser)
            return kak_error(sc, format("kak-ts-parse: unknown grammar '{}'", lang));
        String text = buffer_full_text(current_context(sc).buffer());
        TSTree* tree = ts_parser_parse_string(parser, nullptr, text.data(),
                                              (uint32_t)(int)text.length());
        if (not tree)
            return kak_error(sc, "kak-ts-parse: parse failed");
        s7_pointer res = make_str(sc, ts_node_type(ts_tree_root_node(tree)));
        ts_tree_delete(tree);
        return res;
    KAK_PRIMITIVE_END
}

// (kak-ts-query lang query) -> list of (node-type start-line start-col
// end-line end-col), 0-based, per captured node. The queryable syntax tree as
// session state — a structural search surface for scheme and, via the schema
// projection, for agents.
s7_pointer kak_ts_query(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-query", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-query", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Vector<TSMatchRange> matches;
        ts_collect_query(sc, s7_string(s7_car(args)), s7_string(s7_cadr(args)), matches);
        s7_pointer res = s7_nil(sc);
        for (int i = (int)matches.size() - 1; i >= 0; --i)
        {
            auto& m = matches[i];
            res = s7_cons(sc, s7_list(sc, 5,
                make_str(sc, m.type),
                s7_make_integer(sc, m.start.row),
                s7_make_integer(sc, m.start.column),
                s7_make_integer(sc, m.end.row),
                s7_make_integer(sc, m.end.column)), res);
        }
        return res;
    KAK_PRIMITIVE_END
}

// (kak-ts-select lang query) -> number of selections. THE payoff: set the
// selection list to every node captured by the query. selections × syntax
// trees. tree-sitter node ranges are [start, end) exclusive; kakoune cursors
// are inclusive, so the cursor is char_prev(end) (codepoint-correct), clamped
// into the buffer.
s7_pointer kak_ts_select(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-select", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-select", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        Vector<TSMatchRange> matches;
        ts_collect_query(sc, s7_string(s7_car(args)), s7_string(s7_cadr(args)), matches);
        if (matches.empty())
            return s7_make_integer(sc, 0); // leave selections untouched
        Context& context = current_context(sc);
        Buffer& buffer = context.buffer();
        Vector<Selection> sels;
        for (auto& m : matches)
        {
            BufferCoord anchor = buffer.clamp({(int)m.start.row, (int)m.start.column});
            BufferCoord end = buffer.clamp({(int)m.end.row, (int)m.end.column});
            BufferCoord cursor = end > anchor ? buffer.char_prev(end) : anchor;
            sels.push_back(Selection{anchor, cursor});
        }
        context.selections_write_only() = std::move(sels);
        return s7_make_integer(sc, (int)matches.size());
    KAK_PRIMITIVE_END
}

// ---- structural text objects: the tree as an editing surface -------------
// Per §8.4, scheme owns policy (which grammar for which filetype, command
// names, keybindings) while the per-node work below runs in core. All three
// share the v1 full-reparse (see section note).

// (kak-ts-node-at lang line col) -> (type sl sc el ec) for the innermost
// named node at a 0-based point, or #f outside the tree.
s7_pointer kak_ts_node_at(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-node-at", 1, s7_car(args), "a string");
    if (not s7_is_integer(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-node-at", 2, s7_cadr(args), "an integer");
    if (not s7_is_integer(s7_caddr(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-node-at", 3, s7_caddr(args), "an integer");
    KAK_PRIMITIVE_BEGIN
        TSTree* tree = ts_parse_current(sc, s7_string(s7_car(args)));
        auto tree_guard = on_scope_end([&] { ts_tree_delete(tree); });
        TSPoint p{(uint32_t)s7_integer(s7_cadr(args)), (uint32_t)s7_integer(s7_caddr(args))};
        TSNode node = ts_node_named_descendant_for_point_range(ts_tree_root_node(tree), p, p);
        if (ts_node_is_null(node))
            return s7_f(sc);
        String type{ts_node_type(node)};
        TSPoint s = ts_node_start_point(node), e = ts_node_end_point(node);
        return s7_list(sc, 5, make_str(sc, type),
                       s7_make_integer(sc, s.row), s7_make_integer(sc, s.column),
                       s7_make_integer(sc, e.row), s7_make_integer(sc, e.column));
    KAK_PRIMITIVE_END
}

// (kak-ts-expand lang) -> selection count. Expand each selection to the
// smallest named node containing it; a selection already exactly covering a
// node climbs to the nearest named ancestor — so repeated calls walk up the
// tree (identifier -> expression -> statement -> block -> function).
s7_pointer kak_ts_expand(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-expand", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        TSTree* tree = ts_parse_current(sc, s7_string(s7_car(args)));
        auto tree_guard = on_scope_end([&] { ts_tree_delete(tree); });
        TSNode root = ts_tree_root_node(tree);
        Context& context = current_context(sc);
        Buffer& buffer = context.buffer();
        Vector<Selection> out;
        for (auto& sel : context.selections())
        {
            TSNode node = ts_node_for_selection(root, sel);
            BufferCoord excl_end = buffer.char_next(sel.max());
            while (not ts_node_is_null(node))
            {
                TSPoint ns = ts_node_start_point(node), ne = ts_node_end_point(node);
                bool covers_exactly =
                    (int)ns.row == (int)sel.min().line and
                    (int)ns.column == (int)sel.min().column and
                    (int)ne.row == (int)excl_end.line and
                    (int)ne.column == (int)excl_end.column;
                if (not covers_exactly)
                    break;
                TSNode parent = ts_node_parent(node);
                while (not ts_node_is_null(parent) and not ts_node_is_named(parent))
                    parent = ts_node_parent(parent);
                node = parent;
            }
            out.push_back(ts_node_is_null(node) ? sel // at the root already
                                                : selection_for_node(buffer, node));
        }
        auto& sels = context.selections_write_only();
        sels = std::move(out);
        sels.merge_overlapping(); // selections converging on one ancestor merge
        return s7_make_integer(sc, (int)sels.size());
    KAK_PRIMITIVE_END
}

// (kak-ts-children lang) -> selection count. Replace each selection with the
// named children of the node spanning it (the inverse of expand); a leaf
// selection stays as it is.
s7_pointer kak_ts_children(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-children", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        TSTree* tree = ts_parse_current(sc, s7_string(s7_car(args)));
        auto tree_guard = on_scope_end([&] { ts_tree_delete(tree); });
        TSNode root = ts_tree_root_node(tree);
        Context& context = current_context(sc);
        Buffer& buffer = context.buffer();
        Vector<Selection> out;
        for (auto& sel : context.selections())
        {
            TSNode node = ts_node_for_selection(root, sel);
            uint32_t count = ts_node_is_null(node) ? 0 : ts_node_named_child_count(node);
            if (count == 0)
                out.push_back(sel);
            else
                for (uint32_t i = 0; i < count; ++i)
                    out.push_back(selection_for_node(buffer, ts_node_named_child(node, i)));
        }
        auto& sels = context.selections_write_only();
        sels = std::move(out);
        sels.merge_overlapping();
        return s7_make_integer(sc, (int)sels.size());
    KAK_PRIMITIVE_END
}

// ---- tree-sitter highlighting: the render-pass graft ----------------------
// The §8.4 law, literally: scheme CONFIGURES the hot path — it registers the
// highlights query and the capture->face mapping via
// (kak-ts-set-highlighting) — and the render pass below executes entirely in
// C, consuming the cached tree synchronously (§8.2). No scheme runs while
// drawing. The query is compiled at registration time, so a malformed query
// is a structured error to its author, never a render-time surprise; config
// replacement takes effect on the next draw (the live/late-bound bar).

struct TSHighlightConfig
{
    TSQuery* query = nullptr;
    Vector<String> capture_faces; // per capture id; "" = unstyled
};

// lang -> config; heap-allocated and never destroyed, like streams()
std::map<String, TSHighlightConfig>& ts_highlight_configs()
{
    static auto* m = new std::map<String, TSHighlightConfig>;
    return *m;
}

// byte offset -> tree-sitter point (row, byte-column) within `text`
TSPoint ts_point_at(StringView text, uint32_t byte)
{
    uint32_t row = 0, col = 0;
    for (uint32_t i = 0; i < byte and i < (uint32_t)(int)text.length(); ++i)
    {
        if (text[(ByteCount)(int)i] == '\n') { ++row; col = 0; }
        else ++col;
    }
    return TSPoint{row, col};
}

// Incremental reparse (DESIGN §7.1, unblocked by the §4.3 delta layer): the
// exact changed span is the region between the longest common prefix and
// suffix of the previously parsed text and the current text — a single,
// provably-correct TSInputEdit. ts_tree_edit records it on the old tree and
// ts_parser_parse reuses every subtree outside the span. Deriving the edit
// from old-vs-new text (rather than replaying per-change deltas, which do not
// carry inserted content) makes it correct for any edit source — transaction,
// keystroke, or paste — with no chance of a bad descriptor corrupting reuse.
TSTree* ts_incremental_reparse(TSParser* parser, TSTree* old_tree,
                               StringView old_text, StringView new_text)
{
    uint32_t alen = (uint32_t)(int)old_text.length();
    uint32_t blen = (uint32_t)(int)new_text.length();
    uint32_t pre = 0;
    while (pre < alen and pre < blen and
           old_text[(ByteCount)(int)pre] == new_text[(ByteCount)(int)pre])
        ++pre;
    uint32_t suf = 0;
    while (suf < alen - pre and suf < blen - pre and
           old_text[(ByteCount)(int)(alen - 1 - suf)] == new_text[(ByteCount)(int)(blen - 1 - suf)])
        ++suf;
    TSInputEdit edit{};
    edit.start_byte = pre;
    edit.old_end_byte = alen - suf;
    edit.new_end_byte = blen - suf;
    edit.start_point = ts_point_at(old_text, edit.start_byte);
    edit.old_end_point = ts_point_at(old_text, edit.old_end_byte);
    edit.new_end_point = ts_point_at(new_text, edit.new_end_byte);
    ts_tree_edit(old_tree, &edit);
    TSTree* new_tree = ts_parser_parse_string(parser, old_tree, new_text.data(), blen);
    ts_tree_delete(old_tree); // parse returns a fresh tree; the edited old one is ours to free
    return new_tree;
}

// the split-and-merge idiom of highlighters.cc's file-local highlight_range,
// specialized to face application (skip_replaced = false)
void ts_hl_range(DisplayBuffer& display_buffer, BufferCoord begin,
                 BufferCoord end, const Face& face)
{
    if (begin >= end or end <= display_buffer.range().begin
                     or begin >= display_buffer.range().end)
        return;
    for (auto& line : display_buffer.lines())
    {
        auto& range = line.range();
        if (range.end <= begin or end < range.begin)
            continue;
        for (auto atom_it = line.begin(); atom_it != line.end(); ++atom_it)
        {
            bool is_replaced = atom_it->type() == DisplayAtom::ReplacedRange;
            if (not atom_it->has_buffer_range() or
                end <= atom_it->begin() or begin >= atom_it->end())
                continue;
            if (not is_replaced and begin > atom_it->begin())
                atom_it = ++line.split(atom_it, begin);
            if (not is_replaced and end < atom_it->end())
            {
                atom_it = line.split(atom_it, end);
                atom_it->face = merge_faces(atom_it->face, face);
                ++atom_it;
            }
            else
                atom_it->face = merge_faces(atom_it->face, face);
        }
    }
}

struct TreeSitterHighlighter : Highlighter
{
    TreeSitterHighlighter(String lang)
        : Highlighter{HighlightPass::Colorize}, m_lang{std::move(lang)},
          m_cursor{ts_query_cursor_new()} {}

    ~TreeSitterHighlighter() override
    {
        if (m_tree)
            ts_tree_delete(m_tree);
        ts_query_cursor_delete(m_cursor);
    }

private:
    void do_highlight(HighlightContext context, DisplayBuffer& display_buffer,
                      BufferRange range) override
    {
        auto it = ts_highlight_configs().find(m_lang);
        if (it == ts_highlight_configs().end() or not it->second.query)
            return;
        auto& cfg = it->second;

        // tree cache: reparse only when the buffer or its content changed
        // (keyed by name, not pointer, so a recycled address can't alias).
        // Incremental when we still hold the previously parsed tree+text for
        // this buffer; full parse on first sight or a buffer switch.
        Buffer& buffer = context.context.buffer();
        if (buffer.name() != m_buffer_name or buffer.timestamp() != m_timestamp)
        {
            TSParser* parser = ts_parser_for(m_lang);
            if (not parser)
                return;
            String text = buffer_full_text(buffer);
            if (m_tree and buffer.name() == m_buffer_name)
                m_tree = ts_incremental_reparse(parser, m_tree, m_text, text);
            else
            {
                if (m_tree)
                    ts_tree_delete(m_tree);
                m_tree = ts_parser_parse_string(parser, nullptr, text.data(),
                                                (uint32_t)(int)text.length());
            }
            m_text = std::move(text);
            m_buffer_name = buffer.name();
            m_timestamp = buffer.timestamp();
        }
        if (not m_tree)
            return;

        // resolve each capture's face once per pass; captures whose face is
        // unmapped or undefined in this context stay unstyled
        Vector<Face> faces;
        Vector<char> resolved;
        for (auto& name : cfg.capture_faces)
        {
            Face face{};
            char ok = 0;
            if (not name.empty())
            {
                try { face = context.context.faces()[name]; ok = 1; }
                catch (runtime_error&) {}
            }
            faces.push_back(face);
            resolved.push_back(ok);
        }

        // query only the displayed range
        ts_query_cursor_set_point_range(m_cursor,
            {(uint32_t)(int)range.begin.line, (uint32_t)(int)range.begin.column},
            {(uint32_t)(int)range.end.line, (uint32_t)(int)range.end.column});
        ts_query_cursor_exec(m_cursor, cfg.query, ts_tree_root_node(m_tree));
        TSQueryMatch match;
        while (ts_query_cursor_next_match(m_cursor, &match))
            for (uint16_t i = 0; i < match.capture_count; ++i)
            {
                uint32_t id = match.captures[i].index;
                if (id >= resolved.size() or not resolved[id])
                    continue;
                TSNode node = match.captures[i].node;
                TSPoint s = ts_node_start_point(node), e = ts_node_end_point(node);
                ts_hl_range(display_buffer,
                            {(int)s.row, (int)s.column},
                            {(int)e.row, (int)e.column}, faces[id]);
            }
    }

    String m_lang;
    String m_buffer_name;
    String m_text;             // text the cached tree was parsed from (for the incremental diff)
    size_t m_timestamp = (size_t)-1;
    TSTree* m_tree = nullptr;
    TSQueryCursor* m_cursor;
};

const HighlighterDesc ts_highlighter_desc = {
    "Parameters: <lang>\n"
    "Highlight the buffer with tree-sitter grammar <lang>, using the query "
    "and face mapping registered via (kak-ts-set-highlighting)",
    {}
};

std::unique_ptr<Highlighter> create_ts_highlighter(HighlighterParameters params, Highlighter*)
{
    if (params.size() != 1)
        throw runtime_error{"wrong parameter count"};
    if (not ts_language_for(params[0]))
        throw runtime_error{format("unknown tree-sitter grammar '{}'", params[0])};
    return std::make_unique<TreeSitterHighlighter>(params[0]);
}

// (kak-ts-set-highlighting lang query faces) -> capture count. faces are
// "capture=face" strings; a capture resolves by exact name, then by its
// prefix before the first dot ("function.special" falls back to "function").
s7_pointer kak_ts_set_highlighting(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-set-highlighting", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-ts-set-highlighting", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        StringView lang = s7_string(s7_car(args));
        const TSLanguage* language = ts_language_for(lang);
        if (not language)
            return kak_error(sc, format("kak-ts-set-highlighting: unknown grammar '{}'", lang));
        std::map<String, String> face_map;
        for (s7_pointer p = s7_caddr(args); s7_is_pair(p); p = s7_cdr(p))
        {
            if (not s7_is_string(s7_car(p)))
                return s7_wrong_type_arg_error(sc, "kak-ts-set-highlighting", 3, s7_car(p), "a list of capture=face strings");
            StringView entry = s7_string(s7_car(p));
            auto eq = find(entry, '=');
            if (eq == entry.end())
                return kak_error(sc, format("kak-ts-set-highlighting: malformed mapping '{}' (want capture=face)", entry));
            face_map[String{entry.begin(), eq}] = String{eq + 1, entry.end()};
        }
        StringView qsrc = s7_string(s7_cadr(args));
        uint32_t erroff = 0;
        TSQueryError qerr = TSQueryErrorNone;
        TSQuery* query = ts_query_new(language, qsrc.data(),
                                      (uint32_t)(int)qsrc.length(), &erroff, &qerr);
        if (not query)
            return kak_error(sc, format("kak-ts-set-highlighting: query error {} at offset {}",
                                        (int)qerr, erroff));
        uint32_t capture_count = ts_query_capture_count(query);
        Vector<String> capture_faces;
        for (uint32_t id = 0; id < capture_count; ++id)
        {
            uint32_t len = 0;
            const char* cname = ts_query_capture_name_for_id(query, id, &len);
            String name{StringView{cname, (ByteCount)(int)len}};
            auto exact = face_map.find(name);
            if (exact != face_map.end())
                capture_faces.push_back(exact->second);
            else
            {
                auto dot = find(StringView{name}, '.');
                auto prefix = dot == name.end()
                            ? face_map.end() : face_map.find(String{name.begin(), dot});
                capture_faces.push_back(prefix == face_map.end() ? String{} : prefix->second);
            }
        }
        auto& cfg = ts_highlight_configs()[String{lang}];
        if (cfg.query)
            ts_query_delete(cfg.query);
        cfg.query = query;
        cfg.capture_faces = std::move(capture_faces);
        return s7_make_integer(sc, (int)capture_count);
    KAK_PRIMITIVE_END
}

// ---- the session reply channel (DESIGN §7.3) -----------------------------
// A transport-agnostic way for the session to reply to a client over a real
// stream, instead of the shared-filesystem temp-file round-trip phase 0 and
// the early bridge used. `address` is a unix socket path (has a '/') or
// "host:port" (TCP — the remote / SSH-tunneled generalization §7.3 wants);
// the same primitive serves both. Synchronous, user-action band (a reply,
// never the hot path). Trusted infrastructure — no kak-defsig, so it is not
// a projected tool, and the §4.6a sweep denies it to every capability
// profile; the bridge calls it only from its trusted outer program.
s7_pointer kak_reply_send(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-reply-send", 1, s7_car(args), "a string");
    if (not s7_is_string(s7_cadr(args)))
        return s7_wrong_type_arg_error(sc, "kak-reply-send", 2, s7_cadr(args), "a string");
    KAK_PRIMITIVE_BEGIN
        const char* address = s7_string(s7_car(args));
        const char* data = s7_string(s7_cadr(args));
        s7_int data_len = s7_string_length(s7_cadr(args));
        const char* colon = strchr(address, ':');
        const char* slash = strchr(address, '/');
        int fd = -1;
        if (colon and not slash) // host:port -> TCP (remote / SSH-tunneled)
        {
            String host{StringView{address, ByteCount{(int)(colon - address)}}};
            addrinfo hints{};
            hints.ai_family = AF_UNSPEC;
            hints.ai_socktype = SOCK_STREAM;
            addrinfo* res = nullptr;
            if (getaddrinfo(host.c_str(), colon + 1, &hints, &res) != 0 or not res)
                return kak_error(sc, "kak-reply-send: address resolution failed");
            for (addrinfo* ai = res; ai and fd < 0; ai = ai->ai_next)
            {
                fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
                if (fd < 0)
                    continue;
                if (::connect(fd, ai->ai_addr, ai->ai_addrlen) != 0)
                {
                    ::close(fd);
                    fd = -1;
                }
            }
            freeaddrinfo(res);
        }
        else // unix socket path
        {
            sockaddr_un addr{};
            addr.sun_family = AF_UNIX;
            size_t alen = ::strlen(address);
            if (alen >= sizeof(addr.sun_path))
                return kak_error(sc, "kak-reply-send: socket path too long");
            memcpy(addr.sun_path, address, alen + 1);
            fd = socket(AF_UNIX, SOCK_STREAM, 0);
            if (fd >= 0 and ::connect(fd, (sockaddr*)&addr, sizeof(addr)) != 0)
            {
                ::close(fd);
                fd = -1;
            }
        }
        if (fd < 0)
            return kak_error(sc, format("kak-reply-send: connect to '{}' failed", address));
        s7_int off = 0;
        while (off < data_len)
        {
            ssize_t n = ::write(fd, data + off, (size_t)(data_len - off));
            if (n <= 0)
                break;
            off += n;
        }
        ::close(fd);
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

// ---- async streams on the editor's event loop ----------------------------
// The §8 laws made real: kakoune's EventManager is the only scheduler;
// scheme sees chunks via callbacks and rebuilds fiber ergonomics with
// continuations (ported from the phase-0 bake-off round 3).

struct SchemeStream
{
    FILE* pf = nullptr;
    std::unique_ptr<FDWatcher> watcher;
    bool dead = false;
};

// heap-allocated and deliberately never destroyed: FDWatcher's destructor
// unregisters from EventManager, which is already gone during static
// destruction at process exit
std::map<int, SchemeStream>& streams()
{
    static auto* m = new std::map<int, SchemeStream>;
    return *m;
}

// stream callbacks fire from the event loop with no command context;
// results are logged, never thrown (there is no caller to catch)
void dispatch_stream_event(const char* fn, int fd, const char* data, ssize_t len)
{
    Context empty_context{Context::EmptyContextFlag{}};
    Context* prev = g_context;
    g_context = &empty_context;
    auto restore = on_scope_end([prev] { g_context = prev; });
    s7_pointer args = data
        ? s7_list(g_scheme, 2, s7_make_integer(g_scheme, fd),
                  s7_make_string_with_length(g_scheme, data, (s7_int)len))
        : s7_list(g_scheme, 1, s7_make_integer(g_scheme, fd));
    s7_pointer res = s7_call(g_scheme, s7_name_to_value(g_scheme, fn), args);
    if (s7_is_string(res) and s7_string(res)[0] != '\0')
        write_to_debug_buffer(format("s7 stream: {}", s7_string(res)));
}

s7_pointer kak_spawn_stream(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-spawn-stream", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        for (auto it = streams().begin(); it != streams().end();) // reap outside dispatch
            it = it->second.dead ? streams().erase(it) : std::next(it);
        FILE* pf = popen(s7_string(s7_car(args)), "r");
        if (not pf)
            return kak_error(sc, "kak-spawn-stream: popen failed");
        int fd = fileno(pf);
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
        auto& stream = streams()[fd];
        stream.pf = pf;
        stream.watcher = std::make_unique<FDWatcher>(fd, FdEvents::Read, EventMode::Normal,
            [fd](FDWatcher& watcher, FdEvents, EventMode)
            {
                char buf[4096];
                ssize_t n = read(fd, buf, sizeof buf);
                if (n > 0)
                    dispatch_stream_event("kmacs--on-chunk", fd, buf, n);
                else if (n == 0)
                {
                    watcher.disable();
                    auto it = streams().find(fd);
                    if (it != streams().end())
                    {
                        pclose(it->second.pf);
                        it->second.pf = nullptr;
                        it->second.dead = true;
                    }
                    dispatch_stream_event("kmacs--on-closed", fd, nullptr, 0);
                }
                // n < 0 with EAGAIN: spurious wakeup, ignore
            });
        return s7_make_integer(sc, fd);
    KAK_PRIMITIVE_END
}

// (kmacs--register-command name): C-side half of kak-define-command; the
// scheme half stores the closure in kmacs--commands
s7_pointer kmacs_register_command(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kmacs--register-command", 1, s7_car(args), "a string");
    KAK_PRIMITIVE_BEGIN
        String name{s7_string(s7_car(args))};
        CommandManager::instance().register_command(
            name,
            [name](const ParametersParser& parser, Context& context, const ShellContext&)
            {
                s7_pointer arglist = s7_nil(g_scheme);
                for (int i = (int)parser.positional_count() - 1; i >= 0; --i)
                    arglist = s7_cons(g_scheme, make_str(g_scheme, parser[i]), arglist);
                call_scheme_str(g_scheme, "kmacs--run-command",
                                s7_list(g_scheme, 2, make_str(g_scheme, name), arglist),
                                context);
            },
            format("{} (scheme-defined command)", name),
            ParameterDesc{ {}, ParameterDesc::Flags::None, 0, (size_t)-1 });
        return s7_t(sc);
    KAK_PRIMITIVE_END
}

// bootstrap: eval in (rootlet) so definitions persist; error strings instead
// of interpreter aborts; scheme-side registries for commands and hooks
constexpr const char* bootstrap = R"scm(
(begin ; s7_eval_c_string evaluates a single form; begin makes it all of them

(define (kmacs--error->string type info)
  (string-append "error " (object->string type) ": "
    (catch #t
      (lambda () (apply format #f info))
      (lambda ignored (object->string info)))))

(define (kmacs--eval-str s)
  (catch #t
    (lambda () (object->string (eval-string s (rootlet))))
    (lambda (type info) (kmacs--error->string type info))))

(define kmacs--commands (make-hash-table))

(define (kak-define-command name func)
  "(kak-define-command name func) define kak command name running scheme func with its args"
  (hash-table-set! kmacs--commands name func)
  (kmacs--register-command name))

(define (kmacs--run-command name args)
  (catch #t
    (lambda () (apply (hash-table-ref kmacs--commands name) args) "")
    (lambda (type info) (kmacs--error->string type info))))

(define kmacs--hooks (make-hash-table))
(define kmacs--hook-counter 0)

(define (kak-on-hook hook filter func)
  "(kak-on-hook hook filter func) run scheme func on kak hook, passing the hook param"
  (set! kmacs--hook-counter (+ kmacs--hook-counter 1))
  (let ((id kmacs--hook-counter))
    (hash-table-set! kmacs--hooks id func)
    (kak-exec (format #f "hook -group kmacs-scheme global ~A ~A %{ kmacs-hook-run ~D %val{hook_param} }"
                      hook filter id))
    id))

(define (kmacs--run-hook id param)
  (catch #t
    (lambda () ((hash-table-ref kmacs--hooks id) param) "")
    (lambda (type info) (kmacs--error->string type info))))

;; ---- cooperative tasks on the editor's event loop -----------------------
;; ported from the phase-0 bake-off: sequential-looking async code from
;; continuations, with the C++ event loop as the only scheduler. Tasks
;; always exit by jumping to the live scheduler continuation, never by
;; returning into a host callback frame that already ended.

(define kmacs--scheduler-k #f)
(define kmacs--waiters (make-hash-table))       ; stream id -> suspended continuation
(define kmacs--queues (make-hash-table))        ; stream id -> list of pending lines
(define kmacs--stream-closed (make-hash-table)) ; stream id -> #t after EOF
(define kmacs--line-buffers (make-hash-table))  ; stream id -> partial line

(define (kmacs--resume-with thunk)
  (let ((prev kmacs--scheduler-k))
    (call/cc
     (lambda (return)
       (set! kmacs--scheduler-k return)
       (thunk)))
    (set! kmacs--scheduler-k prev)))

(define (kak-spawn-task thunk)
  "(kak-spawn-task thunk) run thunk as a suspendable task on the editor loop"
  (kmacs--resume-with (lambda () (thunk) (kmacs--scheduler-k #t))))

(define (kmacs--enqueue! id line)
  (hash-table-set! kmacs--queues id
                   (append (or (hash-table-ref kmacs--queues id) ()) (list line))))

(define (kmacs--pop! id)
  (let ((q (or (hash-table-ref kmacs--queues id) ())))
    (and (pair? q)
         (begin (hash-table-set! kmacs--queues id (cdr q))
                (car q)))))

(define (kak-await-line id)
  "(kak-await-line id) next line from stream id, suspending the task; #f at EOF"
  (let poll ()
    (or (kmacs--pop! id)
        (if (hash-table-ref kmacs--stream-closed id)
            #f
            (begin
              (call/cc
               (lambda (k)
                 (hash-table-set! kmacs--waiters id k)
                 (kmacs--scheduler-k #t)))
              (poll))))))

(define (kmacs--pump! id)
  (let loop ()
    (let ((k (hash-table-ref kmacs--waiters id)))
      (when (and k
                 (or (pair? (or (hash-table-ref kmacs--queues id) ()))
                     (hash-table-ref kmacs--stream-closed id)))
        (hash-table-set! kmacs--waiters id #f)
        (kmacs--resume-with (lambda () (k #t)))
        (loop)))))

(define (kmacs--on-chunk id chunk)
  (catch #t
    (lambda ()
      (let loop ((data (string-append (or (hash-table-ref kmacs--line-buffers id) "") chunk)))
        (let ((i (char-position #\newline data)))
          (if i
              (begin
                (let ((line (substring data 0 i)))
                  (unless (equal? line "") (kmacs--enqueue! id line)))
                (loop (substring data (+ i 1))))
              (hash-table-set! kmacs--line-buffers id data))))
      (kmacs--pump! id)
      "")
    (lambda (type info) (kmacs--error->string type info))))

(define (kmacs--on-closed id)
  (catch #t
    (lambda ()
      (hash-table-set! kmacs--line-buffers id #f)
      (hash-table-set! kmacs--stream-closed id #t)
      (kmacs--pump! id)
      "")
    (lambda (type info) (kmacs--error->string type info))))

;; LSP transport dispatch (§6): the core delivers each framed JSON-RPC
;; message (as scheme data: alists/vectors) to the handler registered for
;; the connection. Handlers run on the event loop in an empty context;
;; errors are logged to *debug*, never thrown into the loop. On server exit
;; the handler receives the symbol 'closed.
(define kmacs--lsp-handlers (make-hash-table))

(define (kak-lsp-on-message id func)
  "(kak-lsp-on-message id func) register (func message) for a connection's incoming messages; 'closed on exit"
  (hash-table-set! kmacs--lsp-handlers id func)
  #t)

(define (kmacs--lsp-dispatch id msg)
  (catch #t
    (lambda ()
      (let ((h (hash-table-ref kmacs--lsp-handlers id)))
        (when h (h msg)))
      "")
    (lambda (type info) (kmacs--error->string type info))))

(define (kmacs--lsp-closed id)
  (catch #t
    (lambda ()
      (let ((h (hash-table-ref kmacs--lsp-handlers id)))
        (when h (h 'closed)))
      (hash-table-set! kmacs--lsp-handlers id #f)
      "")
    (lambda (type info) (kmacs--error->string type info))))

;; cross-client steering: clients are addressable within the session, so
;; an agent client can drive what a human client displays ("show me this"
;; -> the buffer appears in your window). Gated by capabilities later.
(define (kak-show-location client file line)
  "(kak-show-location client file line) make client display file at line, centered"
  (kak-exec (format #f "evaluate-commands -client ~A %{ edit ~A ; execute-keys ~Dgvv }"
                    client file line)))

(define (kak-stream-lines cmd func)
  "(kak-stream-lines cmd func) run shell cmd, calling (func line) per output line as it arrives"
  (let ((sid (kak-spawn-stream cmd)))
    (kak-spawn-task
     (lambda ()
       (let loop ((line (kak-await-line sid)))
         (when line
           (func line)
           (loop (kak-await-line sid))))))
    sid))

;; ---- workspace model (DESIGN §9.5) ---------------------------------------
;; core knows the shape: an ordered set of roots, an opaque metadata map,
;; an identity. Meaning (git, worktrees, layout) lives in providers.

(define kmacs--workspace-roots ())
(define kmacs--workspace-meta (make-hash-table))
(define kmacs--workspace-meta-keys ())
(define kmacs--workspace-id #f)

(define (kak-workspace-id)
  "(kak-workspace-id) workspace identity; defaults to the session name"
  (or kmacs--workspace-id (kak-session)))

(define (kak-workspace-set-id id)
  "(kak-workspace-set-id id) set the workspace identity"
  (set! kmacs--workspace-id id)
  #t)

(define (kak-workspace-roots)
  "(kak-workspace-roots) ordered list of workspace root directories"
  kmacs--workspace-roots)

(define (kak-workspace-add-root path)
  "(kak-workspace-add-root path) append a root directory to the workspace"
  (unless (member path kmacs--workspace-roots)
    (set! kmacs--workspace-roots (append kmacs--workspace-roots (list path))))
  #t)

(define (kak-workspace-meta-set key value)
  "(kak-workspace-meta-set key value) set an opaque workspace metadata entry"
  (unless (hash-table-ref kmacs--workspace-meta key)
    (set! kmacs--workspace-meta-keys (append kmacs--workspace-meta-keys (list key))))
  (hash-table-set! kmacs--workspace-meta key value)
  #t)

(define (kak-workspace-meta-get key)
  "(kak-workspace-meta-get key) workspace metadata entry, or #f"
  (hash-table-ref kmacs--workspace-meta key))

(define (kak-workspace-meta-keys)
  "(kak-workspace-meta-keys) all workspace metadata keys, in insertion order"
  kmacs--workspace-meta-keys)

;; longest-prefix root resolution (§9.1 buffer identity feeds on this)
(define (kmacs--prefix? prefix s)
  (and (<= (length prefix) (length s))
       (string=? prefix (substring s 0 (length prefix)))
       ;; boundary: exact match or the next char is a path separator
       (or (= (length prefix) (length s))
           (char=? (s (length prefix)) #\/))))

(define (kak-root-of path)
  "(kak-root-of path) the workspace root containing path (longest prefix), or #f"
  (let loop ((roots kmacs--workspace-roots) (best #f))
    (if (null? roots)
        best
        (loop (cdr roots)
              (if (and (kmacs--prefix? (car roots) path)
                       (or (not best) (> (length (car roots)) (length best))))
                  (car roots)
                  best)))))

;; ---- typed signatures: one source -> contracts, docs, tool schemas ------
;; DESIGN §3 (type the boundary) and §4.2 (one API, two consumers): each
;; FFI primitive declares a signature once; from it come runtime contract
;; checks with structured errors, in-editor docs, and the MCP tool-schema
;; projection for agents. Signatures marked tier-a-only (closure params,
;; task semantics) are excluded from the tool projection.

(define kmacs--signatures (make-hash-table))
(define kmacs--signature-names ())

(define (kak-defsig name doc return-type tier-a-only . params)
  "(kak-defsig name doc return-type tier-a-only params...) declare an FFI signature; each param is (name type doc)"
  (hash-table-set! kmacs--signatures name (list doc return-type tier-a-only params))
  (set! kmacs--signature-names (append kmacs--signature-names (list name))))

(define (kmacs--all-strings? lst)
  (or (null? lst)
      (and (pair? lst) (string? (car lst)) (kmacs--all-strings? (cdr lst)))))

(define (kmacs--type-ok? type val)
  (case type
    ((string) (string? val))
    ((integer) (integer? val))
    ((boolean) (boolean? val))
    ((list-of-string) (and (list? val) (kmacs--all-strings? val)))
    ((procedure) (procedure? val))
    (else #t)))

(define (kmacs--check-args! name params args)
  (unless (= (length args) (length params))
    (error 'contract-violation
           (format #f "~A: expected ~D argument(s), got ~D"
                   name (length params) (length args))))
  (for-each
   (lambda (param arg)
     (unless (kmacs--type-ok? (cadr param) arg)
       (error 'contract-violation
              (format #f "~A: expected ~A for parameter ~A, got ~A"
                      name (cadr param) (car param) (object->string arg)))))
   params args))

(define (kmacs--wrap-contract! name)
  (let* ((sym (string->symbol name))
         (sig (hash-table-ref kmacs--signatures name))
         (params (cadddr sig))
         (orig (symbol->value sym)))
    (unless (null? params)
      (eval (list 'set! sym
                  (lambda args
                    (kmacs--check-args! name params args)
                    (apply orig args)))
            (rootlet)))))

(define (kak-doc name)
  "(kak-doc name) documentation for an FFI primitive, from its signature"
  (let ((sig (hash-table-ref kmacs--signatures name)))
    (if (not sig)
        (string-append name ": no signature recorded")
        (let ((doc (car sig)) (ret (cadr sig)) (params (cadddr sig)))
          (string-append
           "(" name
           (apply string-append (map (lambda (p) (string-append " " (car p))) params))
           ") -> " (object->string ret) "\n  " doc
           (apply string-append
                  (map (lambda (p)
                         (string-append "\n  " (car p) ": " (object->string (cadr p))
                                        " -- " (caddr p)))
                       params)))))))

(define (kak-signatures)
  "(kak-signatures) names of all signed FFI primitives"
  kmacs--signature-names)

(define (kmacs--json-escape s)
  (apply string-append
         (map (lambda (c)
                (cond ((char=? c #\") "\\\"")
                      ((char=? c #\\) "\\\\")
                      ((char=? c #\newline) "\\n")
                      ((char=? c #\tab) "\\t")
                      (else (string c))))
              (string->list s))))

(define (kmacs--json-param-type type)
  (case type
    ((string) "\"type\":\"string\"")
    ((integer) "\"type\":\"integer\"")
    ((boolean) "\"type\":\"boolean\"")
    ((list-of-string) "\"type\":\"array\",\"items\":{\"type\":\"string\"}")
    (else "\"type\":\"string\"")))

(define (kmacs--join strs sep)
  (if (null? strs) ""
      (let loop ((acc (car strs)) (rest (cdr strs)))
        (if (null? rest) acc
            (loop (string-append acc sep (car rest)) (cdr rest))))))

(define (kmacs--tool-json name)
  (let* ((sig (hash-table-ref kmacs--signatures name))
         (doc (car sig))
         (params (cadddr sig)))
    (string-append
     "{\"name\":\"" (kmacs--json-escape (kmacs--join (map (lambda (c) (if (char=? c #\-) "_" (string c))) (string->list name)) ""))
     "\",\"description\":\"" (kmacs--json-escape doc)
     "\",\"inputSchema\":{\"type\":\"object\",\"properties\":{"
     (kmacs--join
      (map (lambda (p)
             (string-append "\"" (car p) "\":{" (kmacs--json-param-type (cadr p))
                            ",\"description\":\"" (kmacs--json-escape (caddr p)) "\"}"))
           params)
      ",")
     "},\"required\":[" (kmacs--join (map (lambda (p) (string-append "\"" (car p) "\"")) params) ",")
     "]}}")))

(define (kak-tool-schemas)
  "(kak-tool-schemas) MCP tool schemas (JSON) projected from the FFI signatures"
  (string-append
   "["
   (kmacs--join
    (map kmacs--tool-json
         (let loop ((names kmacs--signature-names) (acc ()))
           (if (null? names) (reverse acc)
               (loop (cdr names)
                     (if (caddr (hash-table-ref kmacs--signatures (car names)))
                         acc
                         (cons (car names) acc))))))
    ",")
   "]"))

;; ---- capability profiles (DESIGN §4.6) -----------------------------------
;; world-injection: code evaluated under a profile sees ONLY a safe pure
;; base plus the granted primitives. The environment does not chain to
;; (rootlet), so even s7's ambient file IO is absent unless granted.
;; Ungranted-but-known primitives get denial stubs with structured errors.

(define kmacs--cap-profiles (make-hash-table))

(define (kak-defcap profile grants)
  "(kak-defcap profile grants) define a capability profile granting the named primitives"
  (hash-table-set! kmacs--cap-profiles profile grants)
  #t)

(define kmacs--safe-base
  '(+ - * / = < > <= >= abs min max modulo quotient remainder
    car cdr cons list append reverse length map for-each member assoc
    null? pair? list? string-append substring string=? string?
    string->symbol symbol->string string->number number->string
    object->string string->list list->string string-ref
    eq? eqv? equal? not boolean? integer? number? procedure? symbol?
    apply values error catch format char=? char? sort! vector? vector->list))

;; s7 environments chain to (rootlet), so isolation = shadow everything
;; dangerous. This surface is small and enumerable (unlike Python): the
;; reflection/eval escapes are the airtight core, the IO/process names a
;; best-effort denylist. Any escape hatch here would let code rebuild full
;; ambient authority, so these are denied even to granted profiles.
(define kmacs--cap-denied
  '(;; reflection escapes to the global environment
    rootlet curlet outlet funclet unlet varlet cutlet sublet owlet
    symbol->value symbol-table *s7* symbol-access setter
    ;; eval / code loading
    eval eval-string load autoload require *load-path* c-load
    ;; file and directory IO
    open-output-file open-input-file call-with-output-file call-with-input-file
    with-output-to-file with-input-from-file delete-file directory->list
    file-exists? file-mtime getenv setenv system directory? open-output-string
    ;; process / exit
    exit emergency-exit abort))

(define (kmacs--cap-env profile)
  (let ((grants (hash-table-ref kmacs--cap-profiles profile))
        (env (inlet)))
    (unless grants
      (error 'capability-denied (format #f "unknown capability profile: ~A" profile)))
    (for-each (lambda (sym)
                (varlet env sym (symbol->value sym (rootlet))))
              kmacs--safe-base)
    (for-each (lambda (name)
                (varlet env (string->symbol name)
                        (symbol->value (string->symbol name) (rootlet))))
              grants)
    ;; deny ungranted primitives and every dangerous built-in; some s7
    ;; names are immutable constants (special forms) that cannot be rebound
    ;; and are not callable as free-variable escapes anyway, so skip those
    (let ((deny (lambda (sym)
                  (catch #t
                    (lambda ()
                      (varlet env sym
                              (let ((denied (symbol->string sym)))
                                (lambda args
                                  (error 'capability-denied
                                         (format #f "~A is not granted to this capability profile" denied))))))
                    (lambda ignored #f)))))
      ;; allowlist polarity (the load-bearing sweep). s7 makes every rootlet
      ;; binding globally visible unless shadowed, and a closure runs in its
      ;; DEFINITION environment — so any rootlet procedure the confined code
      ;; can name is a confused deputy: (git-run "...; rm -rf") reaches the
      ;; real kak-capture through git-run's rootlet closure. A denylist can
      ;; never keep up (every extension adds new rootlet procedures), so we
      ;; shadow the COMPLEMENT: every rootlet procedure not in the safe base
      ;; and not granted. Syntactic keywords are not procedures, so control
      ;; flow (if/cond/lambda/let ...) is untouched; safe-base and granted
      ;; names were already bound above and are skipped here.
      (let ((allowed (make-hash-table)))
        (for-each (lambda (s) (hash-table-set! allowed s #t)) kmacs--safe-base)
        (for-each (lambda (n) (hash-table-set! allowed (string->symbol n) #t)) grants)
        (for-each
         (lambda (binding)
           (let ((sym (car binding)))
             (when (and (not (hash-table-ref allowed sym))
                        (or (procedure? (cdr binding)) (macro? (cdr binding))))
               (deny sym))))
         (rootlet)))
      ;; explicit denials remain as defense in depth: they cover the few
      ;; dangerous names that are not procedures (e.g. *load-path*) and
      ;; document intent regardless of what the sweep above catches
      (for-each (lambda (name)
                  (unless (member name grants)
                    (deny (string->symbol name))))
                kmacs--signature-names)
      (for-each deny kmacs--cap-denied))
    env))

(define (kak-eval-capability profile expr)
  "(kak-eval-capability profile expr) evaluate expr in the profile's injected world; result or error as string"
  (catch #t
    (lambda () (object->string (eval-string expr (kmacs--cap-env profile))))
    (lambda (type info) (kmacs--error->string type info))))

(define (kak-capability-profiles)
  "(kak-capability-profiles) names of defined capability profiles"
  (map car kmacs--cap-profiles))

;; ---- binding profiles to client identity ---------------------------------
;; clients with no assigned profile are trusted (full power); assigning a
;; profile scopes every s7 evaluation from that client into its injected
;; world. This is how an agent connection is confined without cooperation.

(define kmacs--client-profiles (make-hash-table))

(define (kak-set-client-capability client profile)
  "(kak-set-client-capability client profile) confine a client's s7 evals to a profile"
  (hash-table-set! kmacs--client-profiles client profile)
  #t)

(define (kak-client-capability client)
  "(kak-client-capability client) the client's assigned profile, or #f (trusted)"
  (hash-table-ref kmacs--client-profiles client))

;; evaluate as the current client: scoped if it has a profile, full if not
(define (kmacs--eval-current-client expr)
  (let* ((client (kak-current-client))
         (profile (and (not (equal? client "")) (kak-client-capability client))))
    (if profile
        (kak-eval-capability profile expr)
        (kmacs--eval-str expr))))

;; ---- the signatures themselves ------------------------------------------

(kak-defsig "kak-exec" "execute kakoune commands in the current context" 'boolean #f
  '("cmds" string "command string to execute"))
(kak-defsig "kak-buffer-name" "current buffer name" 'string #f)
(kak-defsig "kak-buffer-text" "current buffer content" 'string #f)
(kak-defsig "kak-selections" "list of selection contents" 'list-of-string #f)
(kak-defsig "kak-selection-ranges" "0-based (anchor-line anchor-col cursor-line cursor-col) per selection" 'list #f)
(kak-defsig "kak-replace-selections" "replace each selection with the matching string, as one undoable edition" 'boolean #f
  '("strings" list-of-string "one replacement per selection"))
(kak-defsig "kak-option" "option value as string" 'string #f
  '("name" string "option name"))
(kak-defsig "kak-buffer-version" "current buffer version stamp; read it alongside content, pass it back as an edit's base-version (DESIGN §8.1)" 'integer #f)
(kak-defsig "kak-apply-transaction" "apply an authored, atomic edit that carries the base version it was computed against; the core rejects it (stale error) if the buffer has moved on. edits are (start-line start-col end-line end-col text), 0-based, end exclusive. Returns the new buffer version" 'integer #f
  '("author" string "who is making the edit (this agent, that plugin)")
  '("base-version" integer "the buffer version the edit was computed against")
  '("edits" list "list of (start-line start-col end-line end-col text)"))
(kak-defsig "kak-rebase-transaction" "apply an authored edit computed against an older base version by forward-mapping its coordinates through every intervening change (automatic recovery from the staleness race); returns the new version, or a conflict error if an edit's target region was concurrently changed" 'integer #f
  '("author" string "who is making the edit")
  '("base-version" integer "the buffer version the edit was computed against")
  '("edits" list "list of (start-line start-col end-line end-col text)"))
(kak-defsig "kak-apply-changeset" "apply an atomic multi-buffer changeset (DESIGN §9.2, the cross-repo-rename payoff): entries is a list of (buffer-name base-version edits); every base version is validated before anything is applied, so one stale part rejects the whole changeset with nothing changed. Returns a list of (buffer-name new-version)" 'list #f
  '("author" string "who is making the changeset")
  '("entries" list "list of (buffer-name base-version edits); buffers must be open"))
(kak-defsig "kak-transactions" "complete change log for the current buffer since a version: (author base result changeset deltas), oldest first; authored transactions plus derived 'interactive spans for keyboard edits, so no edit is missing whatever its source (the didChange stream and authorship trail)" 'list #f
  '("since-version" integer "return transactions whose result version exceeds this"))
(kak-defsig "kak-author-stats" "per-author blame summary across every buffer: (author tx-count delta-count last-seq); last-seq is the clock-free recency of the author's most recent transaction in the global log" 'list #f)
(kak-defsig "kak-journal-enable" "journal every edit to per-buffer write-ahead files for crash recovery; returns the journal directory (§7.5). Session infrastructure — not an agent tool" 'string #t)
(kak-defsig "kak-journal-disable" "close every WAL and stop journaling" 'boolean #t)
(kak-defsig "kak-journal-path" "the write-ahead file path for a buffer" 'string #t
  '("buffer-name" string "buffer name (the file path for file buffers)"))
(kak-defsig "kak-journal-recover" "replay a write-ahead file and return the recovered buffer content, byte-identical to the buffer at crash time; works from any session" 'string #t
  '("wal-path" string "path to the journal file"))
(kak-defsig "kak-disk-attribute" "attribute the next external reload of a file to disk/author, so the transaction log names which agent's disk write it was (§9.3); one-shot" 'boolean #f
  '("path" string "the file's buffer name (absolute path)")
  '("author" string "the writing agent's identity"))
(kak-defsig "kak-track-edits" "start (or restart) the content-carrying edit ring for the current buffer; returns the buffer version it anchors to" 'integer #f)
(kak-defsig "kak-edits-since" "content-carrying edits for the current buffer since a version, oldest first: (insert line col text) / (erase sl sc el ec) in apply-order coordinates (LSP incremental semantics); the symbol gap means continuity cannot be vouched for — do a full resync" 'list #f
  '("version" integer "the version last synced"))
(kak-defsig "kak-set-buffer-text" "replace the whole buffer content in one authored, undoable, journaled transaction; returns the new version" 'integer #f
  '("text" string "the new buffer content")
  '("author" string "who is making the change"))
(kak-defsig "kak-line-diff" "line-level diff op stream between two texts: ((keep . n) (add . n) (remove . n)...), walking the first text's lines to the second" 'list #f
  '("a" string "the base text")
  '("b" string "the other text"))
(kak-defsig "kak-read-file" "read a file's content as a string" 'string #f
  '("path" string "file path"))
(kak-defsig "kak-utf16-column" "the utf-16 code-unit column for a byte column on a line (LSP position conversion for legacy utf-16 servers)" 'integer #f
  '("line" string "the line text")
  '("byte-col" integer "0-based byte column"))
(kak-defsig "kak-byte-column" "the byte column for a utf-16 code-unit column on a line" 'integer #f
  '("line" string "the line text")
  '("utf16-col" integer "0-based utf-16 column"))
(kak-defsig "kak-lsp-spawn" "spawn a language server coprocess speaking JSON-RPC over stdio; returns the connection id. Trusted infrastructure — process spawning is never granted to profiles" 'integer #t
  '("command" string "shell command starting the server"))
(kak-defsig "kak-lsp-send" "frame and send a JSON-RPC message to a language server; the message is scheme data (objects are alists, arrays are vectors, 'null is null)" 'boolean #t
  '("id" integer "connection id from kak-lsp-spawn")
  '("message" list "the JSON-RPC payload as an alist"))
(kak-defsig "kak-lsp-kill" "tear down a language server connection (send shutdown/exit first for a polite goodbye)" 'boolean #t
  '("id" integer "connection id"))
(kak-defsig "kak-lsp-on-message" "register a handler called with each incoming message for a connection ('closed on server exit)" 'boolean #t
  '("id" integer "connection id")
  '("func" procedure "(func message)"))
(kak-defsig "kak-show-location" "make a client display a file at a line, centered" 'boolean #f
  '("client" string "target client name")
  '("file" string "file path to display")
  '("line" integer "1-based line number"))
(kak-defsig "kak-spawn-stream" "run a shell command on the editor event loop; returns stream id" 'integer #f
  '("cmd" string "shell command"))
(kak-defsig "kak-define-command" "define a kak command running a scheme closure" 'boolean #t
  '("name" string "command name")
  '("func" procedure "handler closure"))
(kak-defsig "kak-on-hook" "run a scheme closure on a kak hook" 'integer #t
  '("hook" string "hook name")
  '("filter" string "hook filter regex")
  '("func" procedure "handler closure, receives the hook param"))
(kak-defsig "kak-stream-lines" "run shell cmd, calling func per output line as it arrives" 'integer #t
  '("cmd" string "shell command")
  '("func" procedure "per-line closure"))
(kak-defsig "kak-session" "this session's name" 'string #f)
(kak-defsig "kak-workspace-reap" "remove registry files left by dead sessions (no live socket); returns the count reaped" 'integer #f)
(kak-defsig "kak-workspace-announce" "advertise this session's workspace info to the registry" 'boolean #f
  '("info" string "workspace info payload (JSON recommended)"))
(kak-defsig "kak-workspace-sessions" "list of (session-name info-or-#f) for live sessions" 'list #f)

(define (kak-workspace-announce info)
  "(kak-workspace-announce info) advertise this session's workspace info to the registry"
  (kak-workspace-reap) ; opportunistic disk hygiene: drop dead sessions' files
  (call-with-output-file (kmacs--session-file (kak-session))
    (lambda (p) (display info p)))
  #t)

(kak-defsig "kak-register" "register contents as a list of strings" 'list-of-string #f
  '("name" string "register name"))
(kak-defsig "kak-set-register" "set register to a list of strings" 'boolean #f
  '("name" string "register name")
  '("strings" list-of-string "values, one per selection"))
(kak-defsig "kak-session-dir" "per-user directory holding session sockets and registry files" 'string #f)
(kak-defsig "kak-mkdir" "create a directory (and parents); idempotent" 'boolean #f
  '("path" string "directory path"))
(kak-defsig "kak-file-exists" "whether a file or directory exists at path" 'boolean #f
  '("path" string "path to test"))
(kak-defsig "kak-capture" "run a shell command, return its stdout (blocking; user-action band)" 'string #f
  '("cmd" string "shell command"))
(kak-defsig "kak-workspace-id" "workspace identity; defaults to the session name" 'string #f)
(kak-defsig "kak-workspace-set-id" "set the workspace identity" 'boolean #f
  '("id" string "workspace identity"))
(kak-defsig "kak-workspace-roots" "ordered list of workspace root directories" 'list-of-string #f)
(kak-defsig "kak-workspace-add-root" "append a root directory to the workspace" 'boolean #f
  '("path" string "root directory"))
(kak-defsig "kak-workspace-meta-set" "set an opaque workspace metadata entry" 'boolean #f
  '("key" string "metadata key")
  '("value" string "metadata value"))
(kak-defsig "kak-workspace-meta-get" "workspace metadata entry, or #f" 'string #f
  '("key" string "metadata key"))
(kak-defsig "kak-workspace-meta-keys" "all workspace metadata keys, in insertion order" 'list-of-string #f)
(kak-defsig "kak-root-of" "the workspace root containing path (longest prefix), or #f" 'string #f
  '("path" string "file path to resolve"))

;; tree-sitter structural syntax (DESIGN §7.1/§8.2)
(kak-defsig "kak-ts-languages" "registered tree-sitter grammar names" 'list-of-string #f)
(kak-defsig "kak-ts-parse" "parse the current buffer with a grammar; returns the root node type" 'string #f
  '("lang" string "grammar name (see kak-ts-languages)"))
(kak-defsig "kak-ts-query" "run a tree-sitter query on the current buffer; list of (type start-line start-col end-line end-col) per captured node, 0-based" 'list #f
  '("lang" string "grammar name")
  '("query" string "tree-sitter S-expression query, e.g. (function_definition) @f"))
(kak-defsig "kak-ts-select" "select every node captured by a tree-sitter query (selections x syntax trees); returns the selection count" 'integer #f
  '("lang" string "grammar name")
  '("query" string "tree-sitter S-expression query"))
(kak-defsig "kak-ts-node-at" "innermost named syntax node at a 0-based point; (type start-line start-col end-line end-col) or #f" 'list #f
  '("lang" string "grammar name")
  '("line" integer "0-based line")
  '("col" integer "0-based byte column"))
(kak-defsig "kak-ts-expand" "expand each selection to the smallest named node containing it; repeated calls climb the tree; returns the selection count" 'integer #f
  '("lang" string "grammar name"))
(kak-defsig "kak-ts-children" "replace each selection with the named children of the node spanning it; returns the selection count" 'integer #f
  '("lang" string "grammar name"))
(kak-defsig "kak-ts-set-highlighting" "register the highlighting query and capture->face mapping consumed by the tree-sitter highlighter; returns the capture count" 'integer #f
  '("lang" string "grammar name")
  '("query" string "tree-sitter highlights query")
  '("faces" list-of-string "capture=face mappings"))

(kak-defsig "kak-defcap" "define a capability profile granting the named primitives" 'boolean #t
  '("profile" string "profile name")
  '("grants" list-of-string "granted primitive names"))
(kak-defsig "kak-eval-capability" "evaluate expr in a capability profile's injected world" 'string #f
  '("profile" string "capability profile name")
  '("expr" string "scheme expression"))
(kak-defsig "kak-capability-profiles" "names of defined capability profiles" 'list-of-string #f)
(kak-defsig "kak-current-client" "name of the client in the current context, or empty" 'string #f)
(kak-defsig "kak-set-client-capability" "confine a client's s7 evals to a capability profile" 'boolean #f
  '("client" string "client name")
  '("profile" string "capability profile name"))
(kak-defsig "kak-client-capability" "the client's assigned capability profile, or #f" 'string #f
  '("client" string "client name"))

(for-each kmacs--wrap-contract!
          '("kak-exec" "kak-replace-selections" "kak-option" "kak-show-location"
            "kak-spawn-stream" "kak-define-command" "kak-on-hook" "kak-stream-lines"
            "kak-workspace-announce" "kak-register" "kak-set-register" "kak-mkdir"
            "kak-workspace-set-id" "kak-workspace-add-root" "kak-workspace-meta-set"
            "kak-workspace-meta-get" "kak-root-of" "kak-file-exists" "kak-capture"
            "kak-defcap" "kak-eval-capability" "kak-set-client-capability"
            "kak-client-capability" "kak-ts-parse" "kak-ts-query" "kak-ts-select"
            "kak-ts-node-at" "kak-ts-expand" "kak-ts-children"
            "kak-ts-set-highlighting" "kak-transactions" "kak-author-stats"
            "kak-journal-path" "kak-journal-recover" "kak-edits-since"))

;; stock profiles: readonly (observation + introspection — plus PROPOSING,
;; which never mutates a buffer: suggest and withdraw, never apply; the
;; audit note lives in proposals.scm) and editor (edit surface, no
;; shell/exec reach)
(kak-defcap "readonly"
  '("kak-buffer-name" "kak-buffer-text" "kak-selections" "kak-selection-ranges"
    "kak-option" "kak-register" "kak-doc" "kak-signatures" "kak-session"
    "kak-workspace-id" "kak-workspace-roots" "kak-workspace-meta-get"
    "kak-workspace-meta-keys" "kak-root-of"
    "kak-ts-languages" "kak-ts-parse" "kak-ts-query" "kak-ts-node-at"
    "kak-buffer-version" "kak-transactions" "kak-author-stats"
    "kak-propose" "kak-proposal" "kak-proposals" "kak-proposal-reject"))
(kak-defcap "editor"
  '("kak-buffer-name" "kak-buffer-text" "kak-selections" "kak-selection-ranges"
    "kak-option" "kak-register" "kak-set-register" "kak-replace-selections"
    "kak-doc" "kak-signatures" "kak-session" "kak-workspace-id"
    "kak-workspace-roots" "kak-workspace-meta-get" "kak-workspace-meta-keys"
    "kak-root-of"
    "kak-ts-languages" "kak-ts-parse" "kak-ts-query" "kak-ts-select"
    "kak-ts-node-at" "kak-ts-expand" "kak-ts-children"
    "kak-buffer-version" "kak-transactions" "kak-author-stats" "kak-apply-transaction"
    "kak-rebase-transaction" "kak-apply-changeset" "kak-set-buffer-text"
    "kak-track-edits" "kak-edits-since" "kak-disk-attribute"
    "kak-propose" "kak-proposal" "kak-proposals" "kak-proposal-accept" "kak-proposal-reject"))

;; kakoune single-quoted strings escape ' by doubling it
(define (kak-quote s)
  (let loop ((i 0) (acc "'"))
    (if (= i (length s))
        (string-append acc "'")
        (loop (+ i 1)
              (string-append acc (if (char=? (s i) #\') "''" (string (s i))))))))

;; capability-scoped eval as a command: `s7-as <profile> <expr>`
(kak-define-command "s7-as"
  (lambda (profile expr)
    (kak-exec (string-append "echo -debug -- "
                             (kak-quote (string-append "s7-as " profile ": "
                                                       (kak-eval-capability profile expr)))))))

;; the schema fetch channel for external harnesses, itself a scheme-defined
;; command: `echo "kmacs-tools <file>" | kak -p <session>` then read the file
(kak-define-command "kmacs-tools"
  (lambda (path)
    (call-with-output-file path
      (lambda (p) (display (kak-tool-schemas) p)))))

)
)scm";

s7_scheme* scheme_instance()
{
    if (not g_scheme)
    {
        g_scheme = s7_init();
        g_reload_notify = &reload_notify; // §9.3: disk authorship is always on
        g_edit_notify = &edit_notify;     // §7.5 journal + §6.2 edit rings
        auto define = [](const char* name, s7_function fn, s7_int req, s7_int opt, const char* doc) {
            s7_define_function(g_scheme, name, fn, req, opt, false, doc);
        };
        define("kak-exec", kak_exec, 1, 0, "(kak-exec cmds) execute kakoune commands in the current context");
        define("kak-buffer-name", kak_buffer_name, 0, 0, "(kak-buffer-name) current buffer name");
        define("kak-buffer-text", kak_buffer_text, 0, 0, "(kak-buffer-text) current buffer content");
        define("kak-selections", kak_selections, 0, 0, "(kak-selections) list of selection contents");
        define("kak-selection-ranges", kak_selection_ranges, 0, 0,
               "(kak-selection-ranges) list of 0-based (anchor-line anchor-col cursor-line cursor-col)");
        define("kak-replace-selections", kak_replace_selections, 1, 0,
               "(kak-replace-selections strings) replace each selection with the matching string");
        define("kak-option", kak_option, 1, 0, "(kak-option name) option value as string");
        define("kak-buffer-version", kak_buffer_version, 0, 0,
               "(kak-buffer-version) current buffer version stamp (for optimistic concurrency)");
        define("kak-apply-transaction", kak_apply_transaction, 3, 0,
               "(kak-apply-transaction author base-version edits) authored atomic edit; rejects if stale");
        define("kak-rebase-transaction", kak_rebase_transaction, 3, 0,
               "(kak-rebase-transaction author base-version edits) authored edit rebased onto intervening changes; conflicts rejected");
        define("kak-apply-changeset", kak_apply_changeset, 2, 0,
               "(kak-apply-changeset author entries) atomic multi-buffer edit; all-or-nothing across buffers");
        define("kak-transactions", kak_transactions, 1, 0,
               "(kak-transactions since-version) authored change log for the current buffer since a version");
        define("kak-author-stats", kak_author_stats, 0, 0,
               "(kak-author-stats) per-author blame summary (tx-count delta-count last-seq) across every buffer");
        define("kak-journal-enable", kak_journal_enable, 0, 1,
               "(kak-journal-enable [dir]) journal every edit to per-buffer WALs for crash recovery (§7.5)");
        define("kak-journal-disable", kak_journal_disable, 0, 0,
               "(kak-journal-disable) close every WAL and stop journaling");
        define("kak-journal-path", kak_journal_path, 1, 0,
               "(kak-journal-path buffer-name) the WAL path for a buffer");
        define("kak-journal-recover", kak_journal_recover, 1, 0,
               "(kak-journal-recover wal-path) replay a WAL; returns the recovered buffer content");
        define("kak-disk-attribute", kak_disk_attribute, 2, 0,
               "(kak-disk-attribute path author) attribute the next external reload of a file to disk/author (§9.3)");
        define("kak-track-edits", kak_track_edits, 0, 0,
               "(kak-track-edits) start the content-carrying edit ring for the current buffer; returns its version");
        define("kak-edits-since", kak_edits_since, 1, 0,
               "(kak-edits-since version) content-carrying edits since a version, or 'gap (resync needed)");
        define("kak-set-buffer-text", kak_set_buffer_text, 2, 0,
               "(kak-set-buffer-text text author) replace the whole buffer in one authored transaction");
        define("kak-line-diff", kak_line_diff, 2, 0,
               "(kak-line-diff a b) line diff op stream ((keep . n) (add . n) (remove . n)...)");
        define("kak-read-file", kak_read_file, 1, 0,
               "(kak-read-file path) file content as a string");
        define("kak-utf16-column", kak_utf16_column, 2, 0,
               "(kak-utf16-column line byte-col) utf-16 column for a byte column");
        define("kak-byte-column", kak_byte_column, 2, 0,
               "(kak-byte-column line utf16-col) byte column for a utf-16 column");
        define("kak-lsp-spawn", kak_lsp_spawn, 1, 0,
               "(kak-lsp-spawn command) spawn a language server coprocess; returns the connection id (§6)");
        define("kak-lsp-send", kak_lsp_send, 2, 0,
               "(kak-lsp-send id message) frame and send a JSON-RPC message (alist object) to the server");
        define("kak-lsp-kill", kak_lsp_kill, 1, 0,
               "(kak-lsp-kill id) tear down a language server connection");
        define("kmacs--register-command", kmacs_register_command, 1, 0,
               "(kmacs--register-command name) internal: C half of kak-define-command");
        define("kak-spawn-stream", kak_spawn_stream, 1, 0,
               "(kak-spawn-stream cmd) run shell cmd on the editor event loop; returns stream id");
        define("kak-register", kak_register_get, 1, 0,
               "(kak-register name) register contents as a list of strings");
        define("kak-set-register", kak_register_set, 2, 0,
               "(kak-set-register name strings) set register to a list of strings");
        define("kak-session-dir", kak_session_dir, 0, 0,
               "(kak-session-dir) per-user directory holding session sockets and registry files");
        define("kak-mkdir", kak_mkdir, 1, 0,
               "(kak-mkdir path) create a directory (and parents); idempotent");
        define("kak-file-exists", kak_file_exists, 1, 0,
               "(kak-file-exists path) whether a file or directory exists at path");
        define("kak-capture", kak_capture, 1, 0,
               "(kak-capture cmd) run a shell command, return its stdout (blocking; user-action band)");
        define("kak-reply-send", kak_reply_send, 2, 0,
               "(kak-reply-send address data) write data to a unix-socket path or host:port reply channel (§7.3)");
        define("kak-session", kak_session_name, 0, 0, "(kak-session) this session's name");
        define("kak-current-client", kak_current_client, 0, 0,
               "(kak-current-client) name of the client in the current context, or \"\"");
        define("kmacs--session-file", kmacs_session_file, 1, 0,
               "(kmacs--session-file name) internal: registry file path for a session");
        define("kak-workspace-reap", kak_workspace_reap, 0, 0,
               "(kak-workspace-reap) remove registry files of dead sessions; returns the count");
        define("kak-workspace-sessions", kak_workspace_sessions, 0, 0,
               "(kak-workspace-sessions) list of (session-name info-or-#f) for live sessions");
        define("kak-ts-languages", kak_ts_languages, 0, 0,
               "(kak-ts-languages) list of registered tree-sitter grammar names");
        define("kak-ts-parse", kak_ts_parse, 1, 0,
               "(kak-ts-parse lang) parse the current buffer; return the root node type");
        define("kak-ts-query", kak_ts_query, 2, 0,
               "(kak-ts-query lang query) list of (type sl sc el ec) per captured node");
        define("kak-ts-select", kak_ts_select, 2, 0,
               "(kak-ts-select lang query) select every captured node; return the count");
        define("kak-ts-node-at", kak_ts_node_at, 3, 0,
               "(kak-ts-node-at lang line col) innermost named node at a 0-based point");
        define("kak-ts-expand", kak_ts_expand, 1, 0,
               "(kak-ts-expand lang) expand each selection to the containing named node");
        define("kak-ts-children", kak_ts_children, 1, 0,
               "(kak-ts-children lang) replace each selection with its node's named children");
        define("kak-ts-set-highlighting", kak_ts_set_highlighting, 3, 0,
               "(kak-ts-set-highlighting lang query faces) register highlight query + capture=face map");
        s7_eval_c_string(g_scheme, bootstrap);

        // stock extensions: scheme files shipped with the editor, loaded in
        // sorted order from $KMACS_RUNTIME (dev/test) or <runtime>/scm
        String scm_dir;
        if (const char* env = getenv("KMACS_RUNTIME"))
            scm_dir = env;
        else
            scm_dir = format("{}/scm", runtime_directory());
        if (file_exists(scm_dir))
        {
            // extensions may call kak-exec at load time (hook registration,
            // option declaration); give them an empty context like kak -p
            Context empty_context{Context::EmptyContextFlag{}};
            Context* prev = g_context;
            g_context = &empty_context;
            auto restore = on_scope_end([prev] { g_context = prev; });
            auto files = list_files(scm_dir);
            std::sort(files.begin(), files.end());
            for (auto& file : files)
            {
                if (StringView{file}.length() < 4 or
                    StringView{file}.substr(file.length() - 4) != ".scm")
                    continue;
                String path = format("{}/{}", scm_dir, file);
                if (not s7_load(g_scheme, path.c_str()))
                    fprintf(stderr, "kmacs: failed to load %s\n", path.c_str());
            }
        }
    }
    return g_scheme;
}

// call a scheme function that returns "" on success or an error string;
// non-empty results surface as kak errors
String call_scheme_str(s7_scheme* sc, const char* fn, s7_pointer arglist, Context& context)
{
    s7_int gc_loc = s7_gc_protect(sc, arglist);
    Context* prev = g_context;
    g_context = &context;
    auto restore = on_scope_end([&] { g_context = prev; s7_gc_unprotect_at(sc, gc_loc); });
    s7_pointer res = s7_call(sc, s7_name_to_value(sc, fn), arglist);
    String result{s7_is_string(res) ? s7_string(res) : ""};
    if (not result.empty())
    {
        write_to_debug_buffer(format("s7: {}", result));
        throw runtime_error{result};
    }
    return result;
}

}

String scheme_eval(StringView expr, Context& context)
{
    s7_scheme* sc = scheme_instance();
    Context* prev = g_context;
    g_context = &context;
    auto restore = on_scope_end([prev] { g_context = prev; });
    // route through the client-aware evaluator: a client with an assigned
    // capability profile is confined; unassigned clients keep full power
    s7_pointer res = s7_call(sc, s7_name_to_value(sc, "kmacs--eval-current-client"),
                             s7_list(sc, 1, make_str(sc, expr)));
    return String{s7_string(res)};
}

void register_scheme_commands()
{
    CommandManager::instance().register_command(
        "s7",
        [](const ParametersParser& parser, Context& context, const ShellContext&)
        {
            String result = scheme_eval(parser[0], context);
            write_to_debug_buffer(format("s7: {}", result));
            if (context.has_client())
                context.print_status({result, context.faces()["StatusLine"]});
        },
        "s7 <expr>: evaluate a scheme expression in the embedded interpreter",
        ParameterDesc{ {}, ParameterDesc::Flags::None, 1, 1 });

    CommandManager::instance().register_command(
        "kmacs-hook-run",
        [](const ParametersParser& parser, Context& context, const ShellContext&)
        {
            s7_scheme* sc = scheme_instance();
            String param;
            for (size_t i = 1; i < parser.positional_count(); ++i)
            {
                if (i > 1) param += " ";
                param += parser[i];
            }
            call_scheme_str(sc, "kmacs--run-hook",
                            s7_list(sc, 2, s7_make_integer(sc, str_to_int(parser[0])),
                                    make_str(sc, param)),
                            context);
        },
        "kmacs-hook-run <id> <param>...: internal, dispatch a hook to scheme",
        ParameterDesc{ {}, ParameterDesc::Flags::None, 1, (size_t)-1 });

    // the tree-sitter highlighter type: addable anywhere highlighters go
    // (window/buffer/global scope), configured by (kak-ts-set-highlighting)
    HighlighterRegistry::instance().insert({
        "tree-sitter",
        { create_ts_highlighter, &ts_highlighter_desc } });

    // eager init: the bootstrap also registers scheme-defined commands
    // (kmacs-tools), which must exist before the first wire request
    scheme_instance();
}

}
