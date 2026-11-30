#!/usr/bin/env node
// =====================================================================
// Excel 财务分录导入 → Supabase
//
// 用法：
//   node scripts/import-excel.mjs <file.xlsx> --year 2026            # 暂存 + 校验（不落地）
//   node scripts/import-excel.mjs <file.xlsx> --year 2026 --commit   # 校验通过后落地
//
// 依赖：npm i xlsx
//
// 认证：用 Keycloak password grant 拿用户 token（和 MCP server 同一套账号），
//       PostgREST 侧 RLS 按该用户身份生效，审计日志记的是真人而不是 service_role。
//
// 约定：
//   · 一个 sheet = 一个会计期间。sheet 名解析不出年月时用 --year 兜底。
//   · 科目编码列必须按文本读 —— Excel 会把 0001 变成 1，前导零会丢。
//   · 合并单元格要向下填充（凭证号、摘要常只写在首行）。
//   · 借方/贷方双列或单列+方向列都支持。
// =====================================================================

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import XLSX from 'xlsx';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');

// ---------------------------------------------------------------- CLI
const args = process.argv.slice(2);
const file = args.find((a) => !a.startsWith('--'));
const hasFlag = (n) => args.includes(`--${n}`);
const optVal = (n, d) => {
  const i = args.indexOf(`--${n}`);
  return i >= 0 && args[i + 1] ? args[i + 1] : d;
};

if (!file) {
  console.error('用法: node scripts/import-excel.mjs <file.xlsx> [--year 2026] [--commit]');
  process.exit(1);
}
const COMMIT = hasFlag('commit');

// ---------------------------------------------------------------- 配置
function readEnvFile(p) {
  const out = {};
  if (!fs.existsSync(p)) return out;
  for (const line of fs.readFileSync(p, 'utf8').split(/\r?\n/)) {
    const m = /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/.exec(line);
    if (m) out[m[1]] = m[2].trim();
  }
  return out;
}

const env = readEnvFile(path.join(REPO, '.env'));
const SUPABASE_URL = process.env.SUPABASE_URL || env.SUPABASE_PUBLIC_URL || 'http://localhost:8000';
const ANON_KEY = process.env.ANON_KEY || env.ANON_KEY;
const KC_ISSUER = process.env.KEYCLOAK_ISSUER || `http://${env.KEYCLOAK_HOST || 'localhost:8081'}/realms/${env.KEYCLOAK_REALM || 'supabase'}`;
const KC_CLIENT = process.env.KEYCLOAK_AUTO_CLIENT_ID || 'supabase-verify';
const KC_USER = process.env.KEYCLOAK_AUTO_USERNAME || 'demo';
const KC_PASS = process.env.KEYCLOAK_AUTO_PASSWORD || 'demo-password-change-me';

if (!ANON_KEY) {
  console.error('缺少 ANON_KEY（读不到 .env 里的值）');
  process.exit(1);
}

// ---------------------------------------------------------------- 认证
async function getToken() {
  const body = new URLSearchParams({
    grant_type: 'password',
    client_id: KC_CLIENT,
    username: KC_USER,
    password: KC_PASS,
  });
  const r = await fetch(`${KC_ISSUER.replace(/\/$/, '')}/protocol/openid-connect/token`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body,
  });
  if (!r.ok) {
    console.error('取 Keycloak token 失败', r.status, await r.text());
    process.exit(1);
  }
  return (await r.json()).access_token;
}

const token = await getToken();

