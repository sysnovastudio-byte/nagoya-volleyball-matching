// 点検用の問い合わせ（supabase/checks/inspection.sql）の試験（docs/13 の3-5、PR 10。docs/06 の12章）
//
// GitHub Actions の「DB の試験」で、ほかの試験をすべて流した後の手元の DB に対して動かす。
// 秘密の値は使わず、開発用・本番用のプロジェクトにはつながない。
//
// 確かめること：
// - ほかの試験が残した行を含め、問題のない DB では1行も返さない
// - わざと作った問題（plant_problems.sql）を、点検のすべての種類で見つける（試験が誤りを見つけられる）
// - わざと作った問題は取り消しで消え、点検の後に残らない
//
// 使い方：node supabase/tests/checks/inspection.mjs（`supabase start` の後）

import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import pg from "pg";

const status = JSON.parse(
  execFileSync("npx", ["supabase", "status", "-o", "json"], {
    encoding: "utf8",
    shell: process.platform === "win32",
  }),
);
if (!status.DB_URL) {
  console.log("not ok - supabase status の出力に DB_URL がない");
  process.exit(1);
}

const inspection = readFileSync(new URL("../../checks/inspection.sql", import.meta.url), "utf8");
const plant = readFileSync(new URL("./plant_problems.sql", import.meta.url), "utf8");
// 点検の名前（inspection.sql の select '<名前>'）。どれも、わざと作った問題で見つかる必要がある
const names = [...inspection.matchAll(/^select '([a-z_]+)'/gm)].map((m) => m[1]);

let failures = 0;
let count = 0;
function check(ok, name, detail) {
  count += 1;
  console.log(`${ok ? "ok" : "not ok"} ${count} - ${name}`);
  if (!ok) {
    failures += 1;
    if (detail !== undefined) console.log(`# ${JSON.stringify(detail).slice(0, 1000)}`);
  }
}

const db = new pg.Client({ connectionString: status.DB_URL });
await db.connect();
try {
  check(names.length >= 20, "点検の名前を読み取れる", names);

  const clean = await db.query(inspection);
  check(clean.rows.length === 0, "問題のない DB では1行も返さない", clean.rows);

  await db.query("begin");
  try {
    await db.query(plant);
    const found = new Set((await db.query(inspection)).rows.map((r) => r.check));
    for (const name of names) check(found.has(name), `わざと作った問題を見つける：${name}`);
  } finally {
    await db.query("rollback");
  }

  const after = await db.query(inspection);
  check(after.rows.length === 0, "取り消した後は、また1行も返さない", after.rows);
} finally {
  await db.end();
}

console.log(`1..${count}`);
if (failures > 0) {
  console.log(`# ${failures} 件失敗`);
  process.exit(1);
}
