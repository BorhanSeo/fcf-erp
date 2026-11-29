"use client";

import Link from "next/link";
import {
  AreaChart, Area, BarChart, Bar, PieChart, Pie, Cell, XAxis, YAxis, CartesianGrid, Tooltip, ResponsiveContainer,
} from "recharts";
import { formatCurrency, getStatusLabel, isAdmin } from "@/lib/utils";
import { Profile } from "@/types";
import { Badge } from "@/components/ui/badge";

interface PLRow { year: number; month: number; revenue: number; purchase_cost: number; gross_profit: number; collected: number; order_count: number; }
interface NamedOrder { id: string; order_number: string; status?: string; total_amount?: number; due_amount?: number; created_at: string; customers: { name: string } | null; }

export interface DashboardData {
  today: string;
  todaySales: number; todayOrders: number; todayCollection: number; yesterdaySales: number;
  thisMonth: PLRow | null; prevMonth: PLRow | null; monthDay: number;
  trend: PLRow[];
  totalDue: number; dueCustomerCount: number; creditTotal: number; creditCount: number;
  lowStock: { id: string; name: string; subject: string | null; stock_quantity: number; low_stock_threshold: number }[];
  outOfStock: { id: string; name: string; subject: string | null; stock_quantity: number }[];
  oldestDues: NamedOrder[];
  openOrders: NamedOrder[];
  inactiveCustomers: { id: string; name: string; area: string | null; total_ordered: number; last_order_date: string }[];
  inactiveCount: number;
  topCustomers: { name: string; total: number; orders: number }[];
  topProducts: { name: string; total: number; qty: number }[];
  categories: { name: string; value: number }[];
  weekday: number[];
  recentOrders: NamedOrder[];
}

const MONTHS_BN = ["জানু", "ফেব্রু", "মার্চ", "এপ্রি", "মে", "জুন", "জুলাই", "আগ", "সেপ্টে", "অক্টো", "নভে", "ডিসে"];
const DAYS_BN = ["রবি", "সোম", "মঙ্গল", "বুধ", "বৃহঃ", "শুক্র", "শনি"];
const PIE_COLORS = ["#2563eb", "#f97316", "#10b981", "#8b5cf6", "#eab308"];

const tk = (v: number) => formatCurrency(Math.round(v)).replace(/\.00$/, "");
const kTick = (v: number) => (Math.abs(v) >= 1000 ? `${Math.round(v / 1000)}k` : `${v}`);
const daysAgo = (iso: string, today: string) =>
  Math.max(0, Math.round((new Date(`${today}T00:00:00Z`).getTime() - new Date(iso).getTime()) / 864e5));

function Change({ now, before, label }: { now: number; before: number; label: string }) {
  if (!before) return <span className="text-xs text-slate-400">{label}: —</span>;
  const pct = ((now - before) / before) * 100;
  const up = pct >= 0;
  return (
    <span className={`text-xs font-semibold ${up ? "text-emerald-600" : "text-rose-600"}`}>
      {up ? "▲" : "▼"} {Math.abs(pct).toFixed(0)}% <span className="font-normal text-slate-400">{label}</span>
    </span>
  );
}

function Kpi({ href, icon, tone, label, value, foot, className = "" }: { href: string; icon: string; tone: string; label: string; value: string; foot?: React.ReactNode; className?: string }) {
  return (
    <Link href={href} className={`group relative overflow-hidden min-w-0 ${className} rounded-2xl bg-white border border-slate-100 p-3.5 sm:p-5 shadow-sm hover:shadow-md hover:-translate-y-0.5 transition-all`}>
      <div className={`absolute -right-6 -top-6 w-24 h-24 rounded-full opacity-10 ${tone}`} />
      <div className="flex items-center gap-2 sm:gap-3">
        <div className={`w-8 h-8 sm:w-10 sm:h-10 shrink-0 rounded-xl flex items-center justify-center text-base sm:text-lg text-white shadow-sm ${tone}`}>{icon}</div>
        <p className="text-xs sm:text-sm text-slate-500 font-bangla leading-tight">{label}</p>
      </div>
      <p className="mt-2 sm:mt-3 text-lg sm:text-2xl font-bold text-slate-900 tracking-tight truncate">{value}</p>
      <div className="mt-1 min-h-[18px]">{foot}</div>
    </Link>
  );
}

