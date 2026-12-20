// ============================================================================
// Module: tests/bench.go
// Project: La Roca Rules Engine
// Responsibility: High-frequency stress tester using raw TCP sockets and
//                 goroutines (HTTP Keep-Alive). Reports throughput plus
//                 p50/p99 latency into a log2 histogram so CI can gate on
//                 regressions.
// ============================================================================

package main

import (
	"encoding/json"
	"fmt"
	"math/bits"
	"net"
	"os"
	"strconv"
	"sync/atomic"
	"time"
)

type conf struct {
	addr        string
	concurrency int
	duration    int
}

func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}

func envStr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

var (
	reqProbe, reqSimple, reqMapAnd, reqMapOr, reqMath, reqHierarchical []byte
	opsCount, errCount                                                uint64
	// Latency histogram: bucket = bit length of the latency in nanoseconds.
	latBuckets [64]uint64
)

func init() {
	reqProbe = []byte("GET /live HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n")

	bodySimple := "7>2"
	reqSimple = []byte(fmt.Sprintf(
		"POST /eval HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\nContent-Length: %d\r\n\r\n%s",
		len(bodySimple), bodySimple))

	bodyMapAnd := "MODE=AND\nx=8,y=2,z=5\nx>y\nz<x\ny=2"
	reqMapAnd = []byte(fmt.Sprintf(
		"POST /eval HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\nContent-Length: %d\r\n\r\n%s",
		len(bodyMapAnd), bodyMapAnd))

	bodyMapOr := "MODE=OR\na=1,b=9\na>b\nb>a\n2=2"
	reqMapOr = []byte(fmt.Sprintf(
		"POST /eval HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\nContent-Length: %d\r\n\r\n%s",
		len(bodyMapOr), bodyMapOr))

	bodyMath := "MODE=AND\nbase=5,multiplier=2\n(base + base) * multiplier = 20"
	reqMath = []byte(fmt.Sprintf(
		"POST /eval HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\nContent-Length: %d\r\n\r\n%s",
		len(bodyMath), bodyMath))

	bodyHierarchical := "MODE=AND\npoints=250,status=\"vip\"\n(points < 200) OR (status = \"vip\")"
	reqHierarchical = []byte(fmt.Sprintf(
		"POST /eval HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\nContent-Length: %d\r\n\r\n%s",
		len(bodyHierarchical), bodyHierarchical))
}

func recordLatency(d time.Duration) {
	ns := uint64(d.Nanoseconds())
	if ns == 0 {
		ns = 1
	}
	b := bits.Len64(ns) - 1
	if b > 63 {
		b = 63
	}
	atomic.AddUint64(&latBuckets[b], 1)
}

// percentile returns an approximate latency (upper edge of the bucket).
func percentile(p float64, total uint64) time.Duration {
	target := uint64(float64(total) * p)
	var cum uint64
	for i := 0; i < 64; i++ {
		cum += atomic.LoadUint64(&latBuckets[i])
		if cum >= target {
			return time.Duration(1<<uint(i+1)) * time.Nanosecond
		}
	}
	return 0
}

func printUsage() {
	fmt.Println("Usage: go run tests/bench.go [probe|simple|map-and|map-or|math|hierarchical]")
	fmt.Println("Env:   BENCH_ADDR, BENCH_DURATION (s), BENCH_CONCURRENCY, BENCH_JSON=1")
}

func main() {
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(1)
	}

	mode := os.Args[1]
	var payload []byte
	switch mode {
	case "probe":
		payload = reqProbe
	case "simple":
		payload = reqSimple
	case "map-and":
		payload = reqMapAnd
	case "map-or":
		payload = reqMapOr
	case "math":
		payload = reqMath
	case "hierarchical":
		payload = reqHierarchical
	default:
		printUsage()
		os.Exit(1)
	}

	c := conf{
		addr:        envStr("BENCH_ADDR", "localhost:8080"),
		concurrency: envInt("BENCH_CONCURRENCY", 100),
		duration:    envInt("BENCH_DURATION", 10),
	}

	fmt.Printf("🚀 Starting High-Frequency Benchmark (%s)\n", mode)
	fmt.Printf("Target: %s | Concurrency: %d | Duration: %ds\n", c.addr, c.concurrency, c.duration)
	fmt.Println("---------------------------------------------------------")

	for i := 0; i < c.concurrency; i++ {
		go hammer(c.addr, payload)
	}

	time.Sleep(time.Duration(c.duration) * time.Second)

	finalOps := atomic.LoadUint64(&opsCount)
	finalErr := atomic.LoadUint64(&errCount)
	rps := finalOps / uint64(c.duration)
	p50 := percentile(0.50, finalOps)
	p99 := percentile(0.99, finalOps)

	if os.Getenv("BENCH_JSON") == "1" {
		out, _ := json.Marshal(map[string]any{
			"mode": mode, "requests": finalOps, "errors": finalErr,
			"rps": rps, "p50_us": p50.Microseconds(), "p99_us": p99.Microseconds(),
		})
		fmt.Println(string(out))
	} else {
		fmt.Printf("✅ Benchmark Completed!\n")
		fmt.Printf("Total Requests: %d\n", finalOps)
		fmt.Printf("Total Errors:   %d\n", finalErr)
		fmt.Printf("Throughput:     %d Requests/sec\n", rps)
		fmt.Printf("Latency p50:    %s\n", p50)
		fmt.Printf("Latency p99:    %s\n", p99)
		fmt.Println("---------------------------------------------------------")
	}
	os.Exit(0)
}

func hammer(addr string, payload []byte) {
	readBuf := make([]byte, 1024)

	conn, err := net.Dial("tcp", addr)
	if err != nil {
		fmt.Println("Error connecting to target:", err)
		return
	}
	defer conn.Close()

	for {
		start := time.Now()
		_, err = conn.Write(payload)
		if err != nil {
			atomic.AddUint64(&errCount, 1)
			conn.Close()
			conn, err = net.Dial("tcp", addr)
			if err != nil {
				time.Sleep(10 * time.Millisecond)
			}
			continue
		}

		_, err = conn.Read(readBuf)
		if err != nil {
			atomic.AddUint64(&errCount, 1)
			conn.Close()
			conn, err = net.Dial("tcp", addr)
			if err != nil {
				time.Sleep(10 * time.Millisecond)
			}
		} else {
			recordLatency(time.Since(start))
			atomic.AddUint64(&opsCount, 1)
		}
	}
}
