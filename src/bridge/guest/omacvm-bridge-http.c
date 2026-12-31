// omacvm-bridge-http: one request to OmacVM Bridge on the Mac, for omacvm-bridge
// (which knows the commands). The only program a command starts.
//
//   omacvm-bridge-http -a ADDR -t TOKEN_FILE [-s SOCKET] [-m SECONDS] [-d JSON | -f FILE] [-H HEADER] URL
//     -a  the Mac address the Bridge's proof has to name
//     -s  GET it from this Unix socket (omacvm-bridge-events, no token), or from
//         the Mac when nobody listens there
//     -m  give up on the answer after this long (without it: when the Bridge ends it)
//     -d  POST this JSON; -f: POST this file as it is; neither: GET
//
// The token goes only to a Bridge that first proved it knows it: HMAC-SHA256 of
// a fresh nonce and the Mac address it answered on. On 127.0.0.1 (OmacVM.app)
// any Mac program could listen in its place, and pass on a proof from the
// Bridge on 192.168.77.1 but for the address. The Bridge ends each connection
// after one answer, so every request brings a proof of its own.
//
// The answer goes to stdout as it comes, with a newline after it. Exit codes
// (and the line for 22) as curl's, which did this before: 0, 1 no proof, 3 a bad
// URL, 7 no connection, 18 cut short, 22 an error from the Bridge (its JSON on
// stdout), 23 nobody reads stdout, 26 a file that cannot be read, 28 too late,
// 52 no answer, 56 the connection broke.
// Built in the VM by install.sh. Test: src/tests/bridge-client.sh.
#define _GNU_SOURCE
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include "hmac-sha256.h"

#define CONNECT_MS 5000   // also the whole proof
#ifndef TCP_KEEPIDLE
#define TCP_KEEPIDLE TCP_KEEPALIVE   // macOS, for the test
#endif

static const char *url, *path;
static int origin;   // how much of url is http://host:port
static char host[256], port[8] = "80";

static void fail(int code, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    fputs("omacvm-bridge: ", stderr);
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(code);
}

static long long now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000LL + t.tv_nsec / 1000000;
}

// Waits until fd is ready or the deadline (0: none) has passed; 0 when ready.
static int wait_for(int fd, short events, long long deadline) {
    for (;;) {
        long long left = deadline ? deadline - now_ms() : -1;
        if (deadline && left <= 0) break;
        struct pollfd p = {.fd = fd, .events = events};
        int r = poll(&p, 1, (int)left);
        if (r > 0) return 0;
        if (r < 0 && errno != EINTR) return -1;
    }
    errno = ETIMEDOUT;
    return -1;
}

// http://host[:port]/path
static void parse_url(void) {
    size_t n;
    for (const char *p = url; *p; p++)
        if ((unsigned char)*p <= ' ' || *p == 127) fail(3, "not a URL: %s", url);
    if (strncmp(url, "http://", 7)) fail(3, "not an http URL: %s", url);
    const char *h = url + 7;
    n = strcspn(h, ":/");
    if (!n || n >= sizeof host) fail(3, "no host in %s", url);
    memcpy(host, h, n);
    h += n;
    if (*h == ':') {
        n = strspn(++h, "0123456789");
        if (!n || n >= sizeof port || (h[n] && h[n] != '/')) fail(3, "no port in %s", url);
        memcpy(port, h, n);
        port[n] = 0;
        h += n;
    }
    origin = (int)(h - url);
    path = *h ? h : "/";
}

// A connection to the Mac, non-blocking; -1 with errno.
static int dial(long long deadline) {
    struct addrinfo hints = {.ai_family = AF_INET, .ai_socktype = SOCK_STREAM}, *ai;
    if (getaddrinfo(host, port, &hints, &ai)) {
        errno = EHOSTUNREACH;
        return -1;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0), err = 0;
    socklen_t len = sizeof err;
    if (fd >= 0) {
        // As Gestures: the Mac out of reach (the app switched networks) ends a wait for its answer after 11 s.
        int on = 1, idle = 5, every = 2, probes = 3;
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on);
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPIDLE, &idle, sizeof idle);
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPINTVL, &every, sizeof every);
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPCNT, &probes, sizeof probes);
        fcntl(fd, F_SETFL, O_NONBLOCK);
        if (connect(fd, ai->ai_addr, ai->ai_addrlen) && errno != EINPROGRESS) err = errno;
        else if (wait_for(fd, POLLOUT, deadline)) err = errno;
        else getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
        if (err) {
            close(fd);
            fd = -1;
            errno = err;
        }
    }
    freeaddrinfo(ai);
    return fd;
}

