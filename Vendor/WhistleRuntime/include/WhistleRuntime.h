#ifndef VAPOR_WHISTLE_RUNTIME_H
#define VAPOR_WHISTLE_RUNTIME_H

#include <stddef.h>
#include <stdint.h>

// The caller serializes operations on a session. The model is copied at creation.
typedef struct VaporWhistleSession VaporWhistleSession;
VaporWhistleSession *vapor_whistle_create(const uint8_t *model, size_t bytes);
void vapor_whistle_destroy(VaporWhistleSession *session);

// Returns the number of UTF-8 JSON bytes written, or -1 on failure.
int vapor_whistle_transcribe(VaporWhistleSession *session, const float *samples,
                             size_t count, uint8_t *json, size_t capacity);
int vapor_whistle_decode(VaporWhistleSession *session, const float *samples,
                         size_t count, int word_timings, uint8_t *json, size_t capacity);
#endif
