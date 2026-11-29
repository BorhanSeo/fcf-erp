import { createClient } from "@/lib/supabase/server";
import { getAuthUser, getProfile } from "@/lib/supabase/auth";
import { redirect } from "next/navigation";
import { dhakaToday, dhakaDayStart } from "@/lib/utils";
import { fetchAllRows } from "@/lib/fetchAll";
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
  const ORDER_COLS = "id, total_amount, subtotal, discount_amount, paid_amount, due_amount, status, created_at";
  const PAY_COLS = "amount, kind, payment_date, created_at, note, payment_number, customers(name)";
  const [
    profile,
    todayOrders,
    monthOrders,
    { data: monthlyPL },
    todayPayments,
    monthPayments,
    allMonthOrderItems,
  ] = await Promise.all([
    getProfile(user.id),
    fetchAllRows((a, b) => supabase.from("orders").select(ORDER_COLS).gte("created_at", dhakaDayStart(today)).neq("status", "cancelled").order("id").range(a, b)),
    fetchAllRows((a, b) => supabase.from("orders").select(ORDER_COLS).gte("created_at", dhakaDayStart(monthStart)).neq("status", "cancelled").order("id").range(a, b)),
    supabase.from("vw_monthly_pl").select("*"),
    fetchAllRows((a, b) => supabase.from("payments").select(PAY_COLS).eq("status", "active").gte("payment_date", today).order("id").range(a, b)),
    fetchAllRows((a, b) => supabase.from("payments").select(PAY_COLS).eq("status", "active").gte("payment_date", monthStart).order("id").range(a, b)),
    fetchAllRows((a, b) => supabase.from("order_items").select("order_id, quantity, line_total, cost_price, created_at, products(purchase_price)").gte("created_at", dhakaDayStart(monthStart)).order("id").range(a, b)),
  ]);

  const { data: permSetting } = await supabase.from("settings").select("value").eq("key", "perm_staff_reports").maybeSingle();
  const allowed = profile?.role === "admin" || (permSetting ? permSetting.value === "true" : false);
  if (!allowed) redirect("/dashboard");

  // Filter order_items to exclude cancelled orders
  const monthOrderIds = new Set((monthOrders || []).map((o: any) => o.id));
  const monthOrderItems = (allMonthOrderItems || []).filter((item: any) => monthOrderIds.has(item.order_id));

  return (
    <ReportsClient
      todayOrders={todayOrders || []}
      monthOrders={monthOrders || []}
      monthlyPL={(monthlyPL || []) as any}
      todayPayments={(todayPayments || []) as any}
      monthPayments={(monthPayments || []) as any}
      monthOrderItems={monthOrderItems as any}
      currentYear={year}
      currentMonth={month}
    />
  );
}
