/*
 * win_translate.c
 *
 * Credential Manager storage for translation API keys, WinHTTP requests
 * for the shared translation module, and WIC JPEG/base64 encoding for
 * multimodal requests.
 */

#define COBJMACROS
#include "win_platform.h"
#include "win_labels.h"
#include <math.h>
#include <objbase.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wincred.h>
#include <wincodec.h>
#include <winhttp.h>

/* Local GUID copies keep the binary independent of windowscodecs/uuid libs. */
static const GUID kClsidWicFactory = {
    0xcacaf262, 0x9370, 0x4615, { 0xa1, 0x3b, 0x9f, 0x55, 0x39, 0xda, 0x4c, 0x0a }
};
static const GUID kIidWicFactory = {
    0xec5ec8a9, 0xc395, 0x4314, { 0x9c, 0x77, 0x54, 0xd7, 0xa9, 0x35, 0xff, 0x70 }
};
static const GUID kFmtJpeg = {
    0x19e4a5aa, 0x5662, 0x4fc5, { 0xa0, 0xc0, 0x17, 0x58, 0x02, 0x8e, 0x10, 0x57 }
};
static const GUID kPix32Bgra = {
    0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0f }
};
static const GUID kPix24Bgr = {
    0x6fddc324, 0x4e03, 0x4bfe, { 0xb1, 0x85, 0x3d, 0x77, 0x76, 0x8d, 0xc9, 0x0c }
};

static const wchar_t kTranslateTargetOpenAI[] = L"io.github.mrtangluyao.sniplite-next.translate:api-key";
static const wchar_t kTranslateTargetDeepL[] = L"io.github.mrtangluyao.sniplite-next.translate:api-key-deepl";

static char *cached_key[2];
static size_t cached_key_len[2];
static bool keys_loaded[2];

static int translate_provider(void) {
    return snip_core_translate_provider() == 1 ? 1 : 0;
}

static const wchar_t *credential_target(int provider) {
    return provider ? kTranslateTargetDeepL : kTranslateTargetOpenAI;
}

static void clear_cached_key(int provider) {
    free(cached_key[provider]);
    cached_key[provider] = NULL;
    cached_key_len[provider] = 0;
}

static void load_key(int provider) {
    if (keys_loaded[provider]) return;
    keys_loaded[provider] = true;
    CREDENTIALW *cred = NULL;
    if (!CredReadW(credential_target(provider), CRED_TYPE_GENERIC, 0, &cred) || !cred) return;
    if (cred->CredentialBlob && cred->CredentialBlobSize > 0) {
        size_t len = cred->CredentialBlobSize;
        char *copy = (char *)malloc(len + 1);
        if (copy) {
            memcpy(copy, cred->CredentialBlob, len);
            copy[len] = 0;
            cached_key[provider] = copy;
            cached_key_len[provider] = len;
        }
    }
    CredFree(cred);
}

bool win_translate_has_key(void) {
    int provider = translate_provider();
    load_key(provider);
    return cached_key_len[provider] > 0;
}

bool win_translate_save_key(const char *text_utf8, size_t len) {
    int provider = translate_provider();
    const wchar_t *target = credential_target(provider);
    if (!text_utf8 || len == 0) {
        CredDeleteW(target, CRED_TYPE_GENERIC, 0);
        clear_cached_key(provider);
        keys_loaded[provider] = true;
        snip_core_set_translate_key_state(false);
        return true;
    }
    if (len > 2560) return false;
    char *copy = (char *)malloc(len + 1);
    if (!copy) return false;
    memcpy(copy, text_utf8, len);
    copy[len] = 0;
    CREDENTIALW cred;
    memset(&cred, 0, sizeof(cred));
    cred.Type = CRED_TYPE_GENERIC;
    cred.TargetName = (LPWSTR)target;
    cred.UserName = L"api-key";
    cred.CredentialBlobSize = (DWORD)len;
    cred.CredentialBlob = (LPBYTE)copy;
    cred.Persist = CRED_PERSIST_LOCAL_MACHINE;
    if (!CredWriteW(&cred, 0)) {
        free(copy);
        return false;
    }
    clear_cached_key(provider);
    cached_key[provider] = copy;
    cached_key_len[provider] = len;
    keys_loaded[provider] = true;
    snip_core_set_translate_key_state(true);
    return true;
}

static char *copy_bytes(const char *data, size_t len) {
    char *out = (char *)malloc(len + 1);
    if (!out) return NULL;
    if (len) memcpy(out, data, len);
    out[len] = 0;
    return out;
}

