import { redirect } from "next/navigation";
import { createClient } from "@/lib/supabase/server";
import { getAuthUser, getProfile } from "@/lib/supabase/auth";
import { fetchAllRows } from "@/lib/fetchAll";
import { dhakaToday, dhakaDayStart, dhakaDate } from "@/lib/utils";
import DashboardClient, { DashboardData } from "./DashboardClient";

function addDays(date: string, days: number): string {
  const d = new Date(`${date}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + days);
  return d.toISOString().slice(0, 10);
}

function categoryOf(name: string): string {
  const n = (name || "").toLowerCase();
  if (["t k", "bashundhara", "base", "papertec"].some(k => n.includes(k))) return "রিম (কাগজ)";
  if (n.includes("pen")) return "কলম";
  if (n.includes("kidz")) return "Kidz খাতা";
  if (n.includes("box")) return "Box খাতা";
  return "FCF খাতা";
}

export default async function DashboardPage() {
  const user = await getAuthUser();
  if (!user) redirect("/login");

  const supabase = await createClient();
  const today = dhakaToday();
  const yesterday = addDays(today, -1);
  const monthStart = today.slice(0, 7) + "-01";
  const since90 = addDays(today, -90);
  const inactiveBefore = dhakaDayStart(addDays(today, -45));

  const [
    profile,
    { data: todaySummary },
    { data: lowStock },
    { data: outOfStock },
    { data: recentOrders },
    { data: monthlyPL },
    { data: dueCustomers },
    { data: creditCustomers },
    { data: oldestDues },
    { data: openOrders },
    { data: inactiveCustomers },
    yesterdayOrders,
    monthOrders,
    monthItems,
    recentOrderDates,
  ] = await Promise.all([
    getProfile(user.id),
    supabase.from("vw_today_summary").select("*").single(),
    supabase.from("vw_low_stock").select("*").limit(8),
    supabase.from("products").select("id, name, subject, stock_quantity").eq("is_active", true).lte("stock_quantity", 0).limit(8),
    supabase.from("orders").select("id, order_number, status, total_amount, due_amount, created_at, customers(name)").order("created_at", { ascending: false }).limit(6),
    supabase.from("vw_monthly_pl").select("*"),
    supabase.from("customers").select("total_due").gt("total_due", 0),
    supabase.from("customers").select("id, name, credit_balance").gt("credit_balance", 0).order("credit_balance", { ascending: false }),
    supabase.from("orders").select("id, order_number, due_amount, created_at, customers(name)").gt("due_amount", 0).neq("status", "cancelled").order("created_at", { ascending: true }).limit(5),
    supabase.from("orders").select("id, order_number, status, total_amount, created_at, customers(name)").in("status", ["pending", "confirmed"]).order("created_at", { ascending: true }).limit(8),
    supabase.from("vw_customer_ledger").select("id, name, area, total_ordered, last_order_date").lt("last_order_date", inactiveBefore).order("total_ordered", { ascending: false }).limit(5),
    fetchAllRows((a, b) => supabase.from("orders").select("total_amount").neq("status", "cancelled").gte("created_at", dhakaDayStart(yesterday)).lt("created_at", dhakaDayStart(today)).order("id").range(a, b)),
    fetchAllRows((a, b) => supabase.from("orders").select("id, total_amount, customer_id, customers(name)").neq("status", "cancelled").gte("created_at", dhakaDayStart(monthStart)).order("id").range(a, b)),
    fetchAllRows((a, b) => supabase.from("order_items").select("order_id, quantity, line_total, products(name, subject)").gte("created_at", dhakaDayStart(monthStart)).order("id").range(a, b)),
    fetchAllRows((a, b) => supabase.from("orders").select("created_at").neq("status", "cancelled").gte("created_at", dhakaDayStart(since90)).order("id").range(a, b)),
  ]);

  if (!profile) redirect("/login");

  const { count: inactiveCount } = await supabase.from("vw_customer_ledger").select("id", { count: "exact", head: true }).lt("last_order_date", inactiveBefore);

  // ---- aggregate (all bounded: this month / last 90 days)
  const validIds = new Set(monthOrders.map((o: any) => o.id));
  const custMap: Record<string, { name: string; total: number; orders: number }> = {};
  monthOrders.forEach((o: any) => {
    const k = o.customer_id;
    custMap[k] = custMap[k] || { name: o.customers?.name || "—", total: 0, orders: 0 };
    custMap[k].total += Number(o.total_amount);
    custMap[k].orders += 1;
  });
  const prodMap: Record<string, { name: string; total: number; qty: number }> = {};
  const catMap: Record<string, number> = {};
  monthItems.filter((i: any) => validIds.has(i.order_id)).forEach((i: any) => {
    const name = `${i.products?.name?.trim() || "—"} ${i.products?.subject || ""}`.trim();
    prodMap[name] = prodMap[name] || { name, total: 0, qty: 0 };
    prodMap[name].total += Number(i.line_total);
    prodMap[name].qty += Number(i.quantity);
    const c = categoryOf(i.products?.name);
    catMap[c] = (catMap[c] || 0) + Number(i.line_total);
  });
  const weekday = [0, 0, 0, 0, 0, 0, 0];
  recentOrderDates.forEach((o: any) => { weekday[new Date(`${dhakaDate(o.created_at)}T00:00:00Z`).getUTCDay()] += 1; });

  const pl = (monthlyPL || []).map((r: any) => ({ ...r, year: Number(r.year), month: Number(r.month) }))
    .sort((a: any, b: any) => a.year - b.year || a.month - b.month);
  const curY = Number(today.slice(0, 4)), curM = Number(today.slice(5, 7));
  const prevY = curM === 1 ? curY - 1 : curY, prevM = curM === 1 ? 12 : curM - 1;

  const data: DashboardData = {
    today,
    todaySales: Number(todaySummary?.today_sales || 0),
    todayOrders: Number(todaySummary?.today_orders || 0),
    todayCollection: Number(todaySummary?.today_collection || 0),
    yesterdaySales: yesterdayOrders.reduce((s: number, o: any) => s + Number(o.total_amount), 0),
    thisMonth: pl.find((r: any) => r.year === curY && r.month === curM) || null,
    prevMonth: pl.find((r: any) => r.year === prevY && r.month === prevM) || null,
    monthDay: Number(today.slice(8, 10)),
    trend: pl.slice(-6),
    totalDue: (dueCustomers || []).reduce((s: number, c: any) => s + Number(c.total_due), 0),
    dueCustomerCount: (dueCustomers || []).length,
    creditTotal: (creditCustomers || []).reduce((s: number, c: any) => s + Number(c.credit_balance), 0),
    creditCount: (creditCustomers || []).length,
    lowStock: ((lowStock || []) as any[]).filter((p: any) => Number(p.stock_quantity) > 0),
    outOfStock: (outOfStock || []) as any,
    oldestDues: (oldestDues || []) as any,
    openOrders: (openOrders || []) as any,
    inactiveCustomers: (inactiveCustomers || []) as any,
    inactiveCount: inactiveCount || 0,
    topCustomers: Object.values(custMap).sort((a, b) => b.total - a.total).slice(0, 5),
    topProducts: Object.values(prodMap).sort((a, b) => b.total - a.total).slice(0, 5),
    categories: Object.entries(catMap).map(([name, value]) => ({ name, value })).sort((a, b) => b.value - a.value),
    weekday,
    recentOrders: (recentOrders || []) as any,
  };

  return <DashboardClient profile={profile} data={data} />;
}
