/* =============================================================================
 * examples/concrete-dual-plane/client.c
 * Reference C client for the La Roca Concrete SHM Query Mailbox.
 *
 * Build:  cc -O2 -o client client.c
 * Usage:  ./client [rule]          (default: 7>2)
 * ============================================================================= */

#include <arpa/inet.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

#define SLAB_SIZE   4096
#define REQ_BLOCK   62
#define RESP_BLOCK  63
#define BELL_PORT   8082

static volatile uint8_t *slab;

static int map_slab(const char *path) {
    int fd = open(path, O_RDWR);
    if (fd < 0) { perror("open"); return -1; }
    void *p = mmap(NULL, SLAB_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) { perror("mmap"); return -1; }
    slab = (volatile uint8_t *)p;
    return 0;
}

static uint64_t query(int bell, uint64_t id, const char *rule) {
    volatile uint8_t *req = slab + REQ_BLOCK * 64;
    volatile uint8_t *resp = slab + RESP_BLOCK * 64;

    /* Invalidate any stale response so the id can be reused safely. */
    __atomic_store_n((uint64_t *)resp, 0, __ATOMIC_RELEASE);

    memset((void *)(req + 8), 0, 56);
    req[8] = 1;                                   /* mode: inline */
    size_t n = strlen(rule);
    if (n > 55) n = 55;
    memcpy((void *)(req + 9), rule, n);
    __atomic_store_n((uint64_t *)req, id, __ATOMIC_RELEASE);  /* id last */

    uint8_t bell_byte = 1;
    send(bell, &bell_byte, 1, 0);

    for (;;) {
        if (__atomic_load_n((uint64_t *)resp, __ATOMIC_ACQUIRE) == id) {
            uint8_t status = resp[8];
            uint8_t verdict = resp[9];
            printf("rule=%-20s status=%u verdict=%u\n", rule, status, verdict);
            return verdict;
        }
    }
}

int main(int argc, char **argv) {
    const char *rule = argc > 1 ? argv[1] : "7>2";
    const char *path = getenv("CONCRETE_SHM") ? getenv("CONCRETE_SHM")
                                             : "/dev/shm/concrete.data";
    if (map_slab(path) != 0) return 1;

    int bell = socket(AF_INET, SOCK_DGRAM, 0);
    if (bell < 0) { perror("socket"); return 1; }
    int bell_port = BELL_PORT;
    if (getenv("RULES_SHM_PORT")) bell_port = atoi(getenv("RULES_SHM_PORT"));
    struct sockaddr_in addr = {
        .sin_family = AF_INET,
        .sin_port = htons(bell_port),
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
    };
    if (connect(bell, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        perror("connect"); return 1;
    }

    query(bell, 1, rule);
    close(bell);
    return 0;
}
