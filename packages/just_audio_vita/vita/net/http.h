// HTTP/1.1 range GETs over mbedTLS (https) or plain sockets (http), with a
// reusable keep-alive connection. The shape of ABSvita's http.h, minus curl.
#ifndef JAV_HTTP_H
#define JAV_HTTP_H
#include <stdbool.h>
#include <stdint.h>

// Fills `out` with the current "Authorization: ..." header (or ""); refresh != 0
// means the request made with it got a 401.
typedef void (*AuthFn)(char* out, unsigned n, int refresh);

typedef struct HttpConn HttpConn;
HttpConn* http_conn_new(void);
void http_conn_free(HttpConn* c);

// Receives body bytes of a 2xx response. Return 0 to continue, <0 to abort.
typedef int (*HttpSink)(void* ud, const uint8_t* data, uint32_t n);
// Polled during the transfer; nonzero aborts.
typedef int (*HttpAbort)(void* ud);

typedef struct {
  int status;         // HTTP status (0 if none)
  uint64_t total;     // full size from Content-Range / Content-Length (0 unknown)
  uint64_t received;  // body bytes given to the sink
  bool aborted;       // the sink or the abort callback stopped it
  char err[64];       // transport error text ("" on success)
} HttpRangeResult;

// GET url with "Range: bytes=from-to" (to == 0: open-ended; from == 0 && to == 0:
// no Range header). `headers`: NULL-terminated "Name: value" strings, or NULL.
// 0: the transfer completed (check res->status); <0: transport error or abort.
// When from > 0 and the server ignores the Range (200) no body is delivered and
// it returns -1 with status 200.
int http_get_range(HttpConn* conn, const char* url, const char* const* headers, uint64_t from, uint64_t to,
                   HttpSink sink, HttpAbort abort_cb, void* ud, HttpRangeResult* res);


// Splits "Name: value\nName: value" (modified in place) into a NULL-terminated
// array for http_get_range; at most max-1 headers are kept.
void http_headers_split(char* buf, const char** out, int max);

#endif
