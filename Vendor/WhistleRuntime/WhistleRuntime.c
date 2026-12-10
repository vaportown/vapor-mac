#include "WhistleRuntime.h"
#include "engine.h"
#include "wasm-rt-impl.h"
#include "wasm-rt-exceptions.h"
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

// The Cactus 4.2.2 Wasm module names its Emscripten import namespace "a".
// Its JS companion maps the same exports to initialize, load, transcribe, malloc and free.
struct w2c_a { w2c_cactus engine; };
struct VaporWhistleSession { struct w2c_a host; bool ready; };
static pthread_once_t initialized = PTHREAD_ONCE_INIT;
static const unsigned maximum_pages = 8192; // 512 MiB including the model and scratch space.

static uint8_t *guest_bytes(struct w2c_a *host, u32 offset, size_t bytes) {
    wasm_rt_memory_t *memory = w2c_cactus_q(&host->engine);
    if (offset > memory->size || bytes > memory->size - offset) wasm_rt_trap(WASM_RT_TRAP_OOB);
    return memory->data + offset;
}

// The module has no host files, sockets, file descriptors or environment.
void w2c_a_a(struct w2c_a *h, u32 a, u32 b, u32 c) { wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE); }
void w2c_a_e(struct w2c_a *h) { wasm_rt_trap(WASM_RT_TRAP_UNREACHABLE); }
u32 w2c_a_b(struct w2c_a *h, u32 fd) { return 8; }
u32 w2c_a_c(struct w2c_a *h, u32 fd, u32 iov, u32 count, u32 out) { return 8; }
u32 w2c_a_d(struct w2c_a *h, u32 fd, u32 flags, u32 arg) { return -8; }
u32 w2c_a_i(struct w2c_a *h, u32 fd, u32 op, u32 arg) { return -8; }
u32 w2c_a_p(struct w2c_a *h, u32 dir, u32 path, u32 flags, u32 arg) { return -2; }
u32 w2c_a_n(struct w2c_a *h, u32 path) { return -2; }
u32 w2c_a_o(struct w2c_a *h, u32 dir, u32 path, u32 flags) { return -2; }
u32 w2c_a_f(struct w2c_a *h, u32 a, u32 b, u32 c, u32 d, u32 e, u64 f) { return -8; }
u32 w2c_a_g(struct w2c_a *h, u32 fd, u64 offset, u32 whence, u32 out) { return 8; }
u32 w2c_a_h(struct w2c_a *h, u32 fd, u32 iov, u32 len, u32 out) { return 8; }
u32 w2c_a_j(struct w2c_a *h, u32 pointers, u32 buffer) { return 0; }
u32 w2c_a_k(struct w2c_a *h, u32 count, u32 bytes) {
    memset(guest_bytes(h, count, 4), 0, 4);
    memset(guest_bytes(h, bytes, 4), 0, 4);
    return 0;
}

u32 w2c_a_l(struct w2c_a *h, u32 clock, u64 precision, u32 out) {
    struct timespec now;
    if (clock > 1 || clock_gettime(clock ? CLOCK_MONOTONIC : CLOCK_REALTIME, &now)) return 28;
    uint64_t ns = (uint64_t)now.tv_sec * 1000000000 + now.tv_nsec;
    memcpy(guest_bytes(h, out, sizeof(ns)), &ns, sizeof(ns));
    return 0;
}

u32 w2c_a_m(struct w2c_a *h, u32 bytes) {
    wasm_rt_memory_t *memory = w2c_cactus_q(&h->engine);
    uint64_t pages = ((uint64_t)bytes + 65535) / 65536;
    if (pages > maximum_pages) return 0;
    return pages <= memory->pages || wasm_rt_grow_memory(memory, pages - memory->pages) != UINT64_MAX;
}

void vapor_whistle_destroy(VaporWhistleSession *session) {
    if (!session) return;
    wasm2c_cactus_free(&session->host.engine);
    free(session);
}

VaporWhistleSession *vapor_whistle_create(const uint8_t *model, size_t bytes) {
    if (!model || bytes != 16919407) return NULL;
    pthread_once(&initialized, wasm_rt_init);
    VaporWhistleSession *session = calloc(1, sizeof(*session));
    if (!session) return NULL;
    if (wasm_rt_impl_try()) {
        vapor_whistle_destroy(session);
        return NULL;
    }
    w2c_cactus *engine = &session->host.engine;
    wasm2c_cactus_instantiate(engine, &session->host);
    w2c_cactus_q(engine)->max_pages = maximum_pages;
    w2c_cactus_r(engine);
    u32 checkpoint = w2c_cactus_H(engine, (u32)bytes);
    if (checkpoint) {
        memcpy(guest_bytes(&session->host, checkpoint, bytes), model, bytes);
        // The engine can reference the checkpoint throughout the session.
        session->ready = (int32_t)w2c_cactus_A(engine, checkpoint, bytes) >= 0;
    }
    if (session->ready) return session;
    vapor_whistle_destroy(session);
    return NULL;
}

int vapor_whistle_decode(VaporWhistleSession *session, const float *samples,
                         size_t count, int word_timings, uint8_t *json, size_t capacity) {
    if (!session || !session->ready || !samples || !count || count > 480000 ||
        !json || capacity < 2 || capacity > 65536) return -1;
    if (wasm_rt_impl_try()) {
        session->ready = false;
        return -1;
    }
    w2c_cactus *engine = &session->host.engine;
    size_t bytes = count * sizeof(*samples);
    u32 audio = w2c_cactus_H(engine, (u32)bytes);
    u32 output = w2c_cactus_H(engine, (u32)capacity);
    int written = -1;
    if (audio && output) {
        memcpy(guest_bytes(&session->host, audio, bytes), samples, bytes);
        *guest_bytes(&session->host, output, 1) = 0;
        int32_t status = (int32_t)w2c_cactus_y(engine, audio, (u32)count, 0, 0, word_timings != 0, output, (u32)capacity);
        if (status >= 0) {
            const uint8_t *start = guest_bytes(&session->host, output, capacity);
            const uint8_t *end = memchr(start, 0, capacity);
            if (end && end > start) {
                written = (int)(end - start);
                memcpy(json, start, written);
            }
        }
    }
    if (audio) w2c_cactus_G(engine, audio);
    if (output) w2c_cactus_G(engine, output);
    return written;
}

int vapor_whistle_transcribe(VaporWhistleSession *session, const float *samples,
                             size_t count, uint8_t *json, size_t capacity) {
    return vapor_whistle_decode(session, samples, count, 0, json, capacity);
}
