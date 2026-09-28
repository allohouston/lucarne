import readline from "node:readline"
import { stdin, stdout, stderr } from "node:process"
import { connect, findDocuments, listCollections, listDatabases } from "./mongo.ts"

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

let pending = Promise.resolve()

rl.on("line", (line) => {
  pending = pending.then(() => handleLine(line)).catch((error) => {
    log(error instanceof Error ? error.message : "erreur sidecar")
  })
})

rl.on("close", () => {
  process.exit(0)
})

async function handleLine(line: string) {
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

  const params = asParams(message.params)
  try {
    const result = await call(message.method, params)
    send({ id: message.id, result })
  } catch (error) {
    const text = error instanceof Error ? error.message : "erreur sidecar"
    log(text)
    send({ id: message.id, error: { message: text } })
  }
}

async function call(method: string, params: Record<string, unknown>) {
  switch (method) {
    case "ping":
      return "pong"
    case "connections.connect":
      await connect(required(params, "uri"))
      return { ok: true }
    case "databases.list":
      return await listDatabases()
    case "collections.list":
      return await listCollections(required(params, "database"))
    case "documents.find":
      return {
        documents: await findDocuments(
          required(params, "database"),
          required(params, "collection"),
          typeof params.limit === "number" ? params.limit : 50,
        ),
      }
    default:
      throw new Error(`methode inconnue: ${method}`)
  }
}

function asParams(value: unknown): Record<string, unknown> {
  if (value && typeof value === "object" && !Array.isArray(value)) {
    return value as Record<string, unknown>
  }
  return {}
}

function required(params: Record<string, unknown>, key: string) {
  const value = params[key]
  if (typeof value !== "string" || value.length === 0) {
    throw new Error(`${key} manquant`)
  }
  return value
}
