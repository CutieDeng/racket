// Load generator for the net/http benchmarks (README §6 item 3, §7 item 7). Standard library only.
//
//	go build -o loadgen loadgen.go
//	loadgen -mode http -addr 127.0.0.1:8080 -path /b/0 -c 50 -d 10s [-close] [-tls -ca ca.crt]
//	loadgen -mode ws   -addr 127.0.0.1:8080 -path /ws -c 50 -d 10s -size 64
//	loadgen -mode idle -addr 127.0.0.1:8080 -path /ws -c 10000 -hold 20s
//
// http: each connection sends one request at a time (keep-alive, or a new connection per request
// with -close) and reads the response (Content-Length framing). With -close the client waits for the
// server to close first, so the TIME_WAIT entries stay on the server side: otherwise a few seconds
// of new connections use up the client's ephemeral ports (16384 on macOS) for the next run. ws: each connection sends a masked
// text message of -size bytes and waits for its echo. idle: opens -c WebSocket connections, keeps
// them for -hold, then sends one message on each and counts the echoes; at most -dials handshakes
// are in progress at once (macOS caps a listen queue at kern.ipc.somaxconn, 128 by default, and resets
// connections past it). Prints one JSON line.
package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"sort"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

var (
	mode    = flag.String("mode", "http", "http, ws or idle")
	addr    = flag.String("addr", "127.0.0.1:8080", "host:port")
	path    = flag.String("path", "/b/0", "request path")
	conns   = flag.Int("c", 50, "connections")
	dur     = flag.Duration("d", 10*time.Second, "duration")
	warmup  = flag.Duration("warmup", 2*time.Second, "warm-up before measuring")
	closeEv = flag.Bool("close", false, "http: a new connection per request")
	useTLS  = flag.Bool("tls", false, "TLS")
	caFile  = flag.String("ca", "", "CA certificate (PEM) for -tls")
	size    = flag.Int("size", 64, "ws: message size")
	hold    = flag.Duration("hold", 20*time.Second, "idle: how long to hold the connections")
	dials   = flag.Int("dials", 64, "idle: handshakes in progress at once")
)

var tlsConfig *tls.Config

func dial() (net.Conn, error) {
	c, err := net.DialTimeout("tcp", *addr, 10*time.Second)
	if err != nil {
		return nil, err
	}
	c.(*net.TCPConn).SetNoDelay(true)
	if !*useTLS {
		return c, nil
	}
	t := tls.Client(c, tlsConfig)
	if err := t.Handshake(); err != nil {
		c.Close()
		return nil, err
	}
	return t, nil
}

type result struct {
	Mode       string  `json:"mode"`
	Conns      int     `json:"conns"`
	Seconds    float64 `json:"seconds"`
	Requests   int64   `json:"requests"`
	PerSecond  float64 `json:"per_second"`
	P50ms      float64 `json:"p50_ms"`
	P99ms      float64 `json:"p99_ms"`
	Errors     int64   `json:"errors"`
	FirstError string  `json:"first_error,omitempty"`
	Open       int64   `json:"open,omitempty"`
	Echoed     int64   `json:"echoed,omitempty"`
}

var (
	errCount   atomic.Int64
	firstError atomic.Value
)

func fail(err error) {
	errCount.Add(1)
	firstError.CompareAndSwap(nil, err.Error())
}

func main() {
	flag.Parse()
	if *useTLS {
		pool := x509.NewCertPool()
		if *caFile != "" {
			pem, err := os.ReadFile(*caFile)
			if err != nil {
				panic(err)
			}
			pool.AppendCertsFromPEM(pem)
		}
		tlsConfig = &tls.Config{RootCAs: pool, ServerName: "localhost", ClientSessionCache: tls.NewLRUClientSessionCache(*conns)}
	}
	var r result
	switch *mode {
	case "http", "ws":
		r = timed()
	case "idle":
		r = idle()
	default:
		panic("unknown mode")
	}
	r.Mode = *mode
	r.Conns = *conns
	r.Errors = errCount.Load()
	if s, ok := firstError.Load().(string); ok {
		r.FirstError = s
	}
	out, _ := json.Marshal(r)
	fmt.Println(string(out))
}

