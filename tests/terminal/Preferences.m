// The test app loads real iSH preferences and themes without a Linux kernel.
// These hooks normally live in fs/proc/ish.c.
#include "fs/proc/ish.h"

__typeof__(get_all_defaults_keys) get_all_defaults_keys;
__typeof__(get_friendly_name) get_friendly_name;
__typeof__(get_underlying_name) get_underlying_name;
__typeof__(get_user_default) get_user_default;
__typeof__(set_user_default) set_user_default;
__typeof__(remove_user_default) remove_user_default;
__typeof__(get_documents_directory) get_documents_directory;
