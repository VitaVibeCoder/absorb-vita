#include "http.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>

#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/ssl.h"

#include "osal.h"

// mbedTLS's own socket layer (net_sockets.c) is off; these are its codes.
#define JAV_ERR_RECV_FAILED (-0x004C)
#define JAV_ERR_SEND_FAILED (-0x004E)

enum { kConnectMs = 12000, kIdleMs = 20000, kHeadMax = 8192 };

struct HttpConn {
  int fd;
  int tls;
  int tls_up;
  char host[128];
  int port;
  mbedtls_ssl_context ssl;
  mbedtls_ssl_config conf;
  mbedtls_ctr_drbg_context drbg;
  mbedtls_entropy_context ent;
  HttpAbort ab;
  void* ud;
  uint64_t last_io;
  // bytes read past the end of the last response head, not yet consumed
  uint8_t pend[4096];
  int pend_pos, pend_len;
};

HttpConn* http_conn_new(void) {
  HttpConn* c = calloc(1, sizeof *c);
  if (c) c->fd = -1;
  return c;
}

static void conn_close(HttpConn* c) {
  if (c->tls_up) {
    mbedtls_ssl_free(&c->ssl);
    mbedtls_ssl_config_free(&c->conf);
    mbedtls_ctr_drbg_free(&c->drbg);
    mbedtls_entropy_free(&c->ent);
    c->tls_up = 0;
  }
  if (c->fd >= 0) close(c->fd);
  c->fd = -1;
  c->pend_pos = c->pend_len = 0;
}

void http_conn_free(HttpConn* c) {
  if (!c) return;
  conn_close(c);
  free(c);
}

static int aborted(HttpConn* c) { return c->ab && c->ab(c->ud); }

// Waits for the socket to be readable (or writable); 0 ready, -2 aborted, -4 idle too long.
static int wait_fd(HttpConn* c, int want_write) {
  for (;;) {
    fd_set fds;
    FD_ZERO(&fds);
    FD_SET(c->fd, &fds);
    struct timeval tv = {0, 200 * 1000};
    const int r = select(c->fd + 1, want_write ? NULL : &fds, want_write ? &fds : NULL, NULL, &tv);
    if (r > 0) return 0;
    if (aborted(c)) return -2;
    if (now_ms() - c->last_io > (uint64_t)kIdleMs) return -4;
  }
}

static int bio_send(void* ctx, const unsigned char* buf, size_t len) {
  HttpConn* c = ctx;
  const int r = (int)send(c->fd, buf, len, 0);
  if (r >= 0) return r;
  if (errno == EAGAIN || errno == EWOULDBLOCK) return MBEDTLS_ERR_SSL_WANT_WRITE;
  return JAV_ERR_SEND_FAILED;
}

static int bio_recv(void* ctx, unsigned char* buf, size_t len) {
  HttpConn* c = ctx;
  const int r = (int)recv(c->fd, buf, len, 0);
  if (r > 0) c->last_io = now_ms();
  if (r >= 0) return r;
  if (errno == EAGAIN || errno == EWOULDBLOCK) return MBEDTLS_ERR_SSL_WANT_READ;
  return JAV_ERR_RECV_FAILED;
}

// bytes > 0, 0 closed by the peer, -1 error, -2 aborted, -4 idle timeout
static int conn_recv(HttpConn* c, void* buf, size_t n) {
  if (c->pend_pos < c->pend_len) {
    int k = c->pend_len - c->pend_pos;
    if ((size_t)k > n) k = (int)n;
    memcpy(buf, c->pend + c->pend_pos, (size_t)k);
    c->pend_pos += k;
    return k;
  }
  for (;;) {
    if (aborted(c)) return -2;
    int r;
    if (c->tls) {
      r = mbedtls_ssl_read(&c->ssl, buf, n);
      if (r == MBEDTLS_ERR_SSL_WANT_READ || r == MBEDTLS_ERR_SSL_WANT_WRITE) {
        const int w = wait_fd(c, r == MBEDTLS_ERR_SSL_WANT_WRITE);
        if (w < 0) return w;
        continue;
      }
      if (r == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) return 0;
      return r < 0 ? -1 : r;
    }
    r = (int)recv(c->fd, buf, n, 0);
    if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      const int w = wait_fd(c, 0);
      if (w < 0) return w;
      continue;
    }
    if (r > 0) c->last_io = now_ms();
    return r < 0 ? -1 : r;
  }
}

