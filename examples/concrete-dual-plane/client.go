// ============================================================================
// examples/concrete-dual-plane/client.go
// Reference Go client for the La Roca Concrete SHM Query Mailbox.
//
// It maps the Concrete slab, writes a query into the request block, rings the
// UDP doorbell and spins on the response block until resp_id == req_id.
//
// Usage:
//   go run client.go                       # one query: 7>2
//   go run client.go -rule 'x=8,y=2\nx>y'
//   go run client.go -bench -n 200000       # comparative benchmark
// ============================================================================

package main

import (
	"encoding/binary"
	"flag"
	"fmt"
	"math"
	"net"
	"os"
	"sort"
	"syscall"
	"time"
)

const slabSize = 4096

var (
	slabPath  = flag.String("path", envOr("CONCRETE_SHM", "/dev/shm/concrete.data"), "Concrete slab path")
	reqBlock  = flag.Uint64("req", 62, "request block (1..63)")
	respBlock = flag.Uint64("resp", 63, "response block (1..63)")
	bellPort  = flag.Int("port", 8082, "UDP doorbell port")
	rule      = flag.String("rule", "7>2", "rule to evaluate")
	bench     = flag.Bool("bench", false, "run a throughput/latency benchmark")
	iters     = flag.Int("n", 100000, "benchmark iterations")
)

func envOr(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

type mailbox struct {
	slab []byte
	bell *net.UDPConn
	id   uint64
}

func newMailbox() *mailbox {
	if _, err := os.Stat(*slabPath); err != nil {
		f, err := os.OpenFile(*slabPath, os.O_CREATE|os.O_RDWR, 0o666)
		if err != nil {
			panic(err)
		}
		f.Truncate(slabSize)
		f.Close()
	}
	f, err := os.OpenFile(*slabPath, os.O_RDWR, 0)
	if err != nil {
		panic(err)
	}
	defer f.Close()
	slab, err := syscall.Mmap(int(f.Fd()), 0, slabSize,
		syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		panic(err)
	}
	bell, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: *bellPort})
	if err != nil {
		panic(err)
	}
	// Invalidate any stale response so req_id can safely start at 1.
	for i := 0; i < 64; i++ {
		slab[int(*respBlock*64)+i] = 0
	}
	// Make ids unique across processes sharing the slab.
	return &mailbox{slab: slab, bell: bell, id: uint64(os.Getpid()) << 32}
}

// query sends an inline rule and returns (status, verdict).
func (m *mailbox) query(rule string) (byte, byte) {
	m.id++
	base := int(*reqBlock * 64)
	for i := 0; i < 56; i++ {
		m.slab[base+8+i] = 0
	}
	m.slab[base+8] = 1 // mode: inline
	copy(m.slab[base+9:base+64], rule)
	binary.LittleEndian.PutUint64(m.slab[base:], m.id) // release: id last
	m.bell.Write([]byte{1})

	rbase := int(*respBlock * 64)
	for {
		if binary.LittleEndian.Uint64(m.slab[rbase:]) == m.id {
			return m.slab[rbase+8], m.slab[rbase+9]
		}
	}
}

func main() {
	flag.Parse()
	m := newMailbox()

	if !*bench {
		status, verdict := m.query(*rule)
		fmt.Printf("rule=%q status=%d verdict=%d\n", *rule, status, verdict)
		return
	}

	lat := make([]time.Duration, 0, *iters)
	start := time.Now()
	for i := 0; i < *iters; i++ {
		t0 := time.Now()
		status, _ := m.query(*rule)
		lat = append(lat, time.Since(t0))
		if status != 0 {
			fmt.Printf("iteration %d returned status %d\n", i, status)
			os.Exit(1)
		}
	}
	elapsed := time.Since(start)
	sort.Slice(lat, func(i, j int) bool { return lat[i] < lat[j] })
	p := func(q float64) time.Duration { return lat[int(math.Min(float64(len(lat)-1), q*float64(len(lat))))] }
	fmt.Printf("SHM mailbox: %d queries in %s -> %.0f req/s, p50=%s p99=%s\n",
		*iters, elapsed, float64(*iters)/elapsed.Seconds(), p(0.50), p(0.99))
}
