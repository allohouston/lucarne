import { EJSON } from "bson"
import { MongoClient } from "mongodb"

const pageLimit = 50
const maxLimit = 200

let client: MongoClient | null = null

export async function connect(uri: string) {
  if (client) {
    await client.close()
    client = null
  }
  const next = new MongoClient(uri, { serverSelectionTimeoutMS: 4000 })
  await next.connect()
  client = next
}

export async function listDatabases(): Promise<string[]> {
  const result = await requireClient().db().admin().listDatabases()
  return result.databases.map((database) => database.name).sort()
}

export async function listCollections(database: string): Promise<string[]> {
  const collections = await requireClient().db(database).listCollections().toArray()
  return collections.map((collection) => collection.name).sort()
}

export async function findDocuments(database: string, collection: string, limit: number) {
  const documents = await requireClient()
    .db(database)
    .collection(collection)
    .find({})
    .limit(clampLimit(limit))
    .toArray()
  return EJSON.serialize(documents)
}

function requireClient() {
  if (!client) throw new Error("aucune connexion")
  return client
}

function clampLimit(limit: number) {
  if (!Number.isFinite(limit) || limit < 1) return pageLimit
  return Math.min(Math.floor(limit), maxLimit)
}