static int conn_send(HttpConn* c, const void* buf, size_t n) {
  const uint8_t* p = buf;
  while (n > 0) {
    int r;
    if (c->tls) {
      r = mbedtls_ssl_write(&c->ssl, p, n);
      if (r == MBEDTLS_ERR_SSL_WANT_WRITE || r == MBEDTLS_ERR_SSL_WANT_READ) {
        const int w = wait_fd(c, r == MBEDTLS_ERR_SSL_WANT_WRITE);
        if (w < 0) return w;
        continue;
      }
    } else {
      r = (int)send(c->fd, p, n, 0);
      if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
        const int w = wait_fd(c, 1);
        if (w < 0) return w;
        continue;
      }
    }
    if (r <= 0) return -1;
    p += r;
    n -= (size_t)r;
  }
  return 0;
}

static int parse_url(const char* url, int* tls, char* host, size_t hostcap, int* port, char* path, size_t pathcap) {
  const char* p = url;
  if (strncmp(p, "https://", 8) == 0) {
    *tls = 1;
    p += 8;
  } else if (strncmp(p, "http://", 7) == 0) {
    *tls = 0;
    p += 7;
  } else {
    return -1;
  }
  const char* slash = strchr(p, '/');
  const size_t authlen = slash ? (size_t)(slash - p) : strlen(p);
  char auth[160];
  if (authlen == 0 || authlen >= sizeof auth) return -1;
  memcpy(auth, p, authlen);
  auth[authlen] = 0;
  *port = *tls ? 443 : 80;
  char* colon = strrchr(auth, ':');
  if (colon && strchr(colon, ']') == NULL) {
    *colon = 0;
    *port = atoi(colon + 1);
  }
  if (strlen(auth) >= hostcap) return -1;
  snprintf(host, hostcap, "%s", auth);
  snprintf(path, pathcap, "%s", slash ? slash : "/");
  return 0;
}

static int connect_to(HttpConn* c, int tls, const char* host, int port, char* err, size_t errcap) {
  conn_close(c);
  c->tls = tls;
  snprintf(c->host, sizeof c->host, "%s", host);
  c->port = port;
  struct addrinfo hints;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_INET;
  hints.ai_socktype = SOCK_STREAM;
  struct addrinfo* res = NULL;
  char ps[12];
  snprintf(ps, sizeof ps, "%d", port);
  if (getaddrinfo(host, ps, &hints, &res) != 0 || !res) {
    snprintf(err, errcap, "dns %s", host);
    return -1;
  }
  c->fd = socket(res->ai_family, res->ai_socktype, 0);
  if (c->fd < 0) {
    freeaddrinfo(res);
    snprintf(err, errcap, "socket");
    return -1;
  }
  fcntl(c->fd, F_SETFL, fcntl(c->fd, F_GETFL, 0) | O_NONBLOCK);
  c->last_io = now_ms();
  const uint64_t t0 = now_ms();
  int rc = connect(c->fd, res->ai_addr, res->ai_addrlen);
  freeaddrinfo(res);
  if (rc < 0 && errno != EINPROGRESS && errno != EWOULDBLOCK) {
    snprintf(err, errcap, "connect %d", errno);
    conn_close(c);
    return -1;
  }
  if (rc < 0) {
    for (;;) {
      fd_set w;
      FD_ZERO(&w);
      FD_SET(c->fd, &w);
      struct timeval tv = {0, 200 * 1000};
      const int r = select(c->fd + 1, NULL, &w, NULL, &tv);
      if (r > 0) break;
      if (aborted(c)) {
        snprintf(err, errcap, "aborted");
        conn_close(c);
        return -2;
      }
      if (now_ms() - t0 > (uint64_t)kConnectMs) {
        snprintf(err, errcap, "connect timeout");
        conn_close(c);
        return -1;
      }
    }
    int soerr = 0;
    socklen_t sl = sizeof soerr;
    if (getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &soerr, &sl) == 0 && soerr != 0) {
      snprintf(err, errcap, "connect %d", soerr);
      conn_close(c);
      return -1;
    }
  }
  if (!tls) return 0;

  mbedtls_ssl_init(&c->ssl);
  mbedtls_ssl_config_init(&c->conf);
  mbedtls_ctr_drbg_init(&c->drbg);
  mbedtls_entropy_init(&c->ent);
  c->tls_up = 1;
  if (mbedtls_ctr_drbg_seed(&c->drbg, mbedtls_entropy_func, &c->ent, (const unsigned char*)"jav", 3) != 0 ||
      mbedtls_ssl_config_defaults(&c->conf, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM,
                                  MBEDTLS_SSL_PRESET_DEFAULT) != 0) {
    snprintf(err, errcap, "tls setup");
    conn_close(c);
    return -1;
  }
  // Home servers use self-signed certificates, and the Vita's own store is
  // years out of date; ABSvita does not verify either.
  mbedtls_ssl_conf_authmode(&c->conf, MBEDTLS_SSL_VERIFY_NONE);
  mbedtls_ssl_conf_rng(&c->conf, mbedtls_ctr_drbg_random, &c->drbg);
  mbedtls_ssl_conf_min_version(&c->conf, MBEDTLS_SSL_MAJOR_VERSION_3, MBEDTLS_SSL_MINOR_VERSION_3);
  if (mbedtls_ssl_setup(&c->ssl, &c->conf) != 0 || mbedtls_ssl_set_hostname(&c->ssl, host) != 0) {
    snprintf(err, errcap, "tls setup");
    conn_close(c);
    return -1;
  }
  mbedtls_ssl_set_bio(&c->ssl, c, bio_send, bio_recv, NULL);
  for (;;) {
    const int r = mbedtls_ssl_handshake(&c->ssl);
    if (r == 0) break;
    if (r == MBEDTLS_ERR_SSL_WANT_READ || r == MBEDTLS_ERR_SSL_WANT_WRITE) {
      const int w = wait_fd(c, r == MBEDTLS_ERR_SSL_WANT_WRITE);
      if (w < 0) {
        snprintf(err, errcap, w == -2 ? "aborted" : "tls timeout");
        conn_close(c);
        return w;
      }
      continue;
    }
    snprintf(err, errcap, "tls handshake -0x%04x", (unsigned)-r);
    conn_close(c);
    return -1;
  }
  return 0;
}

