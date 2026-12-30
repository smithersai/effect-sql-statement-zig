import assert from 'node:assert/strict'
import { readFileSync, writeFileSync } from 'node:fs'
import { DatabaseSync } from 'node:sqlite'
import * as S from 'effect/sql/Statement'
import * as Pg from '@effect/sql-pg/PgClient'

const lines = readFileSync(process.argv[2], 'utf8').trimEnd().split('\n')
assert.equal(lines.length, 8192)
const sqlite = new DatabaseSync(':memory:')
const schema = `
  CREATE TABLE items (id INTEGER PRIMARY KEY, kind TEXT);
  INSERT INTO items VALUES (0,'first'),(1,'a"b'),(2,NULL),(3,'?'),(4,''),(5,'café 🍵');
  CREATE TABLE migrations (migration_id INTEGER PRIMARY KEY, name TEXT);
`
sqlite.exec(schema)
const ids = [0, 1, 2, 3, 4, 5]
const kinds = ['first', 'a"b', null, '?', '', 'café 🍵']
const postgres = []
const groupShapes = new Set()
let line = 0, executed = 0

function decode(param) {
  assert.equal(Object.keys(param).length, 1)
  if ('null' in param) return null
  if ('integer' in param) return param.integer
  if ('text' in param) return param.text
  assert.fail('Unexpected parameter type')
}

for (const compiler of [S.makeCompilerSqlite(), Pg.makeCompiler()]) {
  // Only compile. Never acquire a connection through Effect.
  const sql = S.make({}, compiler, [])
  const pg = compiler.dialect === 'pg'
  for (let index = 0; index < 512; index++) {
    const name = ['first', 'a"b', 'café 🍵', "x' ) --", '?', 'a.b', 'name', ''][Math.floor(index / 5) % 8]
    const table = ['migrations', 'db.migrations', 'new"table', '更新'][Math.floor(index / 7) % 4]
    const row = { migration_id: index, name }
    const rows = index % 2 ? [row, { migration_id: -1, name: null }] : [row]
    const selected = [index, 0, 2, 3].slice(0, index % 5)
    const member = sql.in('r.id', selected)
    const byKind = sql`r.kind = ${name}`
    const width = Math.floor(index / 4) % 4
    groupShapes.add(width * 4 + index % 4)
    const group = sql.or([member, byKind, 'r.kind IS NULL'].slice(0, width))
    const filters = sql.and([group, 'r.id >= 2', 'r.id <> 4'].slice(0, index % 4))
    const queries = [
      sql`SELECT id FROM items r WHERE ${member} ORDER BY id`,
      sql`SELECT id FROM items WHERE id NOT IN ${sql.in(selected)} ORDER BY id`,
      sql`SELECT id FROM items WHERE id IN ${sql.in(selected)} ORDER BY id`,
      sql`SELECT id FROM items r WHERE ${filters} ORDER BY id`,
      sql`INSERT INTO ${sql(table)} ${sql.insert(rows)} RETURNING ${sql('name')}`,
      sql`UPDATE migrations SET ${sql.update({ ...row, name: 'revised' }, ['migration_id'])} WHERE migration_id = ${index} RETURNING name`,
      sql`SELECT ${sql.csv([sql`${sql(table)}`, sql`${index}`])} WHERE ${group} OR ${group} LIMIT ${index}`,
      sql`INSERT INTO ${sql('migrations')} ${sql.insert(row)} RETURNING name`,
    ]
    const compiled = queries.map((query, i) => {
      const [statement, params] = JSON.parse(lines[line++])
      const actual = [statement, params.map(decode)]
      assert.deepEqual(actual, query.compile(true), `${compiler.dialect} case ${index}/${i}`)
      return actual
    })

    // Compute the expected rows from the fixture, independently of the SQL text.
    const hasId = id => selected.includes(id)
    const combined = id => {
      const flags = [hasId(id), kinds[id] === name, kinds[id] === null]
      const any = width === 0 || flags.slice(0, width).some(Boolean)
      return [any, id >= 2, id !== 4].slice(0, index % 4).every(Boolean)
    }
    const matches = ids.filter(hasId)
    const cases = [
      [0, matches], [1, ids.filter(id => !hasId(id))], [2, matches], [3, ids.filter(combined)],
      [7, [name]], [5, ['revised']],
    ]
    for (const [i, expected] of cases) {
      const [statement, params] = compiled[i]
      if (pg) {
        postgres.push([statement, params, expected])
      } else {
        const rows = sqlite.prepare(statement).all(...params)
        assert.deepEqual(rows.map(row => Object.values(row)[0]), expected)
        executed++
      }
    }
  }
}
assert.equal(sqlite.prepare("SELECT count(*) AS n FROM migrations WHERE name = 'revised'").get().n, 512)
sqlite.close()
assert.equal(executed, 3072)
assert.equal(line, lines.length)
assert.equal(postgres.length, 3072)
assert.equal(groupShapes.size, 16)
if (process.argv[3]) writeFileSync(process.argv[3], JSON.stringify({ schema, postgres }), { flag: 'wx' })
console.log(`PASS ${process.version} Effect 4.1.1 matched ${line} statements with binds, executed ${executed} SQLite queries`)