// ---- timed runs

func timed() result {
	var measuring atomic.Bool
	stop := make(chan struct{})
	lat := make([][]time.Duration, *conns)
	var wg sync.WaitGroup
	for i := 0; i < *conns; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			record := func(d time.Duration) {
				if measuring.Load() {
					lat[i] = append(lat[i], d)
				}
			}
			if *mode == "http" {
				httpWorker(stop, record)
			} else {
				wsWorker(stop, record)
			}
		}(i)
	}
	time.Sleep(*warmup)
	errCount.Store(0)
	measuring.Store(true)
	start := time.Now()
	time.Sleep(*dur)
	measuring.Store(false)
	elapsed := time.Since(start)
	close(stop)
	wg.Wait()
	var all []time.Duration
	for _, l := range lat {
		all = append(all, l...)
	}
	sort.Slice(all, func(a, b int) bool { return all[a] < all[b] })
	r := result{Seconds: elapsed.Seconds(), Requests: int64(len(all))}
	r.PerSecond = float64(len(all)) / elapsed.Seconds()
	if len(all) > 0 {
		r.P50ms = float64(all[len(all)/2]) / 1e6
		r.P99ms = float64(all[len(all)*99/100]) / 1e6
	}
	return r
}

func stopped(stop chan struct{}) bool {
	select {
	case <-stop:
		return true
	default:
		return false
	}
}

func httpWorker(stop chan struct{}, record func(time.Duration)) {
	connHeader := "keep-alive"
	if *closeEv {
		connHeader = "close"
	}
	req := []byte("GET " + *path + " HTTP/1.1\r\nHost: localhost\r\nConnection: " + connHeader + "\r\n\r\n")
	var c net.Conn
	var br *bufio.Reader
	for !stopped(stop) {
		t0 := time.Now()
		if c == nil {
			var err error
			c, err = dial()
			if err != nil {
				fail(err)
				time.Sleep(10 * time.Millisecond)
				continue
			}
			br = bufio.NewReaderSize(c, 65536)
		}
		c.SetDeadline(time.Now().Add(10 * time.Second))
		if _, err := c.Write(req); err != nil {
			fail(err)
			c.Close()
			c = nil
			continue
		}
		if err := readResponse(br); err != nil {
			fail(err)
			c.Close()
			c = nil
			continue
		}
		if *closeEv {
			if _, err := br.ReadByte(); err != io.EOF {
				fail(fmt.Errorf("server did not close after Connection: close (%v)", err))
			}
			record(time.Since(t0))
			c.Close()
			c = nil
			continue
		}
		record(time.Since(t0))
	}
	if c != nil {
		c.Close()
	}
}

func readResponse(br *bufio.Reader) error {
	line, err := br.ReadSlice('\n')
	if err != nil {
		return err
	}
	if !bytes.HasPrefix(line, []byte("HTTP/1.1 200")) {
		return fmt.Errorf("status %q", bytes.TrimSpace(line))
	}
	length := -1
	for {
		line, err = br.ReadSlice('\n')
		if err != nil {
			return err
		}
		if len(line) <= 2 {
			break
		}
		if len(line) > 15 && bytes.EqualFold(line[:15], []byte("content-length:")) {
			length, err = strconv.Atoi(string(bytes.TrimSpace(line[15:])))
			if err != nil {
				return err
			}
		}
	}
	if length < 0 {
		return errors.New("no Content-Length")
	}
	_, err = br.Discard(length)
	return err
}

// ---- WebSocket

func wsConnect() (net.Conn, *bufio.Reader, error) {
	c, err := dial()
	if err != nil {
		return nil, nil, err
	}
	key := make([]byte, 16)
	rand.Read(key)
	k := base64.StdEncoding.EncodeToString(key)
	fmt.Fprintf(c, "GET %s HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n", *path, k)
	br := bufio.NewReaderSize(c, 65536)
	c.SetDeadline(time.Now().Add(30 * time.Second))
	line, err := br.ReadSlice('\n')
	if err != nil {
		c.Close()
		return nil, nil, err
	}
	if !bytes.HasPrefix(line, []byte("HTTP/1.1 101")) {
		c.Close()
		return nil, nil, fmt.Errorf("handshake: %q", bytes.TrimSpace(line))
	}
	for {
		line, err = br.ReadSlice('\n')
		if err != nil {
			c.Close()
			return nil, nil, err
		}
		if len(line) <= 2 {
			break
		}
	}
	return c, br, nil
}

