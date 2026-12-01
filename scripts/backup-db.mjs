// Read-only full data backup of every ERP table (uses SUPABASE_SERVICE_ROLE_KEY from .env.local).
// Usage: node scripts/backup-db.mjs [outDir]
import { readFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const env = Object.fromEntries(
  readFileSync(new URL("../.env.local", import.meta.url), "utf8")
    .split(/\r?\n/)
    .filter((l) => l.includes("=") && !l.trim().startsWith("#"))
    .map((l) => [l.slice(0, l.indexOf("=")).trim(), l.slice(l.indexOf("=") + 1).trim()])
);

const TABLES = [
  "profiles", "product_categories", "products", "customers", "suppliers",
  "orders", "order_items", "invoices", "payments", "payment_allocations",
  "purchases", "purchase_items", "supplier_payments", "supplier_payment_allocations",
  "stock_movements", "expenses", "settings",
  "notification_templates", "notification_logs", "doc_counters", "audit_log",
];

const KEY = env.SUPABASE_SERVICE_ROLE_KEY;

async function fetchAll(table) {
  const rows = [];
  const page = 1000;
  for (let from = 0; ; from += page) {
    const res = await fetch(`${env.NEXT_PUBLIC_SUPABASE_URL}/rest/v1/${table}?select=*`, {
      headers: { apikey: KEY, Authorization: `Bearer ${KEY}`, Range: `${from}-${from + page - 1}`, "Range-Unit": "items" },
    });
    if (!res.ok) throw new Error(`${table}: HTTP ${res.status} ${(await res.text()).slice(0, 200)}`);
    const data = await res.json();
    rows.push(...data);
    if (data.length < page) return rows;
  }
}

const stamp = new Date().toISOString().replace(/[:.]/g, "-").slice(0, 19);
const outDir = join(process.argv[2] || "../FCF_ERP_backups", stamp);
mkdirSync(outDir, { recursive: true });

const data = {};
const counts = {};
const errors = {};
for (const t of TABLES) {
  try {
    data[t] = await fetchAll(t);
    counts[t] = data[t].length;
  } catch (e) {
    errors[t] = e.message;
  }
}

const payload = { app: "FCF_ERP", version: "full-1", timestamp: new Date().toISOString(), counts, errors, data };
writeFileSync(join(outDir, "full_backup.json"), JSON.stringify(payload, null, 2));
console.log(JSON.stringify({ outDir, counts, errors }, null, 2));
