# Concrete Dual-Plane Example

Runs **La Roca Rules Engine** with the optional **Concrete SHM plane** enabled,
next to ordinary HTTP clients. Co-located services talk to the engine through
`/dev/shm/concrete.data` (request/response mailbox blocks + a 1-byte UDP
doorbell) while remote clients keep using `POST /eval` / `POST /v1/eval`.

```
 REMOTE CLIENTS                       CO-LOCATED SERVICES
      │ HTTP/1.1 keep-alive                 │ 1. write REQ block (SHM)
      ▼                                    │ 2. ring UDP doorbell :8082
 ┌─────────────────────────────────────────────────────────────┐
 │            La Roca Rules Engine (single epoll loop)         │
 │  HTTP :8080      SHM mailbox :8082      @shm live rules      │
 │  shared FNV-1a plan cache + SSE2 ALU + var_map               │
 └─────────────────────────────────────────────────────────────┘
```

## Files

| File | Purpose |
| :--- | :--- |
| `client.c` | Reference C mailbox client (`mmap` + `sendto` + spin). |
| `client.go` | Reference Go client, with a `-bench` comparative mode. |
| `client.asm` | Reference x86_64 Assembly client (pure syscalls). |
| `docker-compose.yaml` | Engine + clients sharing a tmpfs-mounted `/dev/shm`. |
| `k8s-pod.yaml` | Pod spec using `emptyDir: { medium: Memory }` at `/dev/shm`. |

## Mailbox protocol (64-byte blocks)

Request block (`CONCRETE_REQ_BLOCK`, default 62):

| Offset | Size | Field |
| :--- | :--- | :--- |
| `0x00` | 8 | `req_id` - monotonic token, written **last** (release) |
| `0x08` | 1 | `mode`: `1` inline rule, `2` span descriptor |
| `0x09` | 55 | payload: inline rule text, or `[start_block][block_count]` |

Response block (`CONCRETE_RESP_BLOCK`, default 63):

| Offset | Size | Field |
| :--- | :--- | :--- |
| `0x00` | 8 | `resp_id` - echo of `req_id`, written **last** |
| `0x08` | 1 | `status`: `0` OK, `1` parse/eval error, `2` invalid block |
| `0x09` | 1 | `verdict`: `1` true, `0` false |

The caller writes the payload first and `req_id` last; the engine writes the
response payload first and `resp_id` last. On x86-64 both sides get the
required release/acquire ordering from plain aligned stores/loads.

## Quick start (host)

```bash
# 1. Build and start the engine with the slab enabled
make
mkdir -p /dev/shm && truncate -s 4096 /dev/shm/concrete.data
CONCRETE_SHM=/dev/shm/concrete.data ./bin/rules-engine &

# 2. HTTP plane
curl -X POST --data-binary $'shm_f64(7, 0) > 40' http://localhost:8080/eval

# 3. SHM mailbox plane
go run examples/concrete-dual-plane/client.go -rule 'x=8,y=2\nx>y'

# 4. Comparative benchmark
go run examples/concrete-dual-plane/client.go -bench -n 200000
```

## Docker Compose

```bash
docker compose -f examples/concrete-dual-plane/docker-compose.yaml up --build
```

## Kubernetes

```bash
kubectl apply -f examples/concrete-dual-plane/k8s-pod.yaml
```

`emptyDir: { medium: Memory }` gives the pod a tmpfs at `/dev/shm` so the slab
never touches disk. Concrete (the mesh daemon) is the writer of that slab in
production; the engine only maps it.

## Configuration

| Env | Default | Meaning |
| :--- | :--- | :--- |
| `CONCRETE_SHM` | unset (disabled) | Slab path, or `1` for `/dev/shm/concrete.data` |
| `CONCRETE_REQ_BLOCK` | `62` | Request mailbox block (`1..63`) |
| `CONCRETE_RESP_BLOCK` | `63` | Response mailbox block (`1..63`) |
| `RULES_SHM_PORT` | `8082` | UDP doorbell port |
| `CONCRETE_WAKE_PORT` | unset | Opt-in mesh relay: dirty bit + wake datagram |
| `CONCRETE_VERDICT_BLOCK` | resp block | Block whose dirty bit is raised on relay |
| `CONCRETE_MAILBOX` | `1` | Set to `0` for context-only (read-only) mapping |
