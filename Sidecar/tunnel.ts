import { readFileSync, existsSync } from "node:fs"
import { createServer, type AddressInfo, type Socket } from "node:net"
import { homedir } from "node:os"
import { join } from "node:path"
import { Client, type ClientChannel, type ConnectConfig } from "ssh2"

export type SSHRequest = {
  host: string
  user?: string
  mongoHost: string
  mongoPort: number
  password?: string
  passphrase?: string
  identityFile?: string
}

export type ResolvedHost = {
  hostname: string
  port: number
  user?: string
  identityFiles: string[]
  proxyJump?: string
}

type Block = {
  patterns: string[]
  values: Record<string, string>
  identityFiles: string[]
}

export function localUri(uri: string, port: number) {
  if (uri.startsWith("mongodb+srv:")) throw new Error("le tunnel ne gère pas mongodb+srv")
  const match = uri.match(/^(mongodb:\/\/)([^@/]+@)?([^/?]+)(.*)$/)
  if (!match) throw new Error("uri illisible")
  return `${match[1]}${match[2] ?? ""}127.0.0.1:${port}${match[4]}`
}

export function resolveHost(config: string, name: string): ResolvedHost {
  const block = parseBlocks(config).find((candidate) => candidate.patterns.includes(name))
  if (!block) return { hostname: name, port: 22, identityFiles: [] }
  const port = Number(block.values.port ?? 22)
  return {
    hostname: block.values.hostname ?? name,
    port: Number.isInteger(port) && port > 0 ? port : 22,
    user: block.values.user,
    identityFiles: block.identityFiles,
    proxyJump: block.values.proxyjump,
  }
}

export function resolveJump(config: string, value: string): ResolvedHost {
  if (value.includes(",")) throw new Error("un seul ProxyJump")
  if (/\s/.test(value)) throw new Error("ProxyJump illisible")
  const match = value.match(/^(?:([^@]+)@)?([^:]+)(?::(\d+))?$/)
  if (!match) throw new Error("ProxyJump illisible")
  const resolved = resolveHost(config, match[2])
  if (match[1]) resolved.user = match[1]
  if (match[3]) resolved.port = Number(match[3])
  return resolved
}

export async function openTunnel(request: SSHRequest) {
  const configPath = join(homedir(), ".ssh", "config")
  const config = existsSync(configPath) ? readFileSync(configPath, "utf8") : ""
  const targetHost = resolveHost(config, request.host)
  if (request.user) targetHost.user = request.user
  let jump: Client | undefined
  let target: Client | undefined
  try {
    if (targetHost.proxyJump) {
      if (/[\s,]/.test(targetHost.proxyJump)) throw new Error("un seul ProxyJump")
      jump = await openClient(resolveJump(config, targetHost.proxyJump), request)
      const sock = await forward(jump, targetHost.hostname, targetHost.port)
      target = await openClient(targetHost, request, sock)
    } else {
      target = await openClient(targetHost, request)
    }
    const mongoHost = request.mongoHost == "localhost" || request.mongoHost == "::1" ? "127.0.0.1" : request.mongoHost
    return await listen(target, jump, mongoHost, request.mongoPort)
  } catch (error) {
    target?.end()
    jump?.end()
    throw error
  }
}

function parseBlocks(text: string) {
  const blocks: Block[] = []
  let current: Block | undefined
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.replace(/#.*$/, "").trim()
    if (!line) continue
    const match = line.match(/^(\S+)\s+(.+)$/)
    if (!match) continue
    const key = match[1].toLowerCase()
    const value = match[2].trim().replace(/^"(.*)"$/, "$1")
    if (key === "host") {
      current = { patterns: value.split(/\s+/), values: {}, identityFiles: [] }
      blocks.push(current)
      continue
    }
    if (!current) continue
    if (key === "identityfile") current.identityFiles.push(expandHome(value))
    else if (current.values[key] === undefined) current.values[key] = value
  }
  return blocks
}

function expandHome(path: string) {
  if (path === "~") return homedir()
  if (path.startsWith("~/")) return join(homedir(), path.slice(2))
  return path
}

function openClient(resolved: ResolvedHost, request: SSHRequest, sock?: ClientChannel) {
  const client = new Client()
  const options = connectConfig(resolved, request)
  if (sock) options.sock = sock
  return new Promise<Client>((resolve, reject) => {
    client.once("ready", () => resolve(client))
    client.once("error", (error) => reject(new Error(sshMessage(error))))
    client.connect(options)
  })
}

function connectConfig(resolved: ResolvedHost, request: SSHRequest): ConnectConfig {
  if (!resolved.user) throw new Error("utilisateur SSH manquant")
  const options: ConnectConfig = {
    host: resolved.hostname,
    port: resolved.port,
    username: resolved.user,
    readyTimeout: 15000,
  }
  const requested = request.identityFile ? expandHome(request.identityFile) : undefined
  const identity = [requested, ...resolved.identityFiles].find((file) => file && existsSync(file))
  if (identity) {
    try {
      options.privateKey = readFileSync(identity)
    } catch {
      throw new Error("clé SSH illisible")
    }
    if (request.passphrase) options.passphrase = request.passphrase
  } else if (request.password) {
    options.password = request.password
  } else {
    throw new Error("clé ou mot de passe SSH manquant")
  }
  return options
}

function forward(client: Client, host: string, port: number) {
  return new Promise<ClientChannel>((resolve, reject) => {
    client.forwardOut("127.0.0.1", 0, host, port, (error, stream) => {
      if (error || !stream) reject(error ?? new Error("forward SSH refusé"))
      else resolve(stream)
    })
  })
}

function listen(target: Client, jump: Client | undefined, mongoHost: string, mongoPort: number) {
  const sockets = new Set<Socket>()
  const server = createServer((socket) => {
    sockets.add(socket)
    socket.on("close", () => sockets.delete(socket))
    target.forwardOut("127.0.0.1", 0, mongoHost, mongoPort, (error, stream) => {
      if (error || !stream) {
        const message = error instanceof Error ? error.message : "forward SSH refusé"
        process.stderr.write(`tunnel: ${message}\n`)
        socket.destroy()
        return
      }
      socket.on("error", () => stream.end())
      stream.on("error", () => socket.end())
      socket.pipe(stream).pipe(socket)
    })
  })
  return new Promise<{ port: number; close: () => Promise<void> }>((resolve, reject) => {
    server.once("error", reject)
    server.listen(0, "127.0.0.1", () => {
      const address = server.address() as AddressInfo
      resolve({
        port: address.port,
        close: () =>
          new Promise((done) => {
            for (const socket of sockets) socket.destroy()
            server.close(() => {
              target.end()
              jump?.end()
              done()
            })
          }),
      })
    })
  })
}

function sshMessage(error: unknown) {
  const message = error instanceof Error ? error.message : "tunnel SSH"
  if (message.includes("authentication")) return "authentification SSH refusée"
  if (message.includes("passphrase") || message.includes("privateKey") || message.includes("Cannot parse")) {
    return "passphrase ou clé SSH refusée"
  }
  if (message.includes("ENOTFOUND") || message.includes("ETIMEDOUT") || message.includes("ECONNREFUSED")) {
    return "hôte SSH injoignable"
  }
  return message
}
