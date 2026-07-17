#include "scheme.hh"

#include "buffer_utils.hh"
#include "command_manager.hh"
#include "context.hh"
#include "display_buffer.hh"
#include "exception.hh"
#include "face_registry.hh"
#include "parameters_parser.hh"
#include "string_utils.hh"
#include "utils.hh"

#include "s7.h"

namespace Kakoune
{

namespace
{

s7_scheme* g_scheme = nullptr;
Context* g_context = nullptr; // context of the eval in flight

// C++ exceptions must not unwind through s7's C frames; convert to s7 errors.
s7_pointer kak_exec(s7_scheme* sc, s7_pointer args)
{
    if (not s7_is_string(s7_car(args)))
        return s7_wrong_type_arg_error(sc, "kak-exec", 1, s7_car(args), "a string");
    if (not g_context)
        return s7_error(sc, s7_make_symbol(sc, "kak-error"),
                        s7_list(sc, 1, s7_make_string(sc, "kak-exec: no active context")));
    try
    {
        CommandManager::instance().execute(s7_string(s7_car(args)), *g_context);
    }
    catch (Kakoune::runtime_error& err)
    {
        StringView what = err.what();
        return s7_error(sc, s7_make_symbol(sc, "kak-error"),
                        s7_list(sc, 1, s7_make_string_with_length(sc, what.data(), (s7_int)(int)what.length())));
    }
    return s7_t(sc);
}

// eval in (rootlet) so definitions persist across invocations; errors come
// back as strings so the caller never sees an interpreter abort
constexpr const char* eval_helper = R"scm(
(define (kmacs--eval-str s)
  (catch #t
    (lambda () (object->string (eval-string s (rootlet))))
    (lambda (type info)
      (string-append "error " (object->string type) ": "
        (catch #t
          (lambda () (apply format #f info))
          (lambda ignored (object->string info)))))))
)scm";

s7_scheme* scheme_instance()
{
    if (not g_scheme)
    {
        g_scheme = s7_init();
        s7_define_function(g_scheme, "kak-exec", kak_exec, 1, 0, false,
                           "(kak-exec cmds) execute kakoune commands in the current context");
        s7_eval_c_string(g_scheme, eval_helper);
    }
    return g_scheme;
}

}

String scheme_eval(StringView expr, Context& context)
{
    s7_scheme* sc = scheme_instance();
    Context* prev = g_context;
    g_context = &context;
    auto restore = on_scope_end([prev] { g_context = prev; });
    s7_pointer res = s7_call(sc, s7_name_to_value(sc, "kmacs--eval-str"),
                             s7_list(sc, 1, s7_make_string_with_length(sc, expr.data(), (s7_int)(int)expr.length())));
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
}

}
