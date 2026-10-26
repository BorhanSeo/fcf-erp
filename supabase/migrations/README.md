# Database migrations

New database changes go here as numbered files (`001_*.sql`, `002_*.sql`, ...).

Rules:
- Nothing in this folder is run on the live database until the owner approves it.
- Every migration is tested first on a separate test Supabase project.
- Take a full backup (`node scripts/backup-db.mjs`) right before running anything on live.
- The older one-off scripts in `supabase/` are kept for history; the live database state is
  captured with `supabase/inspect_live_schema.sql` (read-only).
