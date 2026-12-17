// Node http/https client against the net/http test server: keep-alive reuse, POST content,
// chunked upload, a streamed response, HEAD. Prints one JSON object with what it saw.
// usage: node node-client.mjs http|https port [ca-file]
import http from "node:http"
import https from "node:https"
import fs from "node:fs"

const [scheme, port, caFile] = process.argv.slice(2)
const lib = scheme === "https" ? https : http
const agent = new lib.Agent({ keepAlive: true, maxSockets: 1, ...(caFile ? { ca: fs.readFileSync(caFile) } : {}) })
const sockets = new Set()

function request(method, path, body, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = lib.request({ host: "127.0.0.1", servername: "localhost", port, method, path, agent, headers }, (res) => {
      sockets.add(res.socket)
      const chunks = []
      res.on("data", (c) => chunks.push(c))
      res.on("end", () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }))
    })
    req.on("error", reject)
    if (Array.isArray(body)) {
      for (const part of body) req.write(part)
      req.end()
    } else req.end(body)
  })
}

const out = {}
const gets = []
for (let i = 0; i < 50; i++) gets.push(await request("GET", `/n/${i}`))
out.gets = gets.every((r, i) => r.status === 200 && r.body.toString() === `/n/${i}`)
out.sockets = sockets.size
const post = await request("POST", "/echo", "x".repeat(100000))
out.post = post.status === 200 && post.body.length === 100000
const chunked = await request("POST", "/echo", ["abc", "def", "ghi"])
out.chunked = chunked.status === 200 && chunked.body.toString() === "abcdefghi"
const stream = await request("GET", "/stream")
out.stream = stream.status === 200 && stream.headers["transfer-encoding"] === "chunked" && stream.body.length === 300000
const head = await request("HEAD", "/n/head")
out.head = head.status === 200 && head.body.length === 0 && head.headers["content-length"] === "7"
out.sockets_after = sockets.size
agent.destroy()
console.log(JSON.stringify(out))