static size_t trim_ascii(const char *src, size_t len, const char **out) {
    size_t start = 0;
    while (start < len && (src[start] == ' ' || src[start] == '\t' || src[start] == '\r' || src[start] == '\n')) start++;
    size_t end = len;
    while (end > start && (src[end - 1] == ' ' || src[end - 1] == '\t' || src[end - 1] == '\r' || src[end - 1] == '\n')) end--;
    *out = src + start;
    return end - start;
}

static bool url_valid(const char *url, size_t len) {
    const char *trimmed = NULL;
    size_t n = trim_ascii(url ? url : "", len, &trimmed);
    if (n == 0 || n > 1024) return false;
    wchar_t wurl[1200];
    int wlen = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, trimmed, (int)n, wurl, (int)ARRAYSIZE(wurl) - 1);
    if (wlen <= 0) return false;
    wurl[wlen] = 0;
    wchar_t host[256], path[1024], extra[512];
    URL_COMPONENTS uc;
    memset(&uc, 0, sizeof(uc));
    uc.dwStructSize = sizeof(uc);
    uc.lpszHostName = host;
    uc.dwHostNameLength = ARRAYSIZE(host);
    uc.lpszUrlPath = path;
    uc.dwUrlPathLength = ARRAYSIZE(path);
    uc.lpszExtraInfo = extra;
    uc.dwExtraInfoLength = ARRAYSIZE(extra);
    if (!WinHttpCrackUrl(wurl, 0, 0, &uc)) return false;
    return (uc.nScheme == INTERNET_SCHEME_HTTPS || uc.nScheme == INTERNET_SCHEME_HTTP) &&
           uc.dwHostNameLength > 0 && host[0] != 0;
}

typedef struct {
    HWND daemon;
    char *url;
    char *body;
    size_t body_len;
    char *key;
    size_t key_len;
    int provider;
    snip_translate_callback_t callback;
    void *user_data;
    char *response;
    size_t response_len;
    char *error;
    size_t error_len;
    bool ok;
} translate_http_job_t;

static void set_error(translate_http_job_t *job, const char *text) {
    free(job->error);
    job->error = copy_bytes(text ? text : "", text ? strlen(text) : 0);
    job->error_len = job->error ? strlen(job->error) : 0;
}

static void set_win_error(translate_http_job_t *job, DWORD code) {
    if (job->error) return;
    wchar_t *wide = NULL;
    DWORD n = FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM |
                                 FORMAT_MESSAGE_IGNORE_INSERTS,
                             NULL, code, 0, (LPWSTR)&wide, 0, NULL);
    if (n && wide) {
        while (n > 0 && (wide[n - 1] == L'\r' || wide[n - 1] == L'\n' || wide[n - 1] == L' ')) n--;
        wide[n] = 0;
        int bytes = WideCharToMultiByte(CP_UTF8, 0, wide, (int)n, NULL, 0, NULL, NULL);
        if (bytes > 0) {
            char *utf8 = (char *)malloc((size_t)bytes + 1);
            if (utf8) {
                WideCharToMultiByte(CP_UTF8, 0, wide, (int)n, utf8, bytes, NULL, NULL);
                utf8[bytes] = 0;
                set_error(job, utf8);
                free(utf8);
            }
        }
    }
    if (wide) LocalFree(wide);
    if (!job->error) {
        char fallback[48];
        snprintf(fallback, sizeof(fallback), "network error (%lu)", (unsigned long)code);
        set_error(job, fallback);
    }
}

static void set_http_error(translate_http_job_t *job, DWORD status, const char *body, size_t len) {
    char detail[160];
    size_t dn = 0;
    const char *message = NULL;
    if (body && len) {
        message = strstr(body, "\"message\"");
        if (message) {
            message += 9;
            while (*message == ' ' || *message == '\t' || *message == '\r' || *message == '\n' || *message == ':') message++;
            if (*message == '"') message++;
            else message = NULL;
        }
    }
    if (message) {
        while (*message && *message != '"' && dn + 1 < sizeof(detail)) {
            if (*message == '\\' && message[1]) message++;
            detail[dn++] = *message++;
        }
    } else if (body && len) {
        for (size_t i = 0; i < len && dn + 1 < sizeof(detail); i++) {
            char c = body[i];
            if (c == '\r' || c == '\n' || c == '\t') c = ' ';
            detail[dn++] = c;
        }
        while (dn > 0 && detail[dn - 1] == ' ') dn--;
    }
    detail[dn] = 0;
    if (dn > 120) detail[120] = 0;
    char combined[200];
    if (detail[0]) snprintf(combined, sizeof(combined), "HTTP %lu %s", (unsigned long)status, detail);
    else snprintf(combined, sizeof(combined), "HTTP %lu", (unsigned long)status);
    set_error(job, combined);
}