// Reads the response head into `head` (NUL-terminated); bytes past it go to c->pend.
static int read_head(HttpConn* c, char* head, size_t cap) {
  size_t n = 0;
  for (;;) {
    if (n + 1 >= cap) return -1;
    const int r = conn_recv(c, head + n, 1024 < cap - n - 1 ? 1024 : cap - n - 1);
    if (r <= 0) return r == 0 ? -1 : r;
    const size_t from = n > 3 ? n - 3 : 0;
    n += (size_t)r;
    head[n] = 0;
    char* end = strstr(head + from, "\r\n\r\n");
    if (end) {
      const size_t used = (size_t)(end + 4 - head);
      const size_t extra = n - used;
      if (extra > sizeof c->pend) return -1;
      memcpy(c->pend, head + used, extra);
      c->pend_pos = 0;
      c->pend_len = (int)extra;
      head[used] = 0;
      return 0;
    }
  }
}

static const char* header_value(const char* head, const char* name) {
  const size_t nl = strlen(name);
  for (const char* p = strstr(head, "\r\n"); p; p = strstr(p + 2, "\r\n")) {
    const char* line = p + 2;
    if (strncasecmp(line, name, nl) == 0 && line[nl] == ':') {
      line += nl + 1;
      while (*line == ' ' || *line == '\t') line++;
      return line;
    }
  }
  return NULL;
}

