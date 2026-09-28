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
  tunneled = false,
) {
  await disconnect(id)
  const next = new MongoClient(uri, {
    serverSelectionTimeoutMS: tunneled ? 20000 : 4000,
    directConnection: tunneled ? true : undefined,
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

export async function findDocuments(
  id: string,
  database: string,
  collection: string,
  limit: number,
  filter?: Document,
  projection?: Document,
  sort?: Document,
  skip = 0,
) {
  let cursor = requireSession(id).client.db(database).collection(collection).find(decodeDocument(filter))
  if (projection) cursor = cursor.project(decodeDocument(projection))
  if (sort) cursor = cursor.sort(decodeDocument(sort) as Record<string, 1 | -1>)
  const documents = await cursor.skip(clampSkip(skip)).limit(clampLimit(limit)).toArray()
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

export async function replaceDocument(
  id: string,
  database: string,
  collection: string,
  documentId: unknown,
  document: Document,
) {
  const session = requireSession(id)
  assertWritable(session)
  const replacement = decodeDocument(document)
  delete replacement._id
  const result = await session.client
    .db(database)
    .collection(collection)
    .replaceOne({ _id: decodeValue(documentId) }, replacement)
  return { matchedCount: result.matchedCount, modifiedCount: result.modifiedCount }
}

export async function aggregateDocuments(id: string, database: string, collection: string, pipeline: Document[]) {
  const stages = pipeline.map((stage) => decodeDocument(stage))
  stages.push({ $limit: maxLimit })
  const documents = await requireSession(id)
    .client.db(database)
    .collection(collection)
    .aggregate(stages)
    .toArray()
  return EJSON.serialize(documents)
}

export async function countDocuments(id: string, database: string, collection: string, filter?: Document) {
  return requireSession(id).client.db(database).collection(collection).countDocuments(decodeDocument(filter))
}

export async function listIndexes(id: string, database: string, collection: string) {
  const indexes = await requireSession(id).client.db(database).collection(collection).indexes()
  return EJSON.serialize(indexes)
}

export async function explainFind(
  id: string,
  database: string,
  collection: string,
  limit: number,
  filter?: Document,
) {
  const explanation = await requireSession(id)
    .client.db(database)
    .collection(collection)
    .find(decodeDocument(filter))
    .limit(clampLimit(limit))
    .explain("executionStats")
  return EJSON.serialize(explanation)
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

function decodeDocument(value?: Document): Document {
  if (!value) return {}
  return EJSON.deserialize(value) as Document
}

function clampSkip(skip: number) {
  if (!Number.isFinite(skip) || skip < 1) return 0
  return Math.min(Math.floor(skip), 10_000_000)
}

function clampLimit(limit: number) {
  if (!Number.isFinite(limit) || limit < 1) return pageLimit
  return Math.min(Math.floor(limit), maxLimit)
}
