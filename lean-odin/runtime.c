#include <lean/lean.h>
#include <pthread.h>
#include <stdatomic.h>

extern lean_object *RAVEN_MODULE(uint8_t);
extern void lean_initialize(void);
extern void lean_io_mark_end_initialization(void);

// 0 = not initialized, 1 = initialized, -1 = initialization failed.
static atomic_int raven_status = 0;
static pthread_once_t raven_once = PTHREAD_ONCE_INIT;

static void raven_initialize_once(void) {
    lean_initialize();
    lean_object *result = RAVEN_MODULE(1);
    int ok = lean_io_result_is_ok(result);
    if (!ok) lean_io_result_show_error(result);
    lean_dec(result);
    if (ok) lean_io_mark_end_initialization();
    atomic_store(&raven_status, ok ? 1 : -1);
}

// Initializes the Lean runtime and the verified module exactly once per
// process. Repeated and concurrent calls return the cached result without
// re-running initialization. Returns 1 on success and 0 on failure.
// Exports must only be called from threads that Lean knows about; the thread
// that called raven_initialize qualifies, others are unsupported.
//
// The symbols carry the library name (RAVEN_LIB, set by raven-lean build) so
// that several verified libraries can be linked into one process, each with
// its own state: raven_initialize_<lib>, raven_is_initialized_<lib>. The
// generated Odin bindings expose them as raven_initialize and
// raven_is_initialized inside each binding package.
#define RAVEN_CAT2(a, b) a##b
#define RAVEN_CAT(a, b) RAVEN_CAT2(a, b)

int RAVEN_CAT(raven_initialize_, RAVEN_LIB)(void) {
    pthread_once(&raven_once, raven_initialize_once);
    return atomic_load(&raven_status) == 1;
}

// 1 once raven_initialize has succeeded for this library, otherwise 0.
// Generated Odin wrappers check this before every call into Lean.
int RAVEN_CAT(raven_is_initialized_, RAVEN_LIB)(void) {
    return atomic_load(&raven_status) == 1;
}