int http_get_range(HttpConn* c, const char* url, const char* const* headers, uint64_t from, uint64_t to,
                   HttpSink sink, HttpAbort abort_cb, void* ud, HttpRangeResult* res) {
  memset(res, 0, sizeof *res);
  c->ab = abort_cb;
  c->ud = ud;
  int tls = 0, port = 0;
  char host[128], path[1024];
  if (parse_url(url, &tls, host, sizeof host, &port, path, sizeof path) != 0) {
    snprintf(res->err, sizeof res->err, "bad url");
    return -1;
  }
  const int reuse = c->fd >= 0 && c->tls == tls && c->port == port && strcmp(c->host, host) == 0;
  for (int attempt = 0; attempt < 2; attempt++) {
    const int fresh = !(reuse && attempt == 0);
    if (fresh) {
      const int cr = connect_to(c, tls, host, port, res->err, sizeof res->err);
      if (cr != 0) {
        res->aborted = cr == -2;
        return -1;
      }
    }
    char req[2048];
    int n = snprintf(req, sizeof req, "GET %s HTTP/1.1\r\nHost: %s\r\nUser-Agent: just_audio_vita\r\nAccept: */*\r\nConnection: keep-alive\r\n",
                     path, host);
    if (from || to) {
      if (to) n += snprintf(req + n, sizeof req - (size_t)n, "Range: bytes=%llu-%llu\r\n", (unsigned long long)from, (unsigned long long)to);
      else n += snprintf(req + n, sizeof req - (size_t)n, "Range: bytes=%llu-\r\n", (unsigned long long)from);
    }
    for (int i = 0; headers && headers[i]; i++) {
      if (headers[i][0] && n + (int)strlen(headers[i]) + 4 < (int)sizeof req) {
        n += snprintf(req + n, sizeof req - (size_t)n, "%s\r\n", headers[i]);
      }
    }
    n += snprintf(req + n, sizeof req - (size_t)n, "\r\n");
    c->last_io = now_ms();
    c->pend_pos = c->pend_len = 0;
    char head[kHeadMax];
    int rc = conn_send(c, req, (size_t)n);
    if (rc == 0) rc = read_head(c, head, sizeof head);
    if (rc != 0) {
      conn_close(c);
      if (rc == -2) {
        res->aborted = true;
        snprintf(res->err, sizeof res->err, "aborted");
        return -1;
      }
      if (attempt == 0 && !fresh) continue;  // a kept connection the server had closed: once more, fresh
      snprintf(res->err, sizeof res->err, rc == -4 ? "timeout" : "no response");
      return -1;
    }
    // ---- status and headers
    int status = 0;
    sscanf(head, "HTTP/%*s %d", &status);
    res->status = status;
    const char* cr = header_value(head, "Content-Range");
    const char* cl = header_value(head, "Content-Length");
    const char* te = header_value(head, "Transfer-Encoding");
    const char* cn = header_value(head, "Connection");
    const int chunked = te && strncasecmp(te, "chunked", 7) == 0;
    int keep = !(cn && strncasecmp(cn, "close", 5) == 0);
    uint64_t clen = cl ? strtoull(cl, NULL, 10) : 0;
    if (cr) {
      const char* slash = strchr(cr, '/');
      if (slash && slash[1] != '*') res->total = strtoull(slash + 1, NULL, 10);
    } else if (cl && status == 200) {
      res->total = clen;
    }
    if (status < 200 || status >= 300 || (from > 0 && status == 200)) {
      conn_close(c);  // an error page, or bytes that are not the ones asked for
      if (status == 200) return -1;
      return 0;
    }
    // ---- body
    uint8_t buf[4096];
    uint64_t left = cl && !chunked ? clen : UINT64_MAX;
    int read_to_close = !cl && !chunked;
    if (read_to_close) keep = 0;
    uint64_t chunk_left = 0;
    int done = 0, in_chunk_hdr = chunked, err = 0;
    while (!done) {
      size_t want = sizeof buf;
      int got;
      if (chunked) {
        if (in_chunk_hdr) {
          char line[32];
          size_t ln = 0;
          for (;;) {  // one hex size line
            uint8_t ch;
            const int r = conn_recv(c, &ch, 1);
            if (r <= 0) { err = r == 0 ? -1 : r; break; }
            if (ch == '\n') break;
            if (ch != '\r' && ln + 1 < sizeof line) line[ln++] = (char)ch;
          }
          if (err) break;
          line[ln] = 0;
          if (ln == 0) continue;  // the CRLF that ends the previous chunk
          chunk_left = strtoull(line, NULL, 16);
          in_chunk_hdr = 0;
          if (chunk_left == 0) { done = 1; break; }
        }
        if (want > chunk_left) want = (size_t)chunk_left;
      } else if (left != UINT64_MAX) {
        if (left == 0) break;
        if (want > left) want = (size_t)left;
      }
      got = conn_recv(c, buf, want);
      if (got <= 0) {
        if (got == 0 && read_to_close) done = 1;
        else err = got == 0 ? -1 : got;
        break;
      }
      if (sink && sink(ud, buf, (uint32_t)got) < 0) {
        res->aborted = true;
        conn_close(c);
        snprintf(res->err, sizeof res->err, "stopped");
        return -1;
      }
      res->received += (uint64_t)got;
      if (chunked) {
        chunk_left -= (uint64_t)got;
        if (chunk_left == 0) in_chunk_hdr = 1;
      } else if (left != UINT64_MAX) {
        left -= (uint64_t)got;
      }
    }
    if (err) {
      conn_close(c);
      if (err == -2) {
        res->aborted = true;
        snprintf(res->err, sizeof res->err, "aborted");
      } else {
        snprintf(res->err, sizeof res->err, err == -4 ? "timeout" : "connection lost");
      }
      return -1;
    }
    if (!keep) conn_close(c);
    return 0;
  }
  return -1;
}

void http_headers_split(char* buf, const char** out, int max) {
  int n = 0;
  char* p = buf;
  while (*p && n < max - 1) {
    out[n++] = p;
    char* nl = strchr(p, '\n');
    if (!nl) break;
    *nl = 0;
    p = nl + 1;
  }
  out[n] = NULL;
}
