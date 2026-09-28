import readline from "node:readline"
import { stdin, stdout, stderr } from "node:process"
import type { Document } from "mongodb"
import {
  aggregateDocuments,
  connect,
  deleteDocument,
  disconnect,
  explainFind,
  countDocuments,
  findDocuments,
  insertDocument,
  listCollections,
  listDatabases,
  listIndexes,
  replaceDocument,
  updateDocument,
} from "./mongo.ts"
import { localUri, openTunnel, type SSHRequest } from "./tunnel.ts"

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
      await connectSession(params)
      return { ok: true }
    case "connections.disconnect":
      await disconnect(required(params, "connection"))
      return { ok: true }
    case "databases.list":
      return await listDatabases(required(params, "connection"))
    case "collections.list":
      return await listCollections(required(params, "connection"), required(params, "database"))
    case "documents.find":
      return {
        documents: await findDocuments(
          required(params, "connection"),
          required(params, "database"),
          required(params, "collection"),
          typeof params.limit === "number" ? params.limit : 50,
          optionalObject(params, "filter"),
          optionalObject(params, "projection"),
          optionalObject(params, "sort"),
          typeof params.skip === "number" ? params.skip : 0,
        ),
      }
    case "documents.count":
      return {
        count: await countDocuments(
          required(params, "connection"),
          required(params, "database"),
          required(params, "collection"),
          optionalObject(params, "filter"),
        ),
      }
    case "documents.insert":
      return await insertDocument(
        required(params, "connection"),
        required(params, "database"),
        required(params, "collection"),
        objectParam(params, "document"),
      )
    case "documents.update":
      return await updateDocument(
        required(params, "connection"),
        required(params, "database"),
        required(params, "collection"),
        requiredValue(params, "id"),
        optionalObject(params, "set"),
        optionalObject(params, "unset"),
      )
    case "documents.delete":
      return await deleteDocument(
        required(params, "connection"),
        required(params, "database"),
        required(params, "collection"),
        requiredValue(params, "id"),
      )
    case "documents.replace":
      return await replaceDocument(
        required(params, "connection"),
        required(params, "database"),
        required(params, "collection"),
        requiredValue(params, "id"),
        objectParam(params, "document"),
      )
    case "aggregate.run":
      return {
        documents: await aggregateDocuments(
          required(params, "connection"),
          required(params, "database"),
          required(params, "collection"),
          arrayParam(params, "pipeline"),
        ),
      }
    case "indexes.list":
      return {
        indexes: await listIndexes(
          required(params, "connection"),
          required(params, "database"),
          required(params, "collection"),
        ),
      }
    case "explain.find":
      return {
        explain: await explainFind(
          required(params, "connection"),
          required(params, "database"),
          required(params, "collection"),
          typeof params.limit === "number" ? params.limit : 50,
          optionalObject(params, "filter"),
        ),
      }
    default:
      throw new Error(`methode inconnue: ${method}`)
  }
}

async function connectSession(params: Record<string, unknown>) {
  const id = required(params, "connection")
  let uri = required(params, "uri")
  const ssh = sshFrom(params)
  let closeTunnel: (() => Promise<void>) | undefined
  if (ssh) {
    if (uri.startsWith("mongodb+srv:")) throw new Error("le tunnel ne gère pas mongodb+srv")
    const tunnel = await openTunnel(ssh)
    closeTunnel = tunnel.close
    try {
      uri = localUri(uri, tunnel.port)
    } catch (error) {
      await tunnel.close()
      throw error
    }
  }
  try {
    await connect(id, uri, authFrom(params), params.readOnly === true, closeTunnel, ssh !== undefined)
  } catch (error) {
    await closeTunnel?.()
    throw error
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

function requiredValue(params: Record<string, unknown>, key: string) {
  if (params[key] === undefined) throw new Error(`${key} manquant`)
  return params[key]
}

function objectParam(params: Record<string, unknown>, key: string) {
  const value = optionalObject(params, key)
  if (!value) throw new Error(`${key} manquant`)
  return value
}

function arrayParam(params: Record<string, unknown>, key: string): Document[] {
  const value = params[key]
  if (!Array.isArray(value)) throw new Error(`${key} requis`)
  return value as Document[]
}

function optionalObject(params: Record<string, unknown>, key: string) {
  const value = params[key]
  if (value === undefined) return undefined
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new Error(`${key} illisible`)
  }
  return value as Record<string, unknown>
}

function authFrom(params: Record<string, unknown>) {
  const user = params.user
  if (typeof user !== "string" || user.length === 0) return undefined
  return { user, password: typeof params.password === "string" ? params.password : "" }
}

function sshFrom(params: Record<string, unknown>): SSHRequest | undefined {
  const value = params.ssh
  if (value === undefined) return undefined
  if (!value || typeof value !== "object" || Array.isArray(value)) throw new Error("ssh illisible")
  const ssh = value as Record<string, unknown>
  const port = ssh.mongoPort
  if (typeof port !== "number" || port < 1 || port > 65535) throw new Error("port Mongo manquant")
  return {
    host: required(ssh, "host"),
    user: typeof ssh.user === "string" && ssh.user ? ssh.user : undefined,
    mongoHost: required(ssh, "mongoHost"),
    mongoPort: port,
    password: typeof ssh.password === "string" && ssh.password ? ssh.password : undefined,
    passphrase: typeof ssh.passphrase === "string" && ssh.passphrase ? ssh.passphrase : undefined,
    identityFile: typeof ssh.identityFile === "string" && ssh.identityFile ? ssh.identityFile : undefined,
  }
}