static void free_job(translate_http_job_t *job) {
    if (!job) return;
    free(job->url);
    free(job->body);
    free(job->key);
    free(job->response);
    free(job->error);
    free(job);
}

static void perform_http_request(translate_http_job_t *job) {
    HINTERNET session = NULL, connect = NULL, request = NULL;
    wchar_t *headers = NULL, *wkey = NULL;
    DWORD last_error = 0;
    bool read_ok = true;
    wchar_t wurl[1200], host[256], path[1024], extra[512], target_path[1600];
    URL_COMPONENTS uc;

    int wlen = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, job->url, -1, wurl, (int)ARRAYSIZE(wurl));
    if (wlen <= 0) {
        set_error(job, "Invalid API URL");
        return;
    }
    memset(&uc, 0, sizeof(uc));
    uc.dwStructSize = sizeof(uc);
    uc.lpszHostName = host;
    uc.dwHostNameLength = ARRAYSIZE(host);
    uc.lpszUrlPath = path;
    uc.dwUrlPathLength = ARRAYSIZE(path);
    uc.lpszExtraInfo = extra;
    uc.dwExtraInfoLength = ARRAYSIZE(extra);
    if (!WinHttpCrackUrl(wurl, 0, 0, &uc) ||
        (uc.nScheme != INTERNET_SCHEME_HTTPS && uc.nScheme != INTERNET_SCHEME_HTTP) ||
        uc.dwHostNameLength == 0 || uc.dwHostNameLength >= ARRAYSIZE(host) ||
        uc.dwUrlPathLength >= ARRAYSIZE(path) || uc.dwExtraInfoLength >= ARRAYSIZE(extra)) {
        set_error(job, "Invalid API URL");
        return;
    }
    host[uc.dwHostNameLength] = 0;
    path[uc.dwUrlPathLength] = 0;
    extra[uc.dwExtraInfoLength] = 0;
    lstrcpynW(target_path, path[0] ? path : L"/", ARRAYSIZE(target_path));
    if (extra[0]) {
        if ((size_t)lstrlenW(target_path) + (size_t)lstrlenW(extra) + 1 >= ARRAYSIZE(target_path)) {
            set_error(job, "Invalid API URL");
            return;
        }
        lstrcatW(target_path, extra);
    }

    session = WinHttpOpen(L"sniplite/2.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY,
                          WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session)
        session = WinHttpOpen(L"sniplite/2.0", WINHTTP_ACCESS_TYPE_DEFAULT_PROXY,
                              WINHTTP_NO_PROXY_NAME, WINHTTP_NO_PROXY_BYPASS, 0);
    if (!session) {
        last_error = GetLastError();
        goto fail;
    }
    WinHttpSetTimeouts(session, 15000, 15000, 30000, 60000);

    connect = WinHttpConnect(session, host, uc.nPort, 0);
    if (!connect) {
        last_error = GetLastError();
        goto fail;
    }
    request = WinHttpOpenRequest(connect, L"POST", target_path, NULL, WINHTTP_NO_REFERER,
                                 WINHTTP_DEFAULT_ACCEPT_TYPES,
                                 uc.nScheme == INTERNET_SCHEME_HTTPS ? WINHTTP_FLAG_SECURE : 0);
    if (!request) {
        last_error = GetLastError();
        goto fail;
    }

    size_t header_cap = 96;
    int key_wlen = 0;
    if (job->key && job->key_len > 0) {
        key_wlen = MultiByteToWideChar(CP_UTF8, 0, job->key, (int)job->key_len, NULL, 0);
        if (key_wlen > 0) {
            wkey = (wchar_t *)malloc(((size_t)key_wlen + 1) * sizeof(wchar_t));
            if (!wkey) {
                set_error(job, "Out of memory");
                goto cleanup;
            }
            MultiByteToWideChar(CP_UTF8, 0, job->key, (int)job->key_len, wkey, key_wlen);
            wkey[key_wlen] = 0;
            header_cap += (size_t)key_wlen + 48;
        } else {
            set_error(job, "Invalid API key");
            goto cleanup;
        }
    }
    headers = (wchar_t *)malloc(header_cap * sizeof(wchar_t));
    if (!headers) {
        set_error(job, "Out of memory");
        goto cleanup;
    }
    lstrcpyW(headers, L"Content-Type: application/json\r\nAccept: application/json\r\n");
    if (wkey) {
        lstrcatW(headers, L"Authorization: ");
        lstrcatW(headers, job->provider ? L"DeepL-Auth-Key " : L"Bearer ");
        lstrcatW(headers, wkey);
        lstrcatW(headers, L"\r\n");
    }
    if (!WinHttpAddRequestHeaders(request, headers, (DWORD)-1,
                                  WINHTTP_ADDREQ_FLAG_ADD | WINHTTP_ADDREQ_FLAG_REPLACE)) {
        last_error = GetLastError();
        goto fail;
    }

    if (job->body_len > MAXDWORD) {
        set_error(job, "Request too large");
        goto cleanup;
    }
    if (!WinHttpSendRequest(request, WINHTTP_NO_ADDITIONAL_HEADERS, 0, job->body,
                            (DWORD)job->body_len, (DWORD)job->body_len, 0)) {
        last_error = GetLastError();
        goto fail;
    }
    if (!WinHttpReceiveResponse(request, NULL)) {
        last_error = GetLastError();
        goto fail;
    }

    DWORD status = 0;
    DWORD status_size = sizeof(status);
    if (!WinHttpQueryHeaders(request, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
                             WINHTTP_HEADER_NAME_BY_INDEX, &status, &status_size, WINHTTP_NO_HEADER_INDEX)) {
        last_error = GetLastError();
        goto fail;
    }

    for (;;) {
        DWORD available = 0;
        if (!WinHttpQueryDataAvailable(request, &available)) {
            read_ok = false;
            last_error = GetLastError();
            break;
        }
        if (available == 0) break;
        if (job->response_len + available > 8u * 1024u * 1024u) {
            read_ok = false;
            set_error(job, "Response too large");
            break;
        }
        char *grown = (char *)realloc(job->response, job->response_len + available + 1);
        if (!grown) {
            read_ok = false;
            set_error(job, "Out of memory");
            break;
        }
        job->response = grown;
        DWORD got = 0;
        if (!WinHttpReadData(request, job->response + job->response_len, available, &got) || got == 0) {
            read_ok = false;
            last_error = GetLastError();
            break;
        }
        job->response_len += got;
        job->response[job->response_len] = 0;
    }
    if (!read_ok) {
        if (!job->error) set_win_error(job, last_error);
        goto cleanup;
    }
    if (status < 200 || status >= 300) {
        set_http_error(job, status, job->response, job->response_len);
        goto cleanup;
    }
    if (!job->response) job->response = copy_bytes("", 0);
    job->ok = job->response != NULL;

