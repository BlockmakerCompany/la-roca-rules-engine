# Changelog

All notable changes to this project are documented in this file.
The format follows Keep a Changelog and this project uses semantic versioning.

## [Unreleased]

## [v1.2.0] - 2026-12-19

### Added
- HTTP/1.1 keep-alive, pipelining, `TCP_NODELAY`, socket timeouts, header/body
  limits (`431`/`413`), idle eviction and deterministic `503` backpressure
- graceful drain on `SIGTERM`/`SIGINT` (`/ready` flips to `503`) and `SIGHUP`
  plan-cache flush
- `/metrics` Prometheus text endpoint, TSC latency histogram and structured
  JSON lifecycle/error logs on stderr with `traceparent` correlation
- `SO_REUSEPORT` for multi-instance scaling on the same port
- `POST /v1/eval` versioned alias and an OpenAPI 3.1 contract
- CI: fuzzing harness, benchmark regression gate, release workflow with
  SHA-256 checksums and keyless Cosign image signing
- optional Concrete dual plane: `CONCRETE_SHM` slab mapping, `shm_i64`,
  `shm_f64`, `shm_str` accessors, `@shm:<block>` live rules, SHM Query Mailbox
  with UDP doorbell, opt-in `OFFSET_DIRTY` relay, Go/C/ASM clients, compose and
  Kubernetes examples, dual-plane E2E suite
- environment-driven configuration (`PORT`, `MAX_CONNECTIONS`, `CONCRETE_*`)

### Fixed
- map-vs-rules detection now tolerates quoted strings and `shm_*` accessors
- pipelined requests are no longer truncated by the request terminator
- framing state survives the engine's non-ABI-clean register usage
- graceful drain no longer closes keep-alive connections with an unread
  request still queued in the socket (0 dropped in-flight evaluations)

## [v1.1.0] - 2026-11-05

### Fixed
- collision-proof variable map (open addressing + name verification)
- disable the broken JIT cache that returned incorrect results on cache hit
- reject empty var names and malformed map values, handle CRLF

### Docs
- translate internal roadmap and comments to English
- document register clobber/preserve contracts in compiler and alu
