#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef PROBE_CONCORD
#include "Concord.h"
#endif
#ifdef PROBE_MIHOMO
int ProbeStart(const char *home, const char *config);
void ProbeFinish(int64_t *up, int64_t *down, int64_t *heap);
#endif

typedef struct {
    double dns, connect, tls, first, total;
    int status;
} Timing;

typedef struct {
    uint64_t footprint, wakeups;
    double cpu;
    bool valid;
} Resources;

Resources resources(void);
void *channel(void);
void dispose(void *);
Timing request(void *, const char *host, int port, int socks, const char *pin,
               const char *expected, const char *token, int download, int upload);
enum { ECHO_BYTES = 4096 };
int echo_connect(const char *host, int port, int socks);
typedef enum { ECHO_OK, ECHO_PAYLOAD, ECHO_TIMEOUT, ECHO_TRANSPORT } EchoResult;
EchoResult echo_block(int fd, uint64_t token, uint64_t sequence);
int tcp_check(const char *host, int port, int socks, bool banner);
int datagrams(const char *host, int port, int socks, const char *expected,
              int count, double *milliseconds, double *first);
bool resolves(const char *name, const char *expected);