cleanup:
    free(headers);
    free(wkey);
    if (request) WinHttpCloseHandle(request);
    if (connect) WinHttpCloseHandle(connect);
    if (session) WinHttpCloseHandle(session);
    return;

fail:
    set_win_error(job, last_error);
    goto cleanup;
}

static DWORD WINAPI translate_worker(LPVOID arg) {
    translate_http_job_t *job = (translate_http_job_t *)arg;
    perform_http_request(job);
    if (!PostMessageW(job->daemon, WM_TRANSLATE_DONE, 0, (LPARAM)job)) free_job(job);
    return 0;
}

void win_translate_complete(void *ptr) {
    translate_http_job_t *job = (translate_http_job_t *)ptr;
    if (!job) return;
    if (job->callback) {
        job->callback(job->ok,
                      job->response ? job->response : "",
                      job->response_len,
                      job->error ? job->error : "",
                      job->error_len,
                      job->user_data);
    }
    free_job(job);
}

bool win_translate_request(void *ctx,
                           const char *url_utf8,
                           size_t url_len,
                           const char *body_utf8,
                           size_t body_len,
                           const char *api_key_utf8,
                           size_t api_key_len,
                           snip_translate_callback_t callback,
                           void *user_data) {
    win_context_t *win = (win_context_t *)ctx;
    if (!callback || !url_utf8 || !body_utf8 || !win || !win->daemon_hwnd) return false;
    if (!url_valid(url_utf8, url_len)) return false;
    translate_http_job_t *job = (translate_http_job_t *)calloc(1, sizeof(*job));
    if (!job) return false;
    const char *trimmed = NULL;
    size_t trimmed_len = trim_ascii(url_utf8, url_len, &trimmed);
    job->url = copy_bytes(trimmed, trimmed_len);
    job->body = copy_bytes(body_utf8, body_len);
    job->body_len = body_len;
    job->provider = translate_provider();
    bool key_missing = false;
    if (api_key_utf8 && api_key_len > 0) {
        job->key = copy_bytes(api_key_utf8, api_key_len);
        job->key_len = api_key_len;
        key_missing = job->key == NULL;
    } else {
        int provider = job->provider;
        load_key(provider);
        if (cached_key[provider] && cached_key_len[provider] > 0) {
            job->key = copy_bytes(cached_key[provider], cached_key_len[provider]);
            job->key_len = cached_key_len[provider];
            key_missing = job->key == NULL;
        }
    }
    if (!job->url || !job->body || key_missing) {
        free_job(job);
        return false;
    }
    job->daemon = win->daemon_hwnd;
    job->callback = callback;
    job->user_data = user_data;
    HANDLE thread = CreateThread(NULL, 0, translate_worker, job, 0, NULL);
    if (!thread) {
        free_job(job);
        return false;
    }
    CloseHandle(thread);
    return true;
}

