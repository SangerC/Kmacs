#ifndef scheme_hh_INCLUDED
#define scheme_hh_INCLUDED

#include "string.hh"

namespace Kakoune
{

class Context;

// Evaluate a scheme expression in the embedded s7 interpreter. The
// interpreter is session-lived: definitions persist across calls. Errors
// are returned as strings, never thrown.
String scheme_eval(StringView expr, Context& context);

void register_scheme_commands();

}

#endif // scheme_hh_INCLUDED
