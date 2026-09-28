import { Binary, Decimal128, Long, MongoClient, ObjectId } from "mongodb"
import {
  aggregateDocuments,
  connect,
  disconnect,
  explainFind,
  countDocuments,
  findDocuments,
  insertDocument,
  listIndexes,
  replaceDocument,
  updateDocument,
} from "./mongo.ts"

const uri = "mongodb://127.0.0.1:27018"
const dbName = "mongoexplorer_test"

function check(condition: boolean, message: string) {
  if (!condition) throw new Error(message)
}

const raw = new MongoClient(uri)
await raw.connect()
const db = raw.db(dbName)
await db.dropDatabase()
const id = new ObjectId()
const when = new Date("2020-01-02T03:04:05.000Z")
await db.collection("types").insertOne({
  _id: id,
  name: "avant",
  when,
  count: Long.fromNumber(42),
  price: Decimal128.fromString("1.50"),
  blob: new Binary(Buffer.from("hi")),
  nested: { city: "Lyon" },
})
await db.collection("types").createIndex({ name: 1 })
await raw.close()

await connect("t", uri, undefined, false)
const oid = { $oid: id.toHexString() }
await updateDocument("t", dbName, "types", oid, { name: "apres" })
const found = (await findDocuments(
  "t",
  dbName,
  "types",
  10,
  { name: "apres" },
  { name: 1, when: 1, count: 1, price: 1, blob: 1, nested: 1 },
  { name: 1 },
)) as Record<string, any>[]
const doc = found[0]
check(doc?._id?.$oid === id.toHexString(), "oid " + JSON.stringify(doc?._id))
check(JSON.stringify(doc?.when).includes("2020-01-02"), "date " + JSON.stringify(doc?.when))
check(doc?.name === "apres", "name")
check(String(doc?.count?.$numberLong ?? doc?.count) === "42", "long " + JSON.stringify(doc?.count))
check(JSON.stringify(doc?.price).includes("1.5"), "decimal " + JSON.stringify(doc?.price))
check(doc?.nested?.city === "Lyon", "nested")
check(Boolean(doc?.blob?.$binary?.base64), "binary " + JSON.stringify(doc?.blob))

await replaceDocument("t", dbName, "types", oid, { name: "remplace", extra: 1 })
const replaced = (await findDocuments("t", dbName, "types", 10, { _id: oid })) as Record<string, any>[]
check(replaced[0]?._id?.$oid === id.toHexString(), "replace oid")
check(replaced[0]?.name === "remplace", "replace name")
check(replaced[0]?.extra === 1, "replace extra")
check(replaced[0]?.when === undefined, "replace dropped date")

const aggregated = (await aggregateDocuments("t", dbName, "types", [{ $match: { name: "remplace" } }])) as unknown[]
check(aggregated.length === 1, "aggregate")

const indexes = await listIndexes("t", dbName, "types")
check(JSON.stringify(indexes).includes("name_1"), "index")

const explanation = await explainFind("t", dbName, "types", 10, { name: "remplace" })
check(JSON.stringify(explanation).includes("name_1"), "explain")

await insertDocument("t", dbName, "types", { name: "page-a" })
await insertDocument("t", dbName, "types", { name: "page-b" })
const skipped = (await findDocuments("t", dbName, "types", 1, {}, undefined, { name: 1 }, 1)) as unknown[]
check(skipped.length === 1, "skip")
const total = await countDocuments("t", dbName, "types", {})
check(total === 3, "count " + total)

await connect("ro", uri, undefined, true)
let rejected = false
try {
  await insertDocument("ro", dbName, "types", { name: "nope" })
} catch (error) {
  rejected = String(error).includes("lecture seule")
}
check(rejected, "readonly")

await disconnect("t")
await disconnect("ro")
const cleanup = new MongoClient(uri)
await cleanup.connect()
await cleanup.db(dbName).dropDatabase()
await cleanup.close()
console.log("ejson-ok")