static unsigned translate_test_generation;

static void translate_test_callback(bool ok,
                                    const char *response,
                                    size_t response_len,
                                    const char *error,
                                    size_t error_len,
                                    void *user_data) {
    (void)response;
    (void)response_len;
    unsigned *token = (unsigned *)user_data;
    bool current = token && *token == translate_test_generation;
    free(token);
    if (!current) return;
    win_label_t label;
    if (ok) {
        win_notice(win_label(label, WL_CONNECTION_OK), 1800);
        return;
    }
    const wchar_t *base = win_label(label, WL_CONNECTION_FAILED);
    wchar_t msg[512];
    lstrcpynW(msg, base, ARRAYSIZE(msg));
    if (error && error_len) {
        wchar_t detail[180];
        int n = MultiByteToWideChar(CP_UTF8, 0, error, (int)(error_len > 140 ? 140 : error_len),
                                    detail, ARRAYSIZE(detail) - 1);
        if (n > 0) {
            detail[n] = 0;
            if ((size_t)lstrlenW(msg) + (size_t)n + 4 < ARRAYSIZE(msg)) {
                lstrcatW(msg, L" — ");
                lstrcatW(msg, detail);
            }
        }
    }
    win_notice(msg, 2600);
}

typedef struct {
    char *buf;
    size_t cap;
    size_t len;
    bool ok;
} text_builder_t;

static void tb_init(text_builder_t *b, char *buf, size_t cap) {
    b->buf = buf;
    b->cap = cap;
    b->len = 0;
    b->ok = cap > 0;
    if (b->ok) buf[0] = 0;
}

static void tb_append(text_builder_t *b, const char *text) {
    if (!b->ok) return;
    size_t n = strlen(text);
    if (b->len + n + 1 > b->cap) {
        b->ok = false;
        return;
    }
    memcpy(b->buf + b->len, text, n);
    b->len += n;
    b->buf[b->len] = 0;
}

static void tb_json_string(text_builder_t *b, const char *text) {
    static const char hex[] = "0123456789abcdef";
    tb_append(b, "\"");
    for (const unsigned char *p = (const unsigned char *)text; *p && b->ok; p++) {
        unsigned char c = *p;
        if (c == '"') tb_append(b, "\\\"");
        else if (c == '\\') tb_append(b, "\\\\");
        else if (c == '\n') tb_append(b, "\\n");
        else if (c == '\r') tb_append(b, "\\r");
        else if (c == '\t') tb_append(b, "\\t");
        else if (c < 0x20) {
            char esc[7] = { '\\', 'u', '0', '0', hex[c >> 4], hex[c & 15], 0 };
            tb_append(b, esc);
        } else {
            if (b->len + 2 > b->cap) {
                b->ok = false;
                break;
            }
            b->buf[b->len++] = (char)c;
            b->buf[b->len] = 0;
        }
    }
    tb_append(b, "\"");
}

