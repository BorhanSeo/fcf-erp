// Supabase returns at most 1000 rows per request. Reports must see every row,
// so this keeps requesting pages until the last page comes back short.
// `build(from, to)` must return the query with `.order(...)` and `.range(from, to)` applied.
export async function fetchAllRows<T = any>(
  build: (from: number, to: number) => PromiseLike<{ data: T[] | null; error: { message: string } | null }>,
  pageSize = 1000,
): Promise<T[]> {
  const rows: T[] = [];
  for (let from = 0; ; from += pageSize) {
    const { data, error } = await build(from, from + pageSize - 1);
    if (error) throw new Error(error.message);
    rows.push(...(data || []));
    if (!data || data.length < pageSize) return rows;
  }
}