function Panel({ title, action, children, className = "" }: { title: string; action?: React.ReactNode; children: React.ReactNode; className?: string }) {
  return (
    <div className={`min-w-0 rounded-2xl bg-white border border-slate-100 shadow-sm p-4 sm:p-5 ${className}`}>
      <div className="flex items-center justify-between mb-4">
        <h3 className="font-semibold text-slate-800 font-bangla">{title}</h3>
        {action}
      </div>
      {children}
    </div>
  );
}

function TodoRow({ href, icon, tone, title, sub, right }: { href: string; icon: string; tone: string; title: string; sub?: string; right?: string }) {
  return (
    <Link href={href} className="flex items-center gap-3 p-2.5 -mx-2.5 rounded-xl hover:bg-slate-50 transition-colors">
      <span className={`w-8 h-8 rounded-lg flex items-center justify-center text-sm ${tone}`}>{icon}</span>
      <div className="flex-1 min-w-0">
        <p className="text-sm font-medium text-slate-800 truncate font-bangla">{title}</p>
        {sub && <p className="text-xs text-slate-500 truncate font-bangla">{sub}</p>}
      </div>
      {right && <span className="text-sm font-semibold text-slate-700 whitespace-nowrap">{right}</span>}
    </Link>
  );
}

function statusVariant(s?: string): any {
  return s === "pending" || s === "confirmed" || s === "delivered" || s === "cancelled" ? s : "default";
}