void win_translate_test(void *ctx) {
    BOOL deepl = snip_core_translate_provider() == 1;
    const char *base_raw = snip_core_translate_base_url();
    const char *model_raw = snip_core_translate_model();
    const char *base = NULL, *model = NULL;
    size_t base_len = trim_ascii(base_raw ? base_raw : "", base_raw ? strlen(base_raw) : 0, &base);
    size_t model_len = trim_ascii(model_raw ? model_raw : "", model_raw ? strlen(model_raw) : 0, &model);
    win_label_t label;
    if (base_len == 0 || base_len >= 400 || (!deepl && model_len == 0)) {
        win_notice(win_label(label, WL_CONNECTION_FAILED), 2200);
        return;
    }
    char url[512];
    if (deepl) {
        memcpy(url, base, base_len);
        url[base_len] = 0;
    } else {
        size_t n = base_len;
        while (n > 0 && base[n - 1] == '/') n--;
        if (n + 32 >= sizeof(url)) {
            win_notice(win_label(label, WL_INVALID_API_URL), 2200);
            return;
        }
        memcpy(url, base, n);
        url[n] = 0;
        const char *suffix = "/chat/completions";
        if (!(n >= strlen(suffix) && !memcmp(url + n - strlen(suffix), suffix, strlen(suffix))))
            lstrcatA(url, suffix);
    }

    char body[4096];
    text_builder_t sb;
    tb_init(&sb, body, sizeof(body));
    if (deepl) {
        const char *target_raw = snip_core_translate_deepl_target();
        char target[128];
        lstrcpynA(target, target_raw ? target_raw : "EN-US", sizeof(target));
        tb_append(&sb, "{\"text\":[\"Hello\"],\"target_lang\":");
        tb_json_string(&sb, target);
        tb_append(&sb, ",\"split_sentences\":\"0\"}");
    } else {
        char model_buf[160], target_buf[160], user_buf[512];
        memcpy(model_buf, model, model_len < sizeof(model_buf) - 1 ? model_len : sizeof(model_buf) - 1);
        model_buf[model_len < sizeof(model_buf) - 1 ? model_len : sizeof(model_buf) - 1] = 0;
        const char *target_raw = snip_core_translate_target_prompt();
        lstrcpynA(target_buf, target_raw ? target_raw : "English", sizeof(target_buf));
        snprintf(user_buf, sizeof(user_buf), "Target language: %s\nLines:\n[\"Hello\"]", target_buf);
        tb_append(&sb, "{\"model\":");
        tb_json_string(&sb, model_buf);
        tb_append(&sb, ",\"temperature\":0,\"messages\":[{\"role\":\"system\",\"content\":");
        tb_json_string(&sb, "You are a translation engine. Reply with JSON only: {\"translations\":[\"...\"]}");
        tb_append(&sb, "},{\"role\":\"user\",\"content\":");
        tb_json_string(&sb, user_buf);
        tb_append(&sb, "}]}");
    }
    if (!sb.ok) {
        win_notice(win_label(label, WL_CONNECTION_FAILED), 2200);
        return;
    }
    unsigned generation = ++translate_test_generation;
    unsigned *token = (unsigned *)malloc(sizeof(unsigned));
    if (!token) return;
    *token = generation;
    win_notice(win_label(label, WL_TESTING_CONNECTION), 2000);
    if (!win_translate_request(ctx, url, strlen(url), body, sb.len, "", 0, translate_test_callback, token)) {
        free(token);
        win_notice(win_label(label, WL_INVALID_API_URL), 2200);
    }
}

void win_translate_notify(void *ctx, const char *text_utf8, size_t len) {
    (void)ctx;
    if (!text_utf8 || !len) return;
    wchar_t text[1024];
    size_t cap = len < 1000 ? len : 1000;
    while (cap > 0 && cap < len && ((unsigned char)text_utf8[cap] & 0xc0) == 0x80) cap--;
    int n = MultiByteToWideChar(CP_UTF8, 0, text_utf8, (int)cap, text, ARRAYSIZE(text) - 1);
    if (n <= 0) return;
    text[n] = 0;
    win_notice(text, 2200);
}

void win_translate_settings(void *ctx) {
    if (!ctx) return;
    snip_core_prefs_set_page(10);
    win_settings_show(ctx);
}

