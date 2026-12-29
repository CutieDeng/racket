# Throughput checks

Functional tests do not see a change that makes an I/O path slow. Run these before
and after a change to a port implementation and compare.

`tls-io-bench.rkt <mode>` measures one TLS 1.3 connection over a pair of 64 KiB
pipes, with one writer thread and one reader thread, and prints MiB/s:

```
for m in read-big read-avail read-line read-byte peek-msg write-big write-small; do
  racket/bin/racket gate/bench/tls-io-bench.rkt $m
done
```

Take the median of at least three runs of each mode. Numbers from an Apple M-series
machine at the commit that added this file, for orientation only:

| mode | what it does | MiB/s |
|---|---|---|
| read-big | `read-bytes!` into a 64 KiB buffer | 890 |
| read-avail | `read-bytes-avail!` into a 4 KiB buffer | 878 |
| read-line | `read-bytes-line`, 80-byte lines | 359 |
| read-byte | `read-byte` | 58 |
| peek-msg | `peek-bytes` 4, then `read-bytes` 1024 | 587 |
| write-big | one `write-bytes` of 64 MiB | 729 |
| write-small | `write-bytes` of 100 bytes, a flush every 64 KiB | 71 |

Two changes that these numbers caught: handing a blocking write to the engine in
separate calls of 64 KiB (write-big 490 to 10.6), and `make-input-port/read-to-peek`
for the input port (read-line 355 to 4.1).
