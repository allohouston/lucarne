import readline from "node:readline"
import { stdin, stdout, stderr } from "node:process"

type Request = {
  id?: unknown
  method?: unknown
  params?: unknown
}

const parent = process.ppid
const parentWatch = setInterval(() => {
  try {
    process.kill(parent, 0)
  } catch {
    process.exit(0)
  }
}, 1000)
parentWatch.unref()

const rl = readline.createInterface({ input: stdin, crlfDelay: Infinity })

function send(message: unknown) {
  stdout.write(JSON.stringify(message) + "\n")
}

function log(message: string) {
  stderr.write(message + "\n")
}

rl.on("line", (line) => {
  const trimmed = line.trim()
  if (!trimmed) return

  let message: Request
  try {
    message = JSON.parse(trimmed) as Request
  } catch {
    log("json illisible")
    return
  }

  if (typeof message.id !== "string" || typeof message.method !== "string") {
    log("message sans id ou method")
    return
  }

  if (message.method === "ping") {
    send({ id: message.id, result: "pong" })
    return
  }

  log(`methode inconnue: ${message.method}`)
  send({ id: message.id, error: { message: `methode inconnue: ${message.method}` } })
})

rl.on("close", () => {
  process.exit(0)
})