// The session's own socket; -1 when nobody listens, or takes no more (EAGAIN).
static int dial_session(const char *file) {
    struct sockaddr_un sun = {.sun_family = AF_UNIX};
    if (strlen(file) >= sizeof sun.sun_path) return -1;
    strcpy(sun.sun_path, file);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    fcntl(fd, F_SETFL, O_NONBLOCK);
    if (!connect(fd, (struct sockaddr *)&sun, sizeof sun)) return fd;
    close(fd);
    return -1;
}

// -1 when the Mac took no more: it may have answered already (busy, too large).
static int send_all(int fd, const char *p, size_t n, long long deadline) {
    while (n) {
        ssize_t k = send(fd, p, n, 0);
        if (k > 0) {
            p += k;
            n -= (size_t)k;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (wait_for(fd, POLLOUT, deadline)) return -1;
        } else if (errno != EINTR) {
            return -1;
        }
    }
    return 0;
}

static ssize_t receive(int fd, char *p, size_t n, long long deadline) {
    for (;;) {
        ssize_t k = recv(fd, p, n, 0);
        if (k >= 0) return k;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (wait_for(fd, POLLIN, deadline)) return -1;
        } else if (errno != EINTR) {
            return -1;
        }
    }
}

static void put(const char *p, size_t n) {
    while (n) {
        ssize_t k = write(STDOUT_FILENO, p, n);
        if (k < 0 && errno == EINTR) continue;
        if (k <= 0) exit(23);
        p += k;
        n -= (size_t)k;
    }
}

// The Bridge at the other end knows the token.
static int proven(const char *token, const char *addr) {
    unsigned char r[16];
    char nonce[33], msg[320], want[65], buf[4096], *p;
    long long deadline = now_ms() + CONNECT_MS;
    if (getentropy(r, sizeof r)) return 0;
    for (int i = 0; i < 16; i++) snprintf(nonce + 2 * i, 3, "%02x", r[i]);
    int fd = dial(deadline);
    if (fd < 0) return 0;
    dprintf(fd, "GET /proof?nonce=%s HTTP/1.1\r\nHost: %s:%s\r\nConnection: close\r\n\r\n", nonce, host, port);
    size_t n = 0;
    ssize_t k;
    // To the end of the answer's one JSON object: a Bridge that keeps the connection open is no hang.
    while (n < sizeof buf - 1 && (k = receive(fd, buf + n, sizeof buf - 1 - n, deadline)) > 0) {
        n += (size_t)k;
        if (memchr(buf, '}', n)) break;
    }
    close(fd);
    buf[n] = 0;
    if (!(p = strstr(buf, "\r\n\r\n")) || !(p = strstr(p, "\"proof\""))) return 0;
    p += strlen("\"proof\"");
    p += strspn(p, " :");
    if (*p++ != '"' || strspn(p, "0123456789abcdef") != 64) return 0;
    snprintf(msg, sizeof msg, "omacvm-bridge mac %s %s", addr, nonce);
    hmac_sha256_hex(token, msg, want);
    return proof_ok(p, want);
}

static void read_token(const char *file, char *token, size_t size) {
    int fd = open(file, O_RDONLY);
    ssize_t n = fd < 0 ? 0 : read(fd, token, size - 1);
    if (n < 0) n = 0;
    while (n && isspace((unsigned char)token[n - 1])) n--;
    token[n] = 0;
    if (fd >= 0) close(fd);
}