func wsFrame(payload []byte) []byte {
	var f []byte
	n := len(payload)
	switch {
	case n < 126:
		f = append(f, 0x81, 0x80|byte(n))
	case n < 65536:
		f = append(f, 0x81, 0x80|126, byte(n>>8), byte(n))
	default:
		f = append(f, 0x81, 0x80|127)
		f = binary.BigEndian.AppendUint64(f, uint64(n))
	}
	mask := []byte{1, 2, 3, 4}
	f = append(f, mask...)
	for i, b := range payload {
		f = append(f, b^mask[i&3])
	}
	return f
}

// one unmasked frame from the server; returns its payload length
func wsRead(br *bufio.Reader) (int, error) {
	var h [2]byte
	if _, err := io.ReadFull(br, h[:]); err != nil {
		return 0, err
	}
	n := int(h[1] & 0x7f)
	switch n {
	case 126:
		var e [2]byte
		if _, err := io.ReadFull(br, e[:]); err != nil {
			return 0, err
		}
		n = int(binary.BigEndian.Uint16(e[:]))
	case 127:
		var e [8]byte
		if _, err := io.ReadFull(br, e[:]); err != nil {
			return 0, err
		}
		n = int(binary.BigEndian.Uint64(e[:]))
	}
	if h[0]&0x0f == 0x9 { // a ping: skip it and read the next frame (the server answers our pongs itself)
		if _, err := br.Discard(n); err != nil {
			return 0, err
		}
		return wsRead(br)
	}
	_, err := br.Discard(n)
	return n, err
}

func wsWorker(stop chan struct{}, record func(time.Duration)) {
	c, br, err := wsConnect()
	if err != nil {
		fail(err)
		return
	}
	defer c.Close()
	frame := wsFrame(bytes.Repeat([]byte("x"), *size))
	for !stopped(stop) {
		t0 := time.Now()
		c.SetDeadline(time.Now().Add(10 * time.Second))
		if _, err := c.Write(frame); err != nil {
			fail(err)
			return
		}
		if _, err := wsRead(br); err != nil {
			fail(err)
			return
		}
		record(time.Since(t0))
	}
}

func idle() result {
	type ws struct {
		c  net.Conn
		br *bufio.Reader
	}
	all := make([]ws, *conns)
	var open atomic.Int64
	var wg sync.WaitGroup
	sem := make(chan struct{}, *dials)
	for i := range all {
		wg.Add(1)
		sem <- struct{}{}
		go func(i int) {
			defer wg.Done()
			defer func() { <-sem }()
			c, br, err := wsConnect()
			if err != nil {
				fail(err)
				return
			}
			c.SetDeadline(time.Time{})
			all[i] = ws{c, br}
			open.Add(1)
		}(i)
	}
	wg.Wait()
	fmt.Fprintf(os.Stderr, "idle: %d open\n", open.Load())
	time.Sleep(*hold)
	var echoed atomic.Int64
	frame := wsFrame([]byte("ping"))
	for i := range all {
		if all[i].c == nil {
			continue
		}
		wg.Add(1)
		sem <- struct{}{}
		go func(w ws) {
			defer wg.Done()
			defer func() { <-sem }()
			w.c.SetDeadline(time.Now().Add(30 * time.Second))
			if _, err := w.c.Write(frame); err != nil {
				fail(err)
				return
			}
			if _, err := wsRead(w.br); err != nil {
				fail(err)
				return
			}
			echoed.Add(1)
			w.c.Close()
		}(all[i])
	}
	wg.Wait()
	return result{Open: open.Load(), Echoed: echoed.Load()}
}
