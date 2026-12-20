// Node's WebSocket client against the net/http echo server: subprotocol, text, binary, a 1 MB
// message, 200 messages in order, a server ping (answered by Node), and a Close with a code and a
// reason. Prints one JSON object with what it saw. For wss, run with NODE_EXTRA_CA_CERTS set.
// usage: node node-ws-client.mjs ws|wss port
const [scheme, port] = process.argv.slice(2)
const ws = new WebSocket(`${scheme}://localhost:${port}/echo`, ["v1.test"])
ws.binaryType = "arraybuffer"

const queue = []
const waiters = []
ws.onmessage = (ev) => (waiters.length ? waiters.shift()(ev.data) : queue.push(ev.data))
const next = () => new Promise((resolve) => (queue.length ? resolve(queue.shift()) : waiters.push(resolve)))
const closed = new Promise((resolve) => (ws.onclose = (ev) => resolve({ code: ev.code, reason: ev.reason, clean: ev.wasClean })))

const out = {}
try {
  await new Promise((resolve, reject) => {
    ws.onopen = resolve
    ws.onerror = () => reject(new Error("connection failed"))
  })
  out.protocol = ws.protocol
  ws.send("héllo")
  out.text = (await next()) === "héllo"
  ws.send(new Uint8Array([0, 1, 2, 255]))
  out.binary = Buffer.from(await next()).equals(Buffer.from([0, 1, 2, 255]))
  const big = Buffer.alloc(1000000, 7)
  ws.send(big)
  out.big = Buffer.from(await next()).equals(big)
  for (let i = 0; i < 200; i++) ws.send(String(i))
  const got = []
  for (let i = 0; i < 200; i++) got.push(await next())
  out.order = got.every((v, i) => v === String(i))
  ws.send("ping me")
  out.afterPing = (await next()) === "ping me"
  ws.close(4001, "done")
  out.close = await closed
} catch (e) {
  out.error = String(e)
}
console.log(JSON.stringify(out))
process.exit(0)