// The body of the answer to stdout; the exit code for it.
static int answer(int fd, long long deadline) {
    char buf[65536], *body, *p;
    size_t n = 0;
    ssize_t k;
    long long left = -1;   // unknown: to the end of the connection
    do {
        if (n == sizeof buf - 1) fail(56, "%s: not an answer from the Bridge", url);
        k = receive(fd, buf + n, sizeof buf - 1 - n, deadline);
        if (k < 0 && errno == ETIMEDOUT) fail(28, "%s: no answer in time", url);
        if (k < 0) fail(56, "%s: %s", url, strerror(errno));
        if (k == 0) fail(52, "%s: no answer", url);
        n += (size_t)k;
        buf[n] = 0;
    } while (!(body = strstr(buf, "\r\n\r\n")));
    *body = 0;
    body += 4;
    int status = 0;
    if (sscanf(buf, "HTTP/1.%*1d %3d", &status) != 1) fail(56, "%s: not an answer from the Bridge", url);
    if ((p = strcasestr(buf, "\r\nContent-Length:"))) left = strtoll(p + strlen("\r\nContent-Length:"), NULL, 10);
    k = (ssize_t)(n - (size_t)(body - buf));
    for (p = body;; p = buf) {
        if (left >= 0 && k > left) k = (ssize_t)left;
        put(p, (size_t)k);
        if (left >= 0 && !(left -= k)) break;
        k = receive(fd, buf, sizeof buf, deadline);
        if (k < 0 && errno == ETIMEDOUT) fail(28, "%s: no full answer in time", url);
        if (k < 0) fail(56, "%s: %s", url, strerror(errno));
        if (k == 0 && left > 0) fail(18, "%s: the answer was cut short", url);
        if (k == 0) break;
    }
    if (status >= 400) {
        fprintf(stderr, "curl: (22) The requested URL returned error: %d\n", status);
        return 22;
    }
    put("\n", 1);
    return 0;
}

int main(int argc, char **argv) {
    const char *addr = NULL, *token_file = NULL, *json = NULL, *file = NULL, *header = "", *session = NULL;
    char token[4096];
    long long timeout = 0;
    int o;
    while ((o = getopt(argc, argv, "a:t:s:m:d:f:H:")) != -1) switch (o) {
            case 'a': addr = optarg; break;
            case 't': token_file = optarg; break;
            case 's': session = optarg; break;
            case 'm': timeout = atoll(optarg) * 1000; break;
            case 'd': json = optarg; break;
            case 'f': file = optarg; break;
            case 'H': header = optarg; break;
            default: return 2;
        }
    if (optind != argc - 1 || !addr || !token_file) {
        fputs("usage: omacvm-bridge-http -a ADDR -t TOKEN_FILE [-s SOCKET] [-m SECONDS] [-d JSON | -f FILE] [-H HEADER] URL\n", stderr);
        return 2;
    }
    signal(SIGPIPE, SIG_IGN);
    url = argv[optind];
    parse_url();
    if (header[strcspn(header, "\r\n")]) fail(2, "a header is one line");
    int fd = session ? dial_session(session) : -1;
    if (fd >= 0) {
        dprintf(fd, "GET %s HTTP/1.1\r\nHost: omacvm-bridge\r\nConnection: close\r\n\r\n", path);
        return answer(fd, 0);
    }
    read_token(token_file, token, sizeof token);
    long long length = json ? (long long)strlen(json) : 0;
    int in = -1;
    if (file) {
        struct stat st;
        if ((in = open(file, O_RDONLY)) < 0 || fstat(in, &st)) fail(26, "%s: %s", file, strerror(errno));
        length = st.st_size;
    }

    if (!*token || !proven(token, addr))
        fail(1, "%.*s did not prove it is OmacVM's Bridge (an older Bridge? omacvm update); token not sent",
             origin, url);

    long long start = now_ms(), deadline = timeout ? start + timeout : 0;
    fd = dial(start + CONNECT_MS);
    if (fd < 0) fail(7, "%s: %s", url, strerror(errno));
    char *head, body[128] = "";
    if (json || file)
        snprintf(body, sizeof body, "Content-Type: application/%s\r\nContent-Length: %lld\r\n", json ? "json" : "octet-stream", length);
    int n = asprintf(&head, "%s %s HTTP/1.1\r\nHost: %s:%s\r\nAuthorization: Bearer %s\r\nConnection: close\r\n%s%s%s\r\n%s",
                     *body ? "POST" : "GET", path, host, port, token, header, *header ? "\r\n" : "", body, json ? json : "");
    if (n < 0) return 1;
    int sent = send_all(fd, head, (size_t)n, deadline);
    free(head);
    char buf[65536];
    while (file && !sent && length > 0) {
        ssize_t k = read(in, buf, sizeof buf);
        if (k <= 0) fail(26, "%s: %s", file, k ? strerror(errno) : "it got shorter");
        if (k > length) k = (ssize_t)length;
        length -= k;
        sent = send_all(fd, buf, (size_t)k, deadline);
    }
    return answer(fd, deadline);
}
