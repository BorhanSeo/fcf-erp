import { createClient } from "@/lib/supabase/server";
import { getAuthUser, getProfile } from "@/lib/supabase/auth";
import { redirect } from "next/navigation";
import { dhakaToday, dhakaDayStart } from "@/lib/utils";
import ReportsClient from "./ReportsClient";

export const metadata = { title: "Profit & Loss Report — FCF ERP" };

export default async function ReportsPage() {
  const user = await getAuthUser();
  if (!user) redirect("/login");

  const today = dhakaToday();
  const year = Number(today.slice(0, 4));
  const month = Number(today.slice(5, 7));
  const monthStart = `${year}-${String(month).padStart(2, "0")}-01`;
  const yearStart = `${year}-01-01`;

  const supabase = await createClient();
  const [
    profile,
    { data: todayOrders },
    { data: monthOrders },
    { data: yearOrders },
    { data: todayPayments },
    { data: monthPayments },
    { data: yearPayments },
    { data: allMonthOrderItems },
    { data: allYearOrderItems },
  ] = await Promise.all([
    getProfile(user.id),
    supabase.from("orders").select("id, total_amount, subtotal, discount_amount, paid_amount, due_amount, status, created_at").gte("created_at", dhakaDayStart(today)).neq("status", "cancelled"),
    supabase.from("orders").select("id, total_amount, subtotal, discount_amount, paid_amount, due_amount, status, created_at").gte("created_at", dhakaDayStart(monthStart)).neq("status", "cancelled"),
    supabase.from("orders").select("id, total_amount, subtotal, discount_amount, paid_amount, due_amount, status, created_at").gte("created_at", dhakaDayStart(yearStart)).neq("status", "cancelled"),
    supabase.from("payments").select("amount, kind, payment_date, created_at, note, payment_number, customers(name)").eq("status", "active").gte("payment_date", today),
    supabase.from("payments").select("amount, kind, payment_date, created_at, note, payment_number, customers(name)").eq("status", "active").gte("payment_date", monthStart),
    supabase.from("payments").select("amount, kind, payment_date, created_at, note, payment_number, customers(name)").eq("status", "active").gte("payment_date", yearStart),
    supabase.from("order_items").select("order_id, quantity, line_total, cost_price, created_at, products(purchase_price)").gte("created_at", dhakaDayStart(monthStart)),
    supabase.from("order_items").select("order_id, quantity, line_total, cost_price, created_at, products(purchase_price)").gte("created_at", dhakaDayStart(yearStart)),
  ]);

  const { data: permSetting } = await supabase.from("settings").select("value").eq("key", "perm_staff_reports").maybeSingle();
  const allowed = profile?.role === "admin" || (permSetting ? permSetting.value === "true" : false);
  if (!allowed) redirect("/dashboard");

  // Filter order_items to exclude cancelled orders
  const yearOrderIds = new Set((yearOrders || []).map((o: any) => o.id));
  const monthOrderItems = (allMonthOrderItems || []).filter((item: any) => yearOrderIds.has(item.order_id));
  const yearOrderItems = (allYearOrderItems || []).filter((item: any) => yearOrderIds.has(item.order_id));

  return (
    <ReportsClient
      todayOrders={todayOrders || []}
      monthOrders={monthOrders || []}
      yearOrders={yearOrders || []}
      todayPayments={(todayPayments || []) as any}
      monthPayments={(monthPayments || []) as any}
      yearPayments={(yearPayments || []) as any}
      monthOrderItems={monthOrderItems as any}
      yearOrderItems={yearOrderItems as any}
      currentYear={year}
      currentMonth={month}
    />
  );
}
