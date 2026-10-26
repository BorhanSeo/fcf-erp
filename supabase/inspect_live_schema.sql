-- ============================================================
-- FCF ERP — LIVE SCHEMA INSPECTION (READ-ONLY, changes nothing)
-- Run in: Supabase Dashboard → SQL Editor → New Query → Run
-- Then copy the single JSON value from the result and save it as
-- live_schema.json (or paste it back to the developer).
-- ============================================================
SELECT json_build_object(
  'generated_at', now(),

  'tables', (
    SELECT json_agg(json_build_object(
      'table', c.table_name,
      'columns', (
        SELECT json_agg(json_build_object(
          'name', col.column_name, 'type', col.data_type,
          'nullable', col.is_nullable, 'default', col.column_default
        ) ORDER BY col.ordinal_position)
        FROM information_schema.columns col
        WHERE col.table_schema = 'public' AND col.table_name = c.table_name
      )
    ) ORDER BY c.table_name)
    FROM information_schema.tables c
    WHERE c.table_schema = 'public' AND c.table_type = 'BASE TABLE'
  ),

  'constraints', (
    SELECT json_agg(json_build_object(
      'table', conrelid::regclass::text, 'name', conname,
      'definition', pg_get_constraintdef(oid)
    ) ORDER BY conrelid::regclass::text, conname)
    FROM pg_constraint
    WHERE connamespace = 'public'::regnamespace
  ),

  'triggers', (
    SELECT json_agg(json_build_object(
      'table', event_object_table, 'name', trigger_name,
      'timing', action_timing, 'event', event_manipulation,
      'action', action_statement
    ) ORDER BY event_object_table, trigger_name)
    FROM information_schema.triggers
    WHERE trigger_schema = 'public'
  ),

  'functions', (
    SELECT json_agg(json_build_object(
      'name', p.proname, 'definition', pg_get_functiondef(p.oid)
    ) ORDER BY p.proname)
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace AND p.prokind = 'f'
  ),

  'views', (
    SELECT json_agg(json_build_object(
      'name', table_name, 'definition', view_definition
    ) ORDER BY table_name)
    FROM information_schema.views
    WHERE table_schema = 'public'
  ),

  'policies', (
    SELECT json_agg(json_build_object(
      'table', tablename, 'name', policyname, 'command', cmd,
      'roles', roles, 'using', qual, 'with_check', with_check
    ) ORDER BY tablename, policyname)
    FROM pg_policies
    WHERE schemaname = 'public'
  ),

  'rls_enabled', (
    SELECT json_agg(json_build_object('table', relname, 'rls', relrowsecurity) ORDER BY relname)
    FROM pg_class
    WHERE relnamespace = 'public'::regnamespace AND relkind = 'r'
  ),

  'sequences', (
    SELECT json_agg(sequence_name ORDER BY sequence_name)
    FROM information_schema.sequences
    WHERE sequence_schema = 'public'
  )
) AS live_schema;
