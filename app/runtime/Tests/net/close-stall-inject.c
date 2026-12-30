/*
 * Test only (DYLD_INSERT_LIBRARIES): close() of a TCP socket connected to one
 * loopback port waits, as XNU's soclose() does while a content filter (a
 * NetworkExtension firewall) has not answered (cfil_sock_close_wait(), up to
 * net.cfil.close_wait_timeout), also when the socket is non-blocking.
 *
 *   CLOSE_STALL_PORT=N[,M]  the peer's port on 127.0.0.1, or one of two
 *   CLOSE_STALL_MS=1000     how long each such close() waits
 *   CLOSE_STALL_LOG=path    "begin" and "end" lines, one pair per close
 *
 * Other descriptors go to the real close() at once. One that waits here keeps
 * its number; macOS gives it back when close() begins, before it waits.
 */
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static void note(const char *what)
{
    const char *path = getenv("CLOSE_STALL_LOG");
    int fd = path ? open(path, O_WRONLY | O_APPEND | O_CREAT, 0644) : -1;
    if (fd >= 0) {
        (void)write(fd, what, strlen(what));
        close(fd); /* dyld does not interpose the interposer's own calls */
    }
}

static int is_one_of(const char *ports, int port)
{
    const char *second = strchr(ports, ',');

    return port == atoi(ports) || (second && port == atoi(second + 1));
}

static int stall_close(int fd)
{
    const char *port = getenv("CLOSE_STALL_PORT");
    const char *ms = getenv("CLOSE_STALL_MS");
    struct sockaddr_in peer;
    socklen_t len = sizeof(peer);
    int ret;

    if (!port || getpeername(fd, (struct sockaddr *)&peer, &len) != 0 ||
        peer.sin_family != AF_INET || !is_one_of(port, ntohs(peer.sin_port))) {
        return close(fd);
    }
    note("begin\n");
    usleep((useconds_t)(ms ? atoi(ms) : 1000) * 1000);
    ret = close(fd);
    note("end\n");
    return ret;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct {
    const void *replacement;
    const void *original;
} interpose[] = { { (const void *)stall_close, (const void *)close } };
