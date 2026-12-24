#ifndef IPASCORE_H
#define IPASCORE_H
#include <stdint.h>

/// Progress/event callback: JSON text, valid only during the call.
typedef void (*ipas_event_cb)(void *ctx, const char *json);

/// Runs a command (blocking). Returns JSON ({"ok":true,...} or {"ok":false,"error":"..."});
/// free with ipas_free.
char *ipas_call(const char *cmd, const char *args_json, ipas_event_cb cb, void *ctx);

/// Hands a PIN to a running "manualpair" job.
void ipas_set_pin(const char *job, const char *pin);

/// Cancels a running job (accept / manualpair / install) as far as possible.
void ipas_cancel(const char *job);

void ipas_free(char *s);

#endif
