// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

#include "CCurlFetch.h"

#include <curl/curl.h>
#include <pthread.h>
#include <string.h>

typedef struct {
    CURL *handle;
    deepcut_fetch_write write;
    deepcut_fetch_stop stop;
    void *context;
} fetch_state;

static pthread_once_t once = PTHREAD_ONCE_INIT;

static void start_curl(void) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
}

static size_t take(char *bytes, size_t size, size_t count, void *raw) {
    fetch_state *state = raw;
    size_t total = size * count;
    long status = 0;
    curl_easy_getinfo(state->handle, CURLINFO_RESPONSE_CODE, &status);
    // A redirect's or a refusal's page is no part of the file.
    if (status < 200 || status >= 300) {
        return total;
    }
    return state->write(bytes, total, state->context) == total ? total : 0;
}

static int progress(void *raw, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow) {
    fetch_state *state = raw;
    (void)dltotal; (void)dlnow; (void)ultotal; (void)ulnow;
    return state->stop(state->context);
}

deepcut_fetch_result deepcut_fetch(
    const char *url, const char *user_agent, long long bytes_per_second, long long max_bytes,
    long long slowest_bytes_per_second, long slowest_seconds, deepcut_fetch_write write, deepcut_fetch_stop stop, void *context,
    char *redirect, size_t redirect_size) {
    deepcut_fetch_result result;
    memset(&result, 0, sizeof result);
    if (redirect_size > 0) {
        redirect[0] = 0;
    }
    pthread_once(&once, start_curl);
    CURL *handle = curl_easy_init();
    if (handle == NULL) {
        result.code = CURLE_FAILED_INIT;
        return result;
    }
    fetch_state state = { handle, write, stop, context };
    struct curl_slist *headers = curl_slist_append(NULL, "Accept-Encoding: identity");

    curl_easy_setopt(handle, CURLOPT_URL, url);
    curl_easy_setopt(handle, CURLOPT_USERAGENT, user_agent);
    curl_easy_setopt(handle, CURLOPT_HTTPHEADER, headers);
    curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(handle, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT, 30L);
    curl_easy_setopt(handle, CURLOPT_LOW_SPEED_LIMIT, (long)(slowest_bytes_per_second > 0 ? slowest_bytes_per_second : 1));
    curl_easy_setopt(handle, CURLOPT_LOW_SPEED_TIME, slowest_seconds);
    curl_easy_setopt(handle, CURLOPT_MAXFILESIZE_LARGE, (curl_off_t)max_bytes);
    if (bytes_per_second > 0) {
        curl_easy_setopt(handle, CURLOPT_MAX_RECV_SPEED_LARGE, (curl_off_t)bytes_per_second);
    }
    curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, take);
    curl_easy_setopt(handle, CURLOPT_WRITEDATA, &state);
    curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, progress);
    curl_easy_setopt(handle, CURLOPT_XFERINFODATA, &state);

    result.code = (int)curl_easy_perform(handle);
    curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &result.status);
    char *target = NULL;
    if (curl_easy_getinfo(handle, CURLINFO_REDIRECT_URL, &target) == CURLE_OK && target != NULL
        && strlen(target) < redirect_size) {
        strcpy(redirect, target);
    }
    curl_slist_free_all(headers);
    curl_easy_cleanup(handle);
    return result;
}

const char *deepcut_fetch_message(int code) {
    return curl_easy_strerror((CURLcode)code);
}
