import { createClient } from "@/lib/supabase/server";
import { getAuthUser, getProfile } from "@/lib/supabase/auth";
import { redirect } from "next/navigation";
import { dhakaToday } from "@/lib/utils";
import PaymentsClient from "./PaymentsClient";

export const metadata = { title: "Payments & Due Tracking — FCF ERP" };

export default async function PaymentsPage() {
  const user = await getAuthUser();
  if (!user) redirect("/login");

  const today = dhakaToday();
  const monthStart = today.slice(0, 7) + "-01";

  const supabase = await createClient();
  const [
    profile,
    { data: customersWithDue },
    { data: customersWithCredit },
    { data: suppliersWithDue },
    { data: recentSupplierPayments },
    { data: recentCustomerPayments },
    { data: monthPayments },
  ] = await Promise.all([
    getProfile(user.id),
    supabase.from("customers").select("id, name, phone, area, total_due, credit_balance").gt("total_due", 0).order("total_due", { ascending: false }),
    supabase.from("customers").select("id, name, phone, area, total_due, credit_balance").gt("credit_balance", 0).order("credit_balance", { ascending: false }),
    supabase.from("suppliers").select("id, name, company, phone, total_due").gt("total_due", 0).order("total_due", { ascending: false }),
    supabase.from("supplier_payments").select("*, suppliers(name)").order("payment_date", { ascending: false }).order("created_at", { ascending: false }).limit(20),
    supabase.from("payments").select("*, customers(name, phone), orders(order_number)").order("payment_date", { ascending: false }).order("created_at", { ascending: false }).limit(30),
    supabase.from("payments").select("amount, kind, payment_date").eq("status", "active").gte("payment_date", monthStart).lte("payment_date", today),
  ]);

  if (!profile) redirect("/login");

  const { data: permSetting } = await supabase.from("settings").select("value").eq("key", "perm_staff_payments").maybeSingle();
  const allowed = profile?.role === "admin" || (permSetting ? permSetting.value === "true" : false);
  if (!allowed) redirect("/dashboard");

  // Money actually received (receipts minus refunds), by payment date
  const net = (rows: { amount: number; kind: string }[]) => rows.reduce((s, p) => s + (p.kind === "refund" ? -1 : 1) * Number(p.amount), 0);
  const todayTotal = net((monthPayments || []).filter(p => p.payment_date === today));
  const monthTotal = net(monthPayments || []);

  const totalCustomerDue = (customersWithDue || []).reduce((s, c) => s + Number(c.total_due), 0);
  const totalSupplierDue = (suppliersWithDue || []).reduce((s, s2) => s + Number(s2.total_due), 0);

  return (
    <PaymentsClient
      customersWithDue={customersWithDue || []}
      customersWithCredit={customersWithCredit || []}
      suppliersWithDue={suppliersWithDue || []}
      recentCustomerPayments={(recentCustomerPayments || []) as any}
      recentSupplierPayments={(recentSupplierPayments || []) as any}
      totalCustomerDue={totalCustomerDue}
      totalSupplierDue={totalSupplierDue}
      todayTotal={todayTotal}
      monthTotal={monthTotal}
      profile={profile}
    />
  );
}