export default function DashboardClient({ profile, data: d }: { profile: Profile; data: DashboardData }) {
  const admin = isAdmin(profile.role);
  const hour = new Date(Date.now() + 6 * 3600 * 1000).getUTCHours();
  const greet = hour < 12 ? "শুভ সকাল" : hour < 17 ? "শুভ দুপুর" : hour < 20 ? "শুভ সন্ধ্যা" : "শুভ রাত্রি";
  const dateBn = new Date(`${d.today}T00:00:00Z`).toLocaleDateString("bn-BD", { weekday: "long", day: "numeric", month: "long", year: "numeric", timeZone: "UTC" });

  const m = d.thisMonth, pm = d.prevMonth;
  const monthSales = Number(m?.revenue || 0);
  const monthProfit = Number(m?.gross_profit || 0);
  const margin = monthSales > 0 ? (monthProfit / monthSales) * 100 : 0;
  // compare with the same number of days of last month (fair comparison mid-month)
  const prevPace = pm ? (Number(pm.revenue) / 30) * Math.min(d.monthDay, 30) : 0;

  const trend = d.trend.map(r => ({ name: MONTHS_BN[r.month - 1], বিক্রি: Number(r.revenue), লাভ: Number(r.gross_profit), আদায়: Number(r.collected) }));
  const week = [6, 0, 1, 2, 3, 4, 5].map(i => ({ name: DAYS_BN[i], অর্ডার: d.weekday[i] }));
  const maxCust = Math.max(1, ...d.topCustomers.map(c => c.total));
  const maxProd = Math.max(1, ...d.topProducts.map(p => p.total));
  const catTotal = d.categories.reduce((s, c) => s + c.value, 0);
  const todoCount = d.outOfStock.length + d.lowStock.length + d.openOrders.length + (admin ? d.oldestDues.length + (d.creditCount ? 1 : 0) + (d.inactiveCount ? 1 : 0) : 0);

  return (
    <div className="space-y-6">
      {/* ── Welcome banner ── */}
      <div className="relative overflow-hidden rounded-2xl sm:rounded-3xl bg-gradient-to-br from-blue-700 via-blue-600 to-indigo-600 p-4 sm:p-6 md:p-7 text-white shadow-lg">
        <div className="absolute -right-10 -top-16 w-64 h-64 rounded-full bg-white/10" />
        <div className="absolute right-24 -bottom-20 w-48 h-48 rounded-full bg-white/5" />
        <div className="relative flex flex-col md:flex-row md:items-center md:justify-between gap-5">
          <div className="flex items-center gap-3 sm:gap-4 min-w-0">
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img src="/logo.png" alt="FCF" className="w-11 h-11 sm:w-14 sm:h-14 shrink-0 rounded-2xl bg-white object-cover shadow-md" />
            <div className="min-w-0">
              <p className="text-blue-100 text-xs sm:text-sm font-bangla">{dateBn}</p>
              <h1 className="text-lg sm:text-2xl md:text-3xl font-bold font-bangla leading-snug">{greet}, {profile.full_name}</h1>
              <p className="text-blue-100 text-xs sm:text-sm mt-1 font-bangla">
                আজ {d.todayOrders}টি অর্ডারে বিক্রি {tk(d.todaySales)}
                {admin && <> · আদায় {tk(d.todayCollection)}</>}
                {todoCount > 0 && <> · করণীয় {todoCount}টি</>}
              </p>
            </div>
          </div>
          <div className="grid grid-cols-2 sm:flex sm:flex-wrap gap-2">
            <Link href="/orders/new" className="px-4 py-2.5 bg-white text-blue-700 rounded-xl text-sm font-semibold shadow hover:bg-blue-50 transition font-bangla">+ নতুন অর্ডার</Link>
            {admin && <Link href="/payments" className="px-4 py-2.5 bg-white/15 hover:bg-white/25 rounded-xl text-sm font-semibold transition font-bangla">পেমেন্ট নিন</Link>}
            {admin && <Link href="/purchases/new" className="px-4 py-2.5 bg-white/15 hover:bg-white/25 rounded-xl text-sm font-semibold transition font-bangla">মাল কিনুন</Link>}
            <Link href="/stock" className="px-4 py-2.5 bg-white/15 hover:bg-white/25 rounded-xl text-sm font-semibold transition font-bangla">স্টক</Link>
          </div>
        </div>
      </div>

      {/* ── KPI cards ── */}
      <div className={`grid gap-3 sm:gap-4 grid-cols-2 ${admin ? "lg:grid-cols-3 xl:grid-cols-5" : "lg:grid-cols-3"}`}>
        <Kpi href="/reports" icon="৳" tone="bg-blue-600" label="আজকের বিক্রি" value={tk(d.todaySales)}
          foot={<Change now={d.todaySales} before={d.yesterdaySales} label="গতকালের তুলনায়" />} />
        <Kpi href="/orders" icon="🧾" tone="bg-indigo-500" label="আজকের অর্ডার" value={String(d.todayOrders)}
          foot={<span className="text-xs text-slate-400 font-bangla">{d.openOrders.length} টি ডেলিভারি বাকি</span>} />
        {admin && (
          <Kpi href="/reports" icon="📈" tone="bg-violet-500" label="এই মাসের বিক্রি" value={tk(monthSales)}
            foot={<Change now={monthSales} before={prevPace} label="গত মাসের একই সময়ের তুলনায়" />} />
        )}
        {admin && (
          <Kpi href="/reports" icon="💹" tone="bg-emerald-500" label="এই মাসের গ্রস লাভ" value={tk(monthProfit)}
            foot={<span className="text-xs text-slate-500 font-bangla">মার্জিন <b className={margin >= 14 ? "text-emerald-600" : "text-amber-600"}>{margin.toFixed(1)}%</b></span>} />
        )}
        {admin ? (
          <Kpi href="/payments" icon="⏳" tone="bg-amber-500" className="col-span-2 lg:col-span-1" label="মোট বাকি" value={tk(d.totalDue)}
            foot={<span className="text-xs text-slate-400 font-bangla">{d.dueCustomerCount} জন কাস্টমার{d.creditTotal > 0 ? ` · অগ্রিম ${tk(d.creditTotal)}` : ""}</span>} />
        ) : (
          <Kpi href="/stock" icon="📦" tone="bg-rose-500" className="col-span-2 lg:col-span-1" label="কম / শেষ স্টক" value={String(d.lowStock.length + d.outOfStock.length)}
            foot={<span className="text-xs text-slate-400 font-bangla">পণ্য দেখুন</span>} />
        )}
      </div>

      <div className="grid grid-cols-1 xl:grid-cols-3 gap-6">
        {/* ── Trend chart ── */}
        {admin && trend.length > 0 && (
          <Panel title="বিক্রি, লাভ ও আদায় — শেষ ৬ মাস" className="xl:col-span-2"
            action={<Link href="/reports" className="text-xs text-blue-600 hover:underline font-bangla">রিপোর্ট →</Link>}>
            <ResponsiveContainer width="100%" height={220}>
              <AreaChart data={trend} margin={{ top: 5, right: 8, left: -18, bottom: 0 }}>
                <defs>
                  <linearGradient id="gSales" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stopColor="#2563eb" stopOpacity={0.35} /><stop offset="100%" stopColor="#2563eb" stopOpacity={0} /></linearGradient>
                  <linearGradient id="gProfit" x1="0" y1="0" x2="0" y2="1"><stop offset="0%" stopColor="#10b981" stopOpacity={0.35} /><stop offset="100%" stopColor="#10b981" stopOpacity={0} /></linearGradient>
                </defs>
                <CartesianGrid strokeDasharray="3 3" stroke="#f1f5f9" vertical={false} />
                <XAxis dataKey="name" tick={{ fontSize: 12, fill: "#64748b" }} axisLine={false} tickLine={false} />
                <YAxis tick={{ fontSize: 11, fill: "#94a3b8" }} tickFormatter={kTick} axisLine={false} tickLine={false} />
                <Tooltip formatter={(v: number) => tk(v)} contentStyle={{ borderRadius: 12, border: "1px solid #e2e8f0", boxShadow: "0 8px 20px rgb(0 0 0 / 0.08)" }} />
                <Area type="monotone" dataKey="বিক্রি" stroke="#2563eb" strokeWidth={2.5} fill="url(#gSales)" />
                <Area type="monotone" dataKey="আদায়" stroke="#f59e0b" strokeWidth={2} fill="none" strokeDasharray="5 4" />
                <Area type="monotone" dataKey="লাভ" stroke="#10b981" strokeWidth={2.5} fill="url(#gProfit)" />
              </AreaChart>
            </ResponsiveContainer>
            <div className="flex gap-4 mt-2 text-xs text-slate-500 font-bangla">
              <span className="flex items-center gap-1.5"><i className="w-3 h-1 rounded bg-blue-600" />বিক্রি</span>
              <span className="flex items-center gap-1.5"><i className="w-3 h-1 rounded bg-emerald-500" />গ্রস লাভ</span>
              <span className="flex items-center gap-1.5"><i className="w-3 h-1 rounded bg-amber-500" />আদায়</span>
            </div>
          </Panel>
        )}

        {/* ── To-do panel ── */}
        <Panel title="আজকের করণীয়" className={admin && trend.length > 0 ? "" : "xl:col-span-3"}
          action={todoCount > 0 ? <span className="text-xs px-2 py-0.5 rounded-full bg-rose-50 text-rose-600 font-semibold">{todoCount}</span> : undefined}>
          {todoCount === 0 ? (
            <p className="text-sm text-emerald-600 py-6 text-center font-bangla">সব ঠিক আছে — কোনো জরুরি কাজ নেই</p>
          ) : (
            <div className="space-y-0.5 max-h-[300px] overflow-y-auto pr-1">
              {d.outOfStock.map(p => (
                <TodoRow key={"o" + p.id} href="/stock" icon="⛔" tone="bg-rose-50" title={`${p.name} ${p.subject || ""}`} sub="স্টক শেষ — এখনই কিনুন" right="0" />
              ))}
              {d.lowStock.map(p => (
                <TodoRow key={"l" + p.id} href="/stock" icon="⚠️" tone="bg-amber-50" title={`${p.name} ${p.subject || ""}`} sub={`কম স্টক (সীমা ${p.low_stock_threshold})`} right={String(p.stock_quantity)} />
              ))}
              {d.openOrders.map(o => (
                <TodoRow key={"d" + o.id} href={`/orders/${o.id}`} icon="📦" tone="bg-blue-50" title={`${o.order_number} · ${o.customers?.name || ""}`}
                  sub={`${getStatusLabel(o.status || "")} · ${daysAgo(o.created_at, d.today)} দিন আগের — ডেলিভারি দিন`} right={tk(Number(o.total_amount))} />
              ))}
              {admin && d.oldestDues.map(o => (
                <TodoRow key={"u" + o.id} href={`/orders/${o.id}`} icon="💰" tone="bg-orange-50" title={`${o.customers?.name || ""} · ${o.order_number}`}
                  sub={`${daysAgo(o.created_at, d.today)} দিনের পুরনো বাকি`} right={tk(Number(o.due_amount))} />
              ))}
              {admin && d.creditCount > 0 && (
                <TodoRow href="/payments" icon="💳" tone="bg-violet-50" title={`${d.creditCount} জনের অগ্রিম টাকা বাকিতে জমা হয়নি`} sub="Payments পেজে দেখে জমা বা বাতিল করুন" right={tk(d.creditTotal)} />
              )}
              {admin && d.inactiveCount > 0 && (
                <TodoRow href="/customers" icon="📞" tone="bg-emerald-50" title={`${d.inactiveCount} জন কাস্টমার ৪৫+ দিন অর্ডার দেননি`}
                  sub={d.inactiveCustomers.slice(0, 3).map(c => c.name.trim()).join(", ")} />
              )}
            </div>
          )}
        </Panel>
      </div>

      {admin && (
        <div className="grid grid-cols-1 lg:grid-cols-3 gap-6">
          {/* ── Top customers ── */}
          <Panel title="এই মাসের সেরা কাস্টমার">
            <div className="space-y-3">
              {d.topCustomers.length === 0 && <p className="text-sm text-slate-400 font-bangla">এখনো বিক্রি নেই</p>}
              {d.topCustomers.map((c, i) => (
                <div key={i}>
                  <div className="flex justify-between text-sm mb-1">
                    <span className="font-medium text-slate-700 truncate font-bangla">{i + 1}. {c.name}</span>
                    <span className="font-semibold text-slate-800">{tk(c.total)}</span>
                  </div>
                  <div className="h-2 rounded-full bg-slate-100 overflow-hidden"><div className="h-full rounded-full bg-gradient-to-r from-blue-500 to-indigo-500" style={{ width: `${(c.total / maxCust) * 100}%` }} /></div>
                </div>
              ))}
            </div>
          </Panel>

          {/* ── Top products ── */}
          <Panel title="এই মাসের সেরা পণ্য">
            <div className="space-y-3">
              {d.topProducts.length === 0 && <p className="text-sm text-slate-400 font-bangla">এখনো বিক্রি নেই</p>}
              {d.topProducts.map((p, i) => (
                <div key={i}>
                  <div className="flex justify-between text-sm mb-1">
                    <span className="font-medium text-slate-700 truncate">{i + 1}. {p.name} <span className="text-xs text-slate-400">({p.qty})</span></span>
                    <span className="font-semibold text-slate-800">{tk(p.total)}</span>
                  </div>
                  <div className="h-2 rounded-full bg-slate-100 overflow-hidden"><div className="h-full rounded-full bg-gradient-to-r from-emerald-500 to-teal-500" style={{ width: `${(p.total / maxProd) * 100}%` }} /></div>
                </div>
              ))}
            </div>
          </Panel>

          {/* ── Category donut ── */}
          <Panel title="পণ্যের ধরন অনুযায়ী বিক্রি (এই মাস)">
            {catTotal === 0 ? <p className="text-sm text-slate-400 font-bangla">এখনো বিক্রি নেই</p> : (
              <div className="flex flex-col sm:flex-row items-center gap-4">
                <div className="w-36 h-36 shrink-0">
                  <ResponsiveContainer width="100%" height="100%">
                    <PieChart>
                      <Pie data={d.categories} dataKey="value" nameKey="name" innerRadius={42} outerRadius={66} paddingAngle={2} stroke="none">
                        {d.categories.map((_, i) => <Cell key={i} fill={PIE_COLORS[i % PIE_COLORS.length]} />)}
                      </Pie>
                      <Tooltip formatter={(v: number) => tk(v)} />
                    </PieChart>
                  </ResponsiveContainer>
                </div>
                <div className="space-y-2 text-sm flex-1 min-w-0 w-full">
                  {d.categories.map((c, i) => (
                    <div key={c.name} className="flex items-center gap-2">
                      <i className="w-2.5 h-2.5 rounded-full shrink-0" style={{ background: PIE_COLORS[i % PIE_COLORS.length] }} />
                      <span className="text-slate-600 truncate font-bangla flex-1">{c.name}</span>
                      <span className="font-semibold text-slate-800">{((c.value / catTotal) * 100).toFixed(0)}%</span>
                    </div>
                  ))}
                </div>
              </div>
            )}
          </Panel>
        </div>
      )}

      <div className="grid grid-cols-1 xl:grid-cols-3 gap-6">
        {/* ── Recent orders ── */}
        <Panel title="সাম্প্রতিক অর্ডার" className="xl:col-span-2"
          action={<Link href="/orders" className="text-xs text-blue-600 hover:underline font-bangla">সব অর্ডার →</Link>}>
          <div className="divide-y divide-slate-100">
            {d.recentOrders.map(o => (
              <Link key={o.id} href={`/orders/${o.id}`} className="flex items-center gap-3 py-3 hover:bg-slate-50 -mx-2 px-2 rounded-lg transition-colors">
                <div className="w-9 h-9 shrink-0 rounded-full bg-slate-100 flex items-center justify-center text-sm font-bold text-slate-600 font-bangla">{(o.customers?.name || "?").trim().charAt(0)}</div>
                <div className="flex-1 min-w-0">
                  <p className="text-sm font-medium text-slate-800 truncate font-bangla">{o.customers?.name || "—"}</p>
                  <p className="text-xs text-slate-400">{o.order_number} · {daysAgo(o.created_at, d.today) === 0 ? "আজ" : `${daysAgo(o.created_at, d.today)} দিন আগে`}</p>
                </div>
                <span className="hidden sm:inline-flex"><Badge variant={statusVariant(o.status)}><span className="font-bangla">{getStatusLabel(o.status || "")}</span></Badge></span>
                <div className="text-right w-20 sm:w-24 shrink-0">
                  <p className="text-sm font-semibold text-slate-800">{tk(Number(o.total_amount))}</p>
                  {Number(o.due_amount) > 0 && <p className="text-xs text-rose-500">বাকি {tk(Number(o.due_amount))}</p>}
                </div>
              </Link>
            ))}
          </div>
        </Panel>

        {/* ── Weekday chart ── */}
        <Panel title="কোন দিনে বেশি অর্ডার (শেষ ৯০ দিন)">
          <ResponsiveContainer width="100%" height={230}>
            <BarChart data={week} margin={{ top: 5, right: 0, left: -28, bottom: 0 }}>
              <CartesianGrid strokeDasharray="3 3" stroke="#f1f5f9" vertical={false} />
              <XAxis dataKey="name" tick={{ fontSize: 11, fill: "#64748b" }} axisLine={false} tickLine={false} />
              <YAxis tick={{ fontSize: 11, fill: "#94a3b8" }} axisLine={false} tickLine={false} allowDecimals={false} />
              <Tooltip cursor={{ fill: "#f8fafc" }} contentStyle={{ borderRadius: 12, border: "1px solid #e2e8f0" }} />
              <Bar dataKey="অর্ডার" radius={[6, 6, 0, 0]}>
                {week.map((w, i) => <Cell key={i} fill={w.অর্ডার === Math.max(...week.map(x => x.অর্ডার)) ? "#f97316" : "#93c5fd"} />)}
              </Bar>
            </BarChart>
          </ResponsiveContainer>
          <p className="text-xs text-slate-400 mt-1 font-bangla">কমলা = সবচেয়ে ব্যস্ত দিন — এই দিনে স্টক ও ডেলিভারি প্রস্তুত রাখুন</p>
        </Panel>
      </div>
    </div>
  );
}