static uint32_t *resize_bgra(const uint32_t *px, int w, int h, int stride, int max_side,
                             int *out_w, int *out_h) {
    int ow = w, oh = h;
    if (max_side > 0 && (w > max_side || h > max_side)) {
        double factor = (double)max_side / (double)(w > h ? w : h);
        ow = (int)floor((double)w * factor + 0.5);
        oh = (int)floor((double)h * factor + 0.5);
        if (ow < 1) ow = 1;
        if (oh < 1) oh = 1;
    }
    if ((size_t)ow > SIZE_MAX / 4u / (size_t)oh) return NULL;
    uint32_t *out = (uint32_t *)malloc((size_t)ow * (size_t)oh * 4u);
    if (!out) return NULL;
    if (ow == w && oh == h) {
        for (int y = 0; y < h; y++)
            memcpy(out + (size_t)y * (size_t)ow, px + (size_t)y * (size_t)stride, (size_t)w * 4u);
    } else {
        for (int y = 0; y < oh; y++) {
            double fy = ((double)y + 0.5) * (double)h / (double)oh - 0.5;
            int y0 = (int)floor(fy);
            double ty = fy - (double)y0;
            int y1;
            if (y0 < 0) { y0 = 0; y1 = 0; ty = 0.0; }
            else if (y0 >= h - 1) { y0 = h - 1; y1 = h - 1; ty = 0.0; }
            else y1 = y0 + 1;
            for (int x = 0; x < ow; x++) {
                double fx = ((double)x + 0.5) * (double)w / (double)ow - 0.5;
                int x0 = (int)floor(fx);
                double tx = fx - (double)x0;
                int x1;
                if (x0 < 0) { x0 = 0; x1 = 0; tx = 0.0; }
                else if (x0 >= w - 1) { x0 = w - 1; x1 = w - 1; tx = 0.0; }
                else x1 = x0 + 1;
                uint32_t p00 = px[(size_t)y0 * (size_t)stride + (size_t)x0];
                uint32_t p10 = px[(size_t)y0 * (size_t)stride + (size_t)x1];
                uint32_t p01 = px[(size_t)y1 * (size_t)stride + (size_t)x0];
                uint32_t p11 = px[(size_t)y1 * (size_t)stride + (size_t)x1];
                uint32_t values = 0xff000000u;
                for (int shift = 0; shift <= 16; shift += 8) {
                    double c00 = (double)((p00 >> shift) & 0xffu);
                    double c10 = (double)((p10 >> shift) & 0xffu);
                    double c01 = (double)((p01 >> shift) & 0xffu);
                    double c11 = (double)((p11 >> shift) & 0xffu);
                    double top = c00 + (c10 - c00) * tx;
                    double bottom = c01 + (c11 - c01) * tx;
                    uint32_t value = (uint32_t)(top + (bottom - top) * ty + 0.5);
                    if (value > 255u) value = 255u;
                    values |= value << shift;
                }
                out[(size_t)y * (size_t)ow + (size_t)x] = values;
            }
        }
    }
    *out_w = ow;
    *out_h = oh;
    return out;
}

