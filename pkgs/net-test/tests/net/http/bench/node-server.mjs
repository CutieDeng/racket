// Control server for the net/http benchmarks: Node http (or https) answering /b/N with N bytes.
// usage: node node-server.mjs port [cert key]
import http from "node:http"
import https from "node:https"
import fs from "node:fs"

const [port, cert, key] = process.argv.slice(2)
const bodies = new Map([0, 1024, 65536].map((n) => [`/b/${n}`, Buffer.alloc(n, "x")]))
const handler = (req, res) => {
  const b = bodies.get(req.url)
  if (!b) {
    res.writeHead(404).end()
    return
  }
  res.writeHead(200, { "Content-Type": "text/plain", "Content-Length": b.length })
  res.end(b)
}
const server = cert ? https.createServer({ cert: fs.readFileSync(cert), key: fs.readFileSync(key) }, handler) : http.createServer(handler)
server.keepAliveTimeout = 60000
server.listen(Number(port), "127.0.0.1", () => console.log(`listening on ${port}`))
