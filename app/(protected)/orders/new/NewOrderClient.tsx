"use client";

import { useState, useEffect } from "react";
import { useRouter } from "next/navigation";
import { createClient } from "@/lib/supabase/client";
import { formatCurrency } from "@/lib/utils";
import { Customer, Product } from "@/types";
import { toast } from "sonner";
import CustomerSelector from "./CustomerSelector";
import ProductRows from "./ProductRows";
import PaymentSection from "./PaymentSection";

interface Props {
  customers: Customer[];
  products: (Product & { product_categories: { name: string } | null })[];
  userId: string;
}

export interface OrderItem {
  product_id: string;
  product: Product;
  quantity: number;
  unit_price: number;
  discount: number;
  line_total: number;
}

export default function NewOrderClient({ customers, products, userId }: Props) {
  const router = useRouter();
  const [loading, setLoading] = useState(false);

  // Step 1: Customer
  const [selectedCustomer, setSelectedCustomer] = useState<Customer | null>(null);

  // Step 2: Products
  const [items, setItems] = useState<OrderItem[]>([]);

  // Step 3: Payment
  const [orderDiscount, setOrderDiscount] = useState(0);
  const [paymentMethod, setPaymentMethod] = useState<"cash" | "due" | "partial">("cash");
  const [paidAmount, setPaidAmount] = useState(0);
  const [moneyMethod, setMoneyMethod] = useState("cash");
  const [note, setNote] = useState("");

  const subtotal = items.reduce((s, i) => s + i.line_total, 0);
  const totalAmount = Math.max(0, subtotal - orderDiscount);
  const dueAmount = Math.max(0, totalAmount - paidAmount);

  useEffect(() => {
    if (paymentMethod === "cash") setPaidAmount(totalAmount);
    else if (paymentMethod === "due") setPaidAmount(0);
  }, [paymentMethod, totalAmount]);

  // Auto-save draft
  useEffect(() => {
    const draft = { selectedCustomer, items, orderDiscount, paymentMethod, note };
    localStorage.setItem("fcf_order_draft", JSON.stringify(draft));
  }, [selectedCustomer, items, orderDiscount, paymentMethod, note]);

  const handleSubmit = async () => {
    if (!selectedCustomer) { toast.error("Please select a customer"); return; }
    if (items.length === 0) { toast.error("Add at least one product"); return; }

    // Stock check
    for (const item of items) {
      if (item.quantity > item.product.stock_quantity) {
        toast.error(`${item.product.name} — insufficient stock (available: ${item.product.stock_quantity})`);
        return;
      }
    }

    setLoading(true);
    try {
      const supabase = createClient();
      // Order, items, initial payment, invoice and stock are saved together by the database (all-or-nothing)
      const { data, error } = await supabase.rpc("fcf_create_order", {
        p: {
          customer_id: selectedCustomer.id,
          status: "pending",
          discount_amount: orderDiscount,
          paid_amount: paymentMethod === "cash" ? totalAmount : paymentMethod === "due" ? 0 : paidAmount,
          money_method: moneyMethod,
          note: note || null,
          items: items.map((i) => ({ product_id: i.product_id, quantity: i.quantity, unit_price: i.unit_price, discount: i.discount })),
        },
      });
      if (error) throw new Error(error.message);
      const order = data as { id: string; order_number: string };

      localStorage.removeItem("fcf_order_draft");
      toast.success("Order created successfully! 🎉");
      // Redirect directly to invoice page
      router.push(`/orders/${order.id}/invoice`);
    } catch (err: any) {
      console.error("Order creation error:", err);
      const msg = err?.message || "Failed to create order";
      toast.error(msg);
    } finally {
      setLoading(false);
    }
  };

  return (
    <div className="max-w-4xl mx-auto space-y-5">
      {/* Header */}
      <div className="flex items-center justify-between">
        <div>
          <h1 className="text-2xl font-bold text-slate-900">New Order</h1>
          <p className="text-sm text-slate-500">Enter customer, products & payment details</p>
        </div>
        <button onClick={() => router.back()} className="text-sm text-slate-500 hover:text-slate-700 flex items-center gap-1">
          ← Back
        </button>
      </div>

      {/* Step 1 — Customer */}
      <CustomerSelector
        customers={customers}
        selected={selectedCustomer}
        onSelect={setSelectedCustomer}
      />

      {/* Step 2 — Products */}
      <ProductRows
        products={products}
        items={items}
        onChange={setItems}
      />

      {/* Step 3 — Payment */}
      <PaymentSection
        moneyMethod={moneyMethod}
        setMoneyMethod={setMoneyMethod}
        subtotal={subtotal}
        orderDiscount={orderDiscount}
        setOrderDiscount={setOrderDiscount}
        totalAmount={totalAmount}
        paymentMethod={paymentMethod}
        setPaymentMethod={setPaymentMethod}
        paidAmount={paidAmount}
        setPaidAmount={setPaidAmount}
        dueAmount={dueAmount}
        note={note}
        setNote={setNote}
      />

      {/* Submit */}
      <div className="fcf-card p-4 flex items-center justify-between">
        <div>
          <p className="text-sm text-slate-500">Total Order Value</p>
          <p className="text-2xl font-bold text-slate-900">{formatCurrency(totalAmount)}</p>
          {dueAmount > 0 && (
            <p className="text-sm text-red-600">Due: {formatCurrency(dueAmount)}</p>
          )}
        </div>
        <button
          onClick={handleSubmit}
          disabled={loading || !selectedCustomer || items.length === 0}
          className="px-8 py-3 bg-blue-600 text-white font-semibold rounded-xl hover:bg-blue-700 disabled:opacity-50 disabled:cursor-not-allowed transition-all active:scale-95 font-bangla flex items-center gap-2 shadow-lg shadow-blue-500/20"
        >
          {loading ? (
            <>
              <svg className="animate-spin w-4 h-4" fill="none" viewBox="0 0 24 24">
                <circle className="opacity-25" cx="12" cy="12" r="10" stroke="currentColor" strokeWidth="4" />
                <path className="opacity-75" fill="currentColor" d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4z" />
              </svg>
              Saving...
            </>
          ) : (
            <>
              <svg className="w-4 h-4" fill="none" stroke="currentColor" viewBox="0 0 24 24">
                <path strokeLinecap="round" strokeLinejoin="round" strokeWidth={2} d="M5 13l4 4L19 7" />
              </svg>
              Save Order
            </>
          )}
        </button>
      </div>
    </div>
  );
}
