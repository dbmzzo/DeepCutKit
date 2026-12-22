// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#ifndef DEEPCUT_CCURLFETCH_H
#define DEEPCUT_CCURLFETCH_H

#include <stddef.h>

// One GET by libcurl, held to a speed as curl holds it: by reading the connection no
// faster, so the server slows down. Swift can't call curl's variadic setters, hence this.

// Takes a piece of a 2xx body. Returns `count` to go on, anything else to stop the fetch.
typedef size_t (*deepcut_fetch_write)(const char *bytes, size_t count, void *context);
// Asked as the fetch runs. Returns nonzero to stop it.
typedef int (*deepcut_fetch_stop)(void *context);

typedef struct {
    // curl's own result: 0 when the request ran to its end, whatever the status.
    int code;
    // The HTTP status of the answer, or 0 where there was none.
    long status;
} deepcut_fetch_result;

// Fetches `url` without following a redirect. Only a 2xx answer's body reaches `write`;
// any other body is read and dropped. A body declared or found longer than `max_bytes`
// ends the fetch (curl's code 63). `bytes_per_second` of 0 is no cap. A transfer that
// averages under `slowest_bytes_per_second` for `slowest_seconds` ends it (code 28): a
// silence, or a trickle.
// Where a 3xx answer points, made absolute, is written to `redirect` (of `redirect_size`
// bytes, ended with a zero); empty where it points nowhere or doesn't fit.
deepcut_fetch_result deepcut_fetch(
    const char *url, const char *user_agent, long long bytes_per_second, long long max_bytes,
    long long slowest_bytes_per_second, long slowest_seconds, deepcut_fetch_write write, deepcut_fetch_stop stop, void *context,
    char *redirect, size_t redirect_size);

// curl's words for one of its codes.
const char *deepcut_fetch_message(int code);

#endif
