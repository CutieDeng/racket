// Control server for the net/http benchmarks: Go net/http answering /b/N with N bytes.
//
//	go build -o goserver goserver.go && goserver -addr 127.0.0.1:8081 [-tls -cert server.crt -key server.key] [-procs 1]
package main

import (
	"bytes"
	"fmt"
	"flag"
	"net/http"
	"runtime"
	"strconv"
	"strings"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:8081", "listen address")
	useTLS := flag.Bool("tls", false, "TLS")
	cert := flag.String("cert", "", "certificate chain (PEM)")
	key := flag.String("key", "", "private key (PEM)")
	procs := flag.Int("procs", 0, "GOMAXPROCS (0: all cores)")
	flag.Parse()
	if *procs > 0 {
		runtime.GOMAXPROCS(*procs)
	}
	bodies := map[int][]byte{}
	for _, n := range []int{0, 1024, 65536} {
		bodies[n] = bytes.Repeat([]byte("x"), n)
	}
	http.HandleFunc("/b/", func(w http.ResponseWriter, r *http.Request) {
		n, err := strconv.Atoi(strings.TrimPrefix(r.URL.Path, "/b/"))
		b, ok := bodies[n]
		if err != nil || !ok {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "text/plain")
		w.Header().Set("Content-Length", strconv.Itoa(len(b)))
		w.Write(b)
	})
	fmt.Println("listening on", *addr)
	if *useTLS {
		panic(http.ListenAndServeTLS(*addr, *cert, *key, nil))
	}
	panic(http.ListenAndServe(*addr, nil))
}
