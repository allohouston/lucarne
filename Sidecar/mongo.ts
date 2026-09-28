import { EJSON } from "bson"
import { MongoClient, type Document } from "mongodb"

const pageLimit = 50
const maxLimit = 200

type Session = {
  client: MongoClient
  readOnly: boolean
  closeTunnel?: () => Promise<void>
}

const sessions = new Map<string, Session>()

export async function connect(
  id: string,
  uri: string,
  auth: { user: string; password: string } | undefined,
  nextReadOnly: boolean,
  closeTunnel?: () => Promise<void>,
) {
  await disconnect(id)
  const next = new MongoClient(uri, {
    serverSelectionTimeoutMS: 4000,
    auth: auth ? { username: auth.user, password: auth.password } : undefined,
  })
  try {
    await next.connect()
  } catch (error) {
    await next.close()
    throw error
  }
  sessions.set(id, { client: next, readOnly: nextReadOnly, closeTunnel })
}

export async function disconnect(id: string) {
  const session = sessions.get(id)
  if (!session) return
  sessions.delete(id)
  await session.client.close()
  if (session.closeTunnel) await session.closeTunnel()
}

export async function listDatabases(id: string): Promise<string[]> {
  const result = await requireSession(id).client.db().admin().listDatabases()
  return result.databases.map((database) => database.name).sort()
}

export async function listCollections(id: string, database: string): Promise<string[]> {
  const collections = await requireSession(id).client.db(database).listCollections().toArray()
  return collections.map((collection) => collection.name).sort()
}

export async function findDocuments(id: string, database: string, collection: string, limit: number) {
  const documents = await requireSession(id)
    .client.db(database)
    .collection(collection)
    .find({})
    .limit(clampLimit(limit))
    .toArray()
  return EJSON.serialize(documents)
}

export async function insertDocument(id: string, database: string, collection: string, document: Document) {
  const session = requireSession(id)
  assertWritable(session)
  const result = await session.client
    .db(database)
    .collection(collection)
    .insertOne(EJSON.deserialize(document) as Document)
  return { insertedId: EJSON.serialize(result.insertedId) }
}

export async function updateDocument(
  id: string,
  database: string,
  collection: string,
  documentId: unknown,
  set?: Document,
  unset?: Document,
) {
  const session = requireSession(id)
  assertWritable(session)
  const update: Document = {}
  if (set && Object.keys(set).length > 0) update.$set = EJSON.deserialize(set)
  if (unset && Object.keys(unset).length > 0) update.$unset = unset
  if (Object.keys(update).length === 0) return { matchedCount: 0, modifiedCount: 0 }
  const result = await session.client
    .db(database)
    .collection(collection)
    .updateOne({ _id: decodeValue(documentId) }, update)
  return { matchedCount: result.matchedCount, modifiedCount: result.modifiedCount }
}

export async function deleteDocument(id: string, database: string, collection: string, documentId: unknown) {
  const session = requireSession(id)
  assertWritable(session)
  const result = await session.client
    .db(database)
    .collection(collection)
    .deleteOne({ _id: decodeValue(documentId) })
  return { deletedCount: result.deletedCount }
}

function requireSession(id: string) {
  const session = sessions.get(id)
  if (!session) throw new Error("aucune connexion")
  return session
}

function assertWritable(session: Session) {
  if (session.readOnly) throw new Error("lecture seule")
}

function decodeValue(value: unknown) {
  if (value && typeof value === "object") return EJSON.deserialize(value as Document)
  return value
}

function clampLimit(limit: number) {
  if (!Number.isFinite(limit) || limit < 1) return pageLimit
  return Math.min(Math.floor(limit), maxLimit)
}
