// A small D1 stand-in on node:sqlite, enough for these tests (prepare/bind/first/all/run/batch).
import { DatabaseSync } from "node:sqlite";
import { readFileSync, readdirSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

type Row = Record<string, unknown>;

class Stmt {
  private args: unknown[] = [];
  constructor(
    private db: DatabaseSync,
    private sql: string,
  ) {}
  bind(...args: unknown[]): Stmt {
    const s = new Stmt(this.db, this.sql);
    s.args = args.map((a) => (a === undefined ? null : typeof a === "boolean" ? (a ? 1 : 0) : a));
    return s;
  }
  private prep() {
    return this.db.prepare(this.sql);
  }
  async first<T = Row>(col?: string): Promise<T | null> {
    const r = this.prep().get(...(this.args as never[])) as Row | undefined;
    if (!r) return null;
    return (col ? r[col] : { ...r }) as T;
  }
  async all<T = Row>() {
    const rows = this.prep().all(...(this.args as never[])) as Row[];
    return { results: rows.map((r) => ({ ...r })) as T[], success: true, meta: { changes: 0 } };
  }
  async run() {
    if (/\breturning\b/i.test(this.sql)) {
      const rows = this.prep().all(...(this.args as never[]));
      return { results: rows, success: true, meta: { changes: rows.length } };
    }
    const r = this.prep().run(...(this.args as never[]));
    return { results: [], success: true, meta: { changes: Number(r.changes), last_row_id: Number(r.lastInsertRowid) } };
  }
}

export class FakeD1 {
  db: DatabaseSync;
  constructor() {
    this.db = new DatabaseSync(":memory:");
    this.db.exec("PRAGMA foreign_keys = ON");
    const dir = join(dirname(fileURLToPath(import.meta.url)), "..", "migrations");
    for (const f of readdirSync(dir).filter((n) => n.endsWith(".sql")).sort()) this.db.exec(readFileSync(join(dir, f), "utf8"));
  }
  prepare(sql: string): Stmt {
    return new Stmt(this.db, sql);
  }
  async batch(stmts: Stmt[]) {
    this.db.exec("BEGIN");
    try {
      const out = [];
      for (const s of stmts) out.push(await s.run());
      this.db.exec("COMMIT");
      return out;
    } catch (e) {
      this.db.exec("ROLLBACK");
      throw e;
    }
  }
  async exec(sql: string) {
    this.db.exec(sql);
    return { count: 0, duration: 0 };
  }
}