static char *base64_encode(const unsigned char *data, size_t len, size_t *out_len) {
    static const char table[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    if (len > (SIZE_MAX - 4) / 4 * 3) return NULL;
    size_t n = ((len + 2) / 3) * 4;
    char *out = (char *)malloc(n + 1);
    if (!out) return NULL;
    size_t i = 0, j = 0;
    while (i + 3 <= len) {
        uint32_t v = ((uint32_t)data[i] << 16) | ((uint32_t)data[i + 1] << 8) | data[i + 2];
        out[j++] = table[(v >> 18) & 63];
        out[j++] = table[(v >> 12) & 63];
        out[j++] = table[(v >> 6) & 63];
        out[j++] = table[v & 63];
        i += 3;
    }
    if (i < len) {
        uint32_t v = (uint32_t)data[i] << 16;
        if (i + 1 < len) v |= (uint32_t)data[i + 1] << 8;
        out[j++] = table[(v >> 18) & 63];
        out[j++] = table[(v >> 12) & 63];
        out[j++] = i + 1 < len ? table[(v >> 6) & 63] : '=';
        out[j++] = '=';
    }
    out[j] = 0;
    if (out_len) *out_len = j;
    return out;
}

static bool encode_jpeg_memory(const uint32_t *px, int w, int h, char **out_data, size_t *out_len) {
    *out_data = NULL;
    *out_len = 0;
    HRESULT hr_co = CoInitializeEx(NULL, COINIT_APARTMENTTHREADED);
    IWICImagingFactory *factory = NULL;
    IStream *memstream = NULL;
    IWICStream *wstream = NULL;
    IWICBitmapEncoder *encoder = NULL;
    IWICBitmapFrameEncode *frame = NULL;
    IPropertyBag2 *options = NULL;
    bool ok = false;

    if (SUCCEEDED(CoCreateInstance(&kClsidWicFactory, NULL, CLSCTX_INPROC_SERVER,
                                   &kIidWicFactory, (void **)&factory)) && factory != NULL &&
        SUCCEEDED(CreateStreamOnHGlobal(NULL, TRUE, &memstream)) && memstream != NULL &&
        SUCCEEDED(IWICImagingFactory_CreateStream(factory, &wstream)) && wstream != NULL &&
        SUCCEEDED(IWICStream_InitializeFromIStream(wstream, memstream)) &&
        SUCCEEDED(IWICImagingFactory_CreateEncoder(factory, &kFmtJpeg, NULL, &encoder)) &&
        SUCCEEDED(IWICBitmapEncoder_Initialize(encoder, (IStream *)wstream, WICBitmapEncoderNoCache)) &&
        SUCCEEDED(IWICBitmapEncoder_CreateNewFrame(encoder, &frame, &options)) && frame != NULL) {
        if (options) {
            PROPBAG2 prop;
            memset(&prop, 0, sizeof(prop));
            prop.dwType = PROPBAG2_TYPE_DATA;
            prop.vt = VT_R4;
            prop.pstrName = (LPOLESTR)L"ImageQuality";
            VARIANT value;
            memset(&value, 0, sizeof(value));
            value.vt = VT_R4;
            value.fltVal = 0.72f;
            IPropertyBag2_Write(options, 1, &prop, &value);
        }
        if (SUCCEEDED(IWICBitmapFrameEncode_Initialize(frame, options)) &&
            SUCCEEDED(IWICBitmapFrameEncode_SetSize(frame, (UINT)w, (UINT)h))) {
            WICPixelFormatGUID fmt = kPix24Bgr;
            if (SUCCEEDED(IWICBitmapFrameEncode_SetPixelFormat(frame, &fmt))) {
                HRESULT write = E_FAIL;
                if (IsEqualGUID(&fmt, &kPix32Bgra)) {
                    UINT step = (UINT)w * 4u;
                    write = IWICBitmapFrameEncode_WritePixels(frame, (UINT)h, step, step * (UINT)h, (BYTE *)px);
                } else if (IsEqualGUID(&fmt, &kPix24Bgr)) {
                    BYTE *row = (BYTE *)malloc((size_t)w * 3u);
                    if (row) {
                        for (int y = 0; y < h; y++) {
                            snip_core_bgra_to_bgr24(row, px + (size_t)y * (size_t)w, (size_t)w);
                            write = IWICBitmapFrameEncode_WritePixels(frame, 1, (UINT)w * 3u, (UINT)w * 3u, row);
                            if (FAILED(write)) break;
                        }
                        free(row);
                    }
                }
                ok = SUCCEEDED(write) && SUCCEEDED(IWICBitmapFrameEncode_Commit(frame)) &&
                     SUCCEEDED(IWICBitmapEncoder_Commit(encoder));
            }
        }
        if (ok) {
            STATSTG stat;
            memset(&stat, 0, sizeof(stat));
            HGLOBAL global = NULL;
            if (SUCCEEDED(IStream_Stat(memstream, &stat, STATFLAG_NONAME)) &&
                stat.cbSize.QuadPart > 0 && stat.cbSize.QuadPart <= SIZE_MAX &&
                SUCCEEDED(GetHGlobalFromStream(memstream, &global)) && global) {
                size_t size = (size_t)stat.cbSize.QuadPart;
                const unsigned char *bytes = (const unsigned char *)GlobalLock(global);
                if (bytes) {
                    *out_data = base64_encode(bytes, size, out_len);
                    GlobalUnlock(global);
                }
            }
        }
    }
    if (options) IPropertyBag2_Release(options);
    if (frame) IWICBitmapFrameEncode_Release(frame);
    if (encoder) IWICBitmapEncoder_Release(encoder);
    if (wstream) IWICStream_Release(wstream);
    if (memstream) IStream_Release(memstream);
    if (factory) IWICImagingFactory_Release(factory);
    if (SUCCEEDED(hr_co)) CoUninitialize();
    return *out_data != NULL;
}

char *win_translate_image_base64(void *ctx,
                                 const uint32_t *px,
                                 int32_t w,
                                 int32_t h,
                                 int32_t stride,
                                 int32_t max_side,
                                 size_t *out_len) {
    (void)ctx;
    if (out_len) *out_len = 0;
    if (!px || w <= 0 || h <= 0 || stride < w) return NULL;
    int ow = 0, oh = 0;
    uint32_t *scaled = resize_bgra(px, w, h, stride, max_side, &ow, &oh);
    if (!scaled) return NULL;
    char *encoded = NULL;
    size_t len = 0;
    bool ok = encode_jpeg_memory(scaled, ow, oh, &encoded, &len);
    free(scaled);
    if (!ok) return NULL;
    if (out_len) *out_len = len;
    return encoded;
}

void win_translate_image_free(void *ctx, char *data) {
    (void)ctx;
    free(data);
}
