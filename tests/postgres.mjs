// Consumes only the temporary cluster created by compare.sh.
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { userInfo } from 'node:os'
import { Client } from 'pg'

const [socket, input] = process.argv.slice(2)
assert.match(socket, /^\/tmp\/effect-sql\.[a-zA-Z0-9]+$/)
const { schema, postgres } = JSON.parse(readFileSync(input, 'utf8'))
const client = new Client({
  host: socket, user: userInfo().username, port: 5432, database: 'postgres',
  ssl: false, connectionTimeoutMillis: 5000,
})
await client.connect()
try {
  const { rows: [{ server_version: version }] } = await client.query('SHOW server_version')
  await client.query('BEGIN')
  await client.query(schema)
  for (const [text, values, expected] of postgres) {
    const { rows } = await client.query({ text, values, rowMode: 'array' })
    assert.deepEqual(rows.map(([value]) => value), expected)
  }
  const { rows } = await client.query("SELECT count(*)::int AS n FROM migrations WHERE name = 'revised'")
  assert.deepEqual(rows, [{ n: 512 }])
  await client.query('ROLLBACK')
  console.log(`PASS PostgreSQL ${version} executed ${postgres.length} queries`)
} finally {
  await client.end()
}