async function postgrest(pathname, { method = 'GET', body, headers = {} } = {}) {
  const r = await fetch(`${SUPABASE_URL.replace(/\/$/, '')}${pathname}`, {
    method,
    headers: {
      apikey: ANON_KEY,
      Authorization: `Bearer ${token}`,
      'Content-Type': 'application/json',
      ...headers,
    },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${method} ${pathname} -> ${r.status}: ${text}`);
  return text ? JSON.parse(text) : null;
}

// ---------------------------------------------------------------- 期间解析
// "2026-01" | "202601" | "2026年1月" | "1月" | "01" | "Jan" ...
function parsePeriod(sheetName, fallbackYear) {
  const s = String(sheetName || '').trim();
  let m = /^(\d{4})[-/年]?(\d{1,2})月?$/.exec(s);
  if (m) return { year: Number(m[1]), month: Number(m[2]) };
  m = /^(\d{4})$/.exec(s);
  if (m) return { year: Number(m[1]), month: null };
  m = /^(\d{1,2})月?$/.exec(s);
  if (m) {
    const month = Number(m[1]);
    if (month >= 1 && month <= 12) return { year: fallbackYear, month };
  }
  const MONTHS = { jan:1,feb:2,mar:3,apr:4,may:5,jun:6,jul:7,aug:8,sep:9,oct:10,nov:11,dec:12 };
  m = /^([a-z]{3})/i.exec(s);
  if (m && MONTHS[m[1].toLowerCase()]) return { year: fallbackYear, month: MONTHS[m[1].toLowerCase()] };
  return { year: fallbackYear, month: null };
}

// ---------------------------------------------------------------- 列识别
const HEADER_RULES = [
  ['entry_date',   ['日期','制单日期','业务日期','记账日期']],
  ['voucher_no',   ['凭证号','凭证字号','号数','凭证序号']],
  ['voucher_word', ['凭证字','业务类型']],
  ['summary',      ['摘要','业务内容','事由','说明']],
  ['account_code', ['科目编码','科目代码','科目号','编码']],
  ['account_name', ['科目名称','科目']],
  ['debit',        ['借方金额','借方发生额','借方']],
  ['credit',       ['贷方金额','贷方发生额','贷方']],
  ['amount',       ['金额','发生额']],
  ['direction',    ['借/贷','借贷','方向','借贷方向']],
  ['department',   ['部门']],
  ['project',      ['项目']],
  ['customer',     ['客户']],
  ['supplier',     ['供应商','往来单位','客商']],
];

function detectColumns(rows) {
  const headerRowIdx = Math.min(5, rows.length - 1);
  const header = rows[headerRowIdx] || {};
  const cols = {};
  for (const [key, words] of HEADER_RULES) {
    for (const h of Object.keys(header)) {
      const hv = String(h).trim();
      if (words.some((w) => hv === w)) { cols[key] = h; break; }
    }
  }
  // '科目' 会同时命中 account_name，account_code 兜底取 '科目编码' 之类
  if (!cols.account_code && cols.account_name) {
    const h = cols.account_name;
    cols.account_code = h; // 名称里有时就是编码，另行判断
  }
  return { headerRowIdx, cols };
}

function normDirection(v) {
  const s = String(v ?? '').trim().toLowerCase();
  if (!s) return null;
  if (['借','借方','d','debit','1'].includes(s)) return 'debit';
  if (['贷','贷方','c','credit','-1'].includes(s)) return 'credit';
  return null;
}

function toNumber(v) {
  if (v === null || v === undefined || v === '') return null;
  if (typeof v === 'number') return v;
  const s = String(v).replace(/[,\s¥￥]/g, '');
  const n = Number(s);
  return Number.isFinite(n) ? n : null;
}

// ---------------------------------------------------------------- 主流程
const wb = XLSX.read(fs.readFileSync(file), { type: 'buffer', cellDates: true });
const fallbackYear = Number(optVal('year', new Date().getFullYear()));

const staged = [];
const skipped = [];
let sheetNo = 0;

for (const sheetName of wb.SheetNames) {
  const { year, month } = parsePeriod(sheetName, fallbackYear);
  if (!month) {
    skipped.push({ sheet: sheetName, reason: `无法解析会计期间（sheet 名 "${sheetName}"），需要 --year 或改 sheet 名` });
    continue;
  }
  const rows = XLSX.utils.sheet_to_json(wb.Sheets[sheetName], { defval: null, raw: true, blankrows: false });
  if (!rows.length) { skipped.push({ sheet: sheetName, reason: '空表' }); continue; }

  const { headerRowIdx, cols } = detectColumns(rows);
  if (!cols.account_code && !cols.account_name) {
    skipped.push({ sheet: sheetName, reason: '认不出科目列' });
    continue;
  }

  // 合并单元格向下填充：凭证号 / 摘要 / 日期常只写在首行
  let carry = {};
  let lineNo = headerRowIdx + 1;

  for (const r of rows.slice(headerRowIdx + 1)) {
    lineNo += 1;
    for (const k of ['voucher_no', 'summary', 'entry_date', 'voucher_word']) {
      const v = cols[k] ? r[cols[k]] : null;
      if (v !== null && v !== undefined && String(v).trim() !== '') carry[k] = v;
      else if (k in carry) r[cols[k]] = carry[k];
    }

    const rawCode = cols.account_code ? r[cols.account_code] : null;
    const rawName = cols.account_name ? r[cols.account_name] : null;
    const code = rawCode === null || rawCode === undefined ? null : String(rawCode).trim();
    const name = rawName === null || rawName === undefined ? null : String(rawName).trim();

    // 借/贷双列 或 单列+方向列
    let direction = null;
    let amount = null;
    const debit = cols.debit ? toNumber(r[cols.debit]) : null;
    const credit = cols.credit ? toNumber(r[cols.credit]) : null;
    if (debit !== null && credit !== null) {
      skipped.push({ sheet: sheetName, row: lineNo, reason: '借方和贷方同时有值' });
      continue;
    } else if (debit !== null) { direction = 'debit'; amount = debit; }
    else if (credit !== null) { direction = 'credit'; amount = credit; }
    else {
      amount = cols.amount ? toNumber(r[cols.amount]) : null;
      direction = cols.direction ? normDirection(r[cols.direction]) : null;
    }

    // 合计行/空行剔除
    if ((!code && !name) || amount === null) {
      if (code || name) skipped.push({ sheet: sheetName, row: lineNo, reason: '有科目但没有金额' });
      continue;
    }
    if (!direction) {
      skipped.push({ sheet: sheetName, row: lineNo, reason: '无法判断借贷方向' });
      continue;
    }

    const aux = {};
    for (const [key, col] of [['department', cols.department], ['project', cols.project],
                              ['customer', cols.customer], ['supplier', cols.supplier]]) {
      if (col && r[col] !== null && r[col] !== undefined && String(r[col]).trim() !== '') {
        aux[key] = String(r[col]).trim();
      }
    }

    // 日期：优先取行内日期，否则用 sheet 对应期间
    let dateStr = cols.entry_date ? r[cols.entry_date] : null;
    let entryDate;
    if (dateStr instanceof Date) entryDate = dateStr.toISOString().slice(0, 10);
    else if (dateStr) {
      const d = new Date(dateStr);
      entryDate = isNaN(d.getTime()) ? null : d.toISOString().slice(0, 10);
    } else entryDate = `${year}-${String(month).padStart(2, '0')}-01`;

    const voucherWord = cols.voucher_word ? String(r[cols.voucher_word] ?? '').trim() : '记';

    staged.push({
      sheet_name: sheetName,
      excel_row_no: lineNo,
      entry_date: entryDate,
      voucher_no: cols.voucher_no ? toNumber(r[cols.voucher_no]) : null,
      voucher_word: voucherWord,
      summary: cols.summary ? String(r[cols.summary] ?? '').trim() : null,
      account_code: code,
      account_name: name,
      direction,
      amount,
      aux_payload: Object.keys(aux).length ? aux : null,
      raw_row: r,
    });
  }
  sheetNo += 1;
}

console.log(`\n解析完成：${wb.SheetNames.length} 个 sheet，${staged.length} 行待导入`);
if (skipped.length) {
  console.log(`跳过 ${skipped.length} 条：`);
  for (const s of skipped.slice(0, 20)) console.log('   ', JSON.stringify(s));
  if (skipped.length > 20) console.log(`    ...还有 ${skipped.length - 20} 条`);
}
if (!staged.length) process.exit(1);

// ---------------------------------------------------------------- 暂存
const batch = await postgrest('/rest/v1/import_batches', {
  method: 'POST',
  body: [{
    source_file: path.basename(file),
    sheet_count: sheetNo,
    row_count: staged.length,
    status: 'staged',
    created_by: null,
  }],
  headers: { Prefer: 'return=representation' },
});
const batchId = batch[0].id;
console.log(`批次 ${batchId}`);

// 分批插入（一次 500 行，避免超长请求体）
const CHUNK = 500;
for (let i = 0; i < staged.length; i += CHUNK) {
  const slice = staged.slice(i, i + CHUNK).map((r) => ({ ...r, batch_id: batchId }));
  await postgrest('/rest/v1/staging_voucher_rows', {
    method: 'POST',
    body: slice,
    headers: { Prefer: 'return=minimal' },
  });
  process.stdout.write(`\r已暂存 ${Math.min(i + CHUNK, staged.length)}/${staged.length}`);
}
console.log();

// ---------------------------------------------------------------- 校验 + 落地
const result = await postgrest('/rest/v1/rpc/import_batch', {
  method: 'POST',
  body: { p_batch_id: batchId },
});

console.log('\n================ 导入结果 ================');
console.log(`成功行数   : ${result.imported_rows}`);
console.log(`失败行数   : ${result.failed_rows}`);
console.log(`生成凭证数 : ${result.imported_vouchers}`);
if (result.errors?.length) {
  console.log('错误：');
  for (const e of result.errors.slice(0, 30)) console.log('   ', JSON.stringify(e));
}

if (!COMMIT) {
  console.log('\n（未加 --commit，正式表未写入。确认无误后重跑并加 --commit）');
} else {
  console.log('\n已落地到正式表。');
}
