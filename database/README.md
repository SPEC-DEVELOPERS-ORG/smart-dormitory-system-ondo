# ONDO — Online Dormitory System database design (v1.0.0)

This folder is the database deliverable for ONDO: an **ER model** built and viewed in
**DB Mastermind** and a runnable **PostgreSQL 15+ SQL model**, designed with the
`designing-databases` skill (Workflow A: invariants → 3NF → keys/types → FK indexes →
query-driven indexes → `schema_audit.py`).

The design is aligned to the ONDO system design & architecture baseline (v1.0.0), the
Administrator Console, and the student/proctor/officer screens, and it supersedes the
v0.1.0 migration (`001_init_schema.sql`).

---

## Deliverables

| File | What it is |
| --- | --- |
| `ondo_dormitory.dbml` | **ER model** (DBML). Opens in DB Mastermind as a model tab with diagram, enums, relationships, checks and notes. Also importable into dbdiagram.io. |
| `ondo_dormitory_postgres.sql` | **SQL model** (canonical physical schema for PostgreSQL 15+): enums, 23 tables, constraints, FK indexes, partial/expression indexes, triggers, functions, 4 views and the singleton settings seed. |
| `screenshots/01-er-model-dbml.png` | DB Mastermind showing the full 23-table ER diagram and DBML editor. |
| `screenshots/01b-er-area-application-occupancy.png` | DB Mastermind filtered to `application_and_occupancy` (relationships readable). |
| `screenshots/02-sql-model.png` | The canonical SQL model opened in a DB Mastermind SQL tab. |
| `validation/schema_audit.txt` | `designing-databases` audit output (0 findings). |
| `validation/invariant-tests-report.json` | Results of 126 database invariant tests run against the schema. |
| `validation/metrics.json` | Object counts measured from the executed PostgreSQL catalog. |
| `validation/invariant_tests.mjs` | Reproducible PGlite test script (requires `@electric-sql/pglite`). |

**Current DB Mastermind workspace:** the `ondo_dormitory.dbml` model tab and the
`ondo_dormitory_postgres.sql` SQL tab are both open. The pre-existing `schema.dbml` tab
was left untouched; the earlier workspace was backed up to
`...\Temp\opencode\dbm\workspace-backup-20261220-151712.json`.

### Run the SQL model

```powershell
# Target: PostgreSQL 15 or newer, in a dedicated database (e.g. ondo)
psql -U postgres -d ondo -v ON_ERROR_STOP=1 -f ondo_dormitory_postgres.sql
```

The script runs in one transaction (`BEGIN; … COMMIT;`) and seeds the singleton
`system_settings` row (`id = 1`).

### View the ER model

Open `ondo_dormitory.dbml` in DB Mastermind (`Open…` or hand the file to the running
app) or at dbdiagram.io. The diagram is grouped into five areas (TableGroups):

- `core_identity` — users, students, block_assignments
- `physical_hierarchy` — blocks, rooms, beds
- `application_and_occupancy` — applications, allocations, issued_items, withdrawal_requests, inspections, clearance_certificates
- `services_and_governance` — complaints, complaint_replies, maintenance_tickets, fee_fines, notices, notifications
- `system_administration` — system_settings, sis_sync_runs, sis_sync_errors, backup_runs, audit_logs

---

## Measured shape of the SQL schema

From `validation/metrics.json` (measured from the executed PGlite catalog):

| Object | Count |
| --- | --- |
| Tables | 23 |
| Columns | 280 |
| Enum types | 25 |
| Primary keys | 23 |
| Foreign keys | 40 |
| Unique constraints | 8 |
| CHECK constraints (incl. named domain checks) | 86 |
| Indexes (incl. PK indexes) | 92 |
| Partial or expression indexes | 8 |
| Views | 4 |
| Functions | 22 |
| Non-internal triggers | 33 |

All 40 foreign keys have an index whose **leftmost column** is the FK column
(`schema_audit.py` FK001 = 0). The former v0.1.0 migration had 12 missing FK indexes.

### Changes from v0.1.0

- **New tables (6):** `fee_fines`, `block_assignments`, `system_settings`,
  `sis_sync_runs`, `sis_sync_errors`, `backup_runs`.
- **New enums (6):** `fee_type`, `fee_status`, `sis_sync_mode`, `sis_sync_status`,
  `backup_type`, `backup_status`; `complaint_category` expanded from 6 to 10 values
  (adds `plumbing`, `electrical`, `furniture`, `key`).
- **Hardened columns:** `users.failed_login_attempts` and `users.locked_until` for
  settings-driven lockout; `clearance_certificates.signature_path` for the officer
  signature.
- **Eligibility guards:** `fn_student_has_outstanding_fees`,
  `fn_student_is_eligible` and the `trg_applications_validate_approval` trigger make
  unpaid/partially paid fees block application approval; `fee_fines` also drives
  withdrawal clearance flags.
- **Performance/integrity fixes:** all missing FK indexes added; expression unique
  index `users_email_lower_uidx` on `lower(email)`; GIN index
  `audit_logs_metadata_gin_idx`; `updated_at` triggers extended to the new mutable
  tables; `block_assignments.updated_at` added.

---

## Business invariants enforced by the schema

1. **Identity and access**
   - `users.university_id` is unique and format-checked; active accounts are
     deactivated, never deleted.
   - Email is case-insensitively unique via `users_email_lower_uidx`.
   - Passwords are stored only as `password_hash` (Argon2id or bcrypt); the lockout
     threshold is `system_settings.max_failed_signins`.
   - `students` is a 1:1 profile for `users` with role `student`; block gender
     segregation uses `students.gender`.
2. **Allocation and bed occupancy**
   - `fn_validate_allocation` rejects an active allocation unless the student is
     active and not blacklisted, the bed belongs to a block matching the student's
     gender, the bed/room are not in maintenance/out_of_service/retired state, and
     the room has a free bed within `rooms.capacity`.
   - `allocations_one_active_per_bed_uidx` and
     `allocations_one_active_per_student_uidx` (partial unique indexes) make double
     booking impossible while retaining history.
   - `blocks.gender_type`, `students.gender`, `rooms.capacity`, `rooms.block_id` and
     `beds.room_id` changes are rejected when they would conflict with an active
     allocation, so the booking guard and the policy writers share one rule -
     including moving an occupied bed or a room with residents between blocks, and
     moving an occupied bed into a full room even of the same gender.
   - The policy guards lock the row they read (target block share locks, target/
     destination room exclusive locks, own row exclusive locks) to serialise with
     the allocation guard and with each other, so a concurrent gender, capacity,
     room or bed move cannot invalidate a committed result.
   - `completed` and `cancelled` allocations are terminal; an allocation cannot be
     reactivated after close-out.
3. **Applications**
   - `applications_one_open_new_uidx` allows one open new application per
     student/academic year; `applications_one_open_room_change_uidx` allows one
     pending (`submitted`/`under_review`) room change per student, so an approved
     change does not block a later request.
   - Approved/rejected/waitlisted rows require `decision_by` and `decision_at`.
   - Approving a student who is inactive, blacklisted, or has an `unpaid` /
     `partially_paid` fee fails in `fn_validate_application_approval`; moving a
     decided application to another student requires a fresh decision timestamp.
     A student change without a fresh decision clears the previous student's
     `decision_by`, `decision_at` and `decision_notes`, so stale metadata cannot
     be reused for a later approval.
4. **Withdrawal and clearance**
   - One `withdrawal_requests` row per allocation; approved/certificate_issued/closed
     statuses require approval metadata and cannot be set while `clearance_blocked`.
     The flag is derived from fee and damaged/lost item records when the status is
     written.
   - Multiple inspections per withdrawal support re-inspection after damage is fixed.
     Only the latest recorded inspection (by `inspected_at`, then `id`) qualifies,
     so a newer `failed` or unresolved `issues_found` result supersedes an older pass.
   - `clearance_certificates` holds one active certificate per withdrawal (partial
     unique index), so a revoked certificate stays as history and a replacement can
     be issued. Insertion requires an approved, unblocked withdrawal with settled
     fees, no damaged/lost items, and a latest inspection that is passing or resolved
     (`issues_found` with `damages_resolved`). References are `ONDO-CLR-YYYY-NNNNNN`
     with at least six suffix digits. A trigger allows only one revocation update;
     deletes and truncates are rejected.
   - The certificate subject is fixed: issuance locks the allocation first, then the
     withdrawal while validating the resident, and the allocation-subject guard
     takes the same locks in the same order, so the certified student/bed cannot
     change concurrently. Once a withdrawal is approved (even if its status later
     returns to draft) its allocation cannot be repointed, its recorded approval
     metadata cannot be cleared (each field is sticky independently, so a draft with
     partial metadata can still update its non-null field), and the allocation
     cannot switch to another resident or bed; a certificate adds the same binding.
     Never-approved draft/submitted withdrawals remain reassignable.
   - Closing a withdrawal completes its active allocation and sets `end_date`, so the
     bed is released to occupancy reporting and the next resident. This release runs
     for both a status update and a withdrawal inserted directly as `closed`. A
     BEFORE trigger locks the allocation before the withdrawal row is updated, using
     the same allocation-first order as issuance and allocation changes to avoid a
     deadlock with a concurrent certificate insert.
   - `issued_items` condition/status rules make returned, damaged and lost states
     internally consistent, including a required `condition_in`; damaged/lost items
     feed the unresolved-damage helper.
5. **Fees and fines**
   - Money is `NUMERIC(12,2)` in NGN. `amount > 0`, `0 <= amount_paid <= amount`.
   - Status agrees with payment: `unpaid` (0 paid, `paid_at` NULL), `partially_paid`
     (0 < paid < amount, `paid_at` NULL), `paid` (`amount_paid = amount`, `paid_at`
     set), `waived` (`paid_at` set).
   - `fn_student_has_outstanding_fees` treats `unpaid` and `partially_paid` as
     blocking.
6. **Complaints, maintenance, notices and notifications**
   - Anonymous complaints must have `student_id IS NULL`; references are
     `ONDO-CMP-YYYY-NNNNNN` with at least six suffix digits; escalation level is
     1–3 (7-day auto-escalation rule);
     resolved/closed states require timestamps; ratings are 1–5.
   - `complaint_replies.is_internal` hides staff notes from students.
   - Maintenance workflow `open → in_progress → resolved → closed`; resolved/closed
     require `resolved_at`.
   - Block-audience notices require `block_id`; expiry must be after publish.
   - Notification statuses `sent`/`read` require `sent_at`; `read` requires `read_at`.
7. **Audit and administration**
   - `audit_logs` rejects `UPDATE`, `DELETE` and `TRUNCATE` through triggers;
     `metadata` must be a JSON object and has a GIN index for containment queries.
   - `system_settings` is a singleton (`id = 1`); range checks mirror the
     Administrator Console: session timeout 5–120 min, password length 8–32,
     max failed sign-ins 3–10, max upload 1–10 MB, Argon2id/bcrypt only, non-empty
     MIME allow-list.
   - `sis_sync_runs` status/counters are consistent (`succeeded` ⇒ 0 errors,
     `completed_with_errors` ⇒ errors > 0, `failed` ⇒ message, running ⇔ no
     `finished_at`); `sis_sync_errors` resolution flag matches `resolved_at`.
   - `backup_runs` consistency: `succeeded` requires file path + size, `failed`
     requires message, timestamps follow status.
8. **Views for reporting**
   - `v_bed_occupancy`, `v_room_occupancy`, `v_withdrawal_overview`,
     `v_student_outstanding_fees`.
   - `v_room_occupancy.available_beds` counts actual vacant, usable physical beds
     (excluding maintenance/retired beds and rooms in maintenance/out_of_service),
     capped by the room's remaining capacity; it never counts unbuilt capacity or
     unusable beds.

---

## Indexing summary

- **FK-side indexes:** every FK column is covered as the leftmost column of an index,
  either by its own index or an existing composite index (e.g. `(user_id, block_id)`).
- **Partial unique indexes (kept in full SQL only):**
  - `allocations_one_active_per_bed_uidx` / `allocations_one_active_per_student_uidx`
  - `applications_one_open_new_uidx` / `applications_one_open_room_change_uidx`
  - `block_assignments_one_active_uidx`
  - `clearance_certificates_one_active_uidx`
  - `notifications_pending_idx` (dispatcher queue)
- **Expression index:** `users_email_lower_uidx ON users (lower(email))`.
- **JSONB:** `audit_logs_metadata_gin_idx USING gin (metadata)`.
- **Query-driven composites:** application/status/date pairs, complaint
  status/escalation, maintenance status/category, notices audience/published,
  user notifications `(user_id, created_at)`.
- DBML has no expression-index or partial-index syntax; the ER model documents these
  in table notes, and the canonical SQL is the authority.

---

## DB Mastermind export

The DB Mastermind `SQL DDL → PostgreSQL` snapshot is **not included** in this
repository, so its byte size, hash and object counts cannot be verified from this
checkout. To regenerate it, open `ondo_dormitory.dbml` in DB Mastermind 1.6.0 and use
`SQL DDL → PostgreSQL`.

**Use `ondo_dormitory_postgres.sql` for execution.** DB Mastermind's model DDL export
does not emit:

- `CREATE TYPE … AS ENUM` definitions (columns reference the custom enum types)
- helper functions/sequences used in defaults (`fn_next_clearance_reference()`,
  `fn_next_complaint_reference()`)
- triggers, trigger functions and views
- partial/expression indexes and the JSONB GIN index
- the `system_settings` seed row

It also emits `GENERATED BY DEFAULT AS IDENTITY` (the canonical SQL uses
`GENERATED ALWAYS AS IDENTITY`) and quoted identifiers. The export parses under
`pglast` (164 statements) but is not standalone-runnable without the enum types and
helper functions.

---

## Validation performed

| Check | Result |
| --- | --- |
| `designing-databases` / `schema_audit.py --engine postgres` | **Parsed 23 table(s); 0 finding(s).** (was 13 findings on v0.1.0: 12 FK001 errors + 1 COL005 info) |
| `pglast` (PostgreSQL parser) | Canonical SQL parses OK |
| PGlite execution | Full script executed cleanly in one transaction |
| Invariant test suite (`validation/invariant_tests.mjs`) | **126 passed / 126**, 0 failed; 0 unexpected error codes |
| DB Mastermind 1.6.0.0 | Model loaded: 0 parse errors, 23 tables in all five areas; SQL file opened in a SQL tab |

The 126 invariant tests cover: case-insensitive email uniqueness, hierarchy
uniqueness, active block-assignment uniqueness, gender segregation, room-capacity
limits, housing-policy change guards (including occupied bed/room block moves both
incompatible and compatible, and rejection of an occupied bed move into a full
same-gender room), double-booking prevention, maintenance-bed rejection,
application open-uniqueness, approval-decision checks and student-change protection
(including clearing stale decision metadata before a fresh decision), outstanding-fee
approval blocks, partial/full payment transitions, item return consistency,
certificate issuance prerequisites (including latest-inspection precedence over an
older pass), immutability/revocation/delete/truncate guards (including the
certificate ID guard exercised with `SET id = DEFAULT`), replacement after
revocation, certificate subject protection, approved-withdrawal allocation binding
(including return to draft, blocking metadata clearing, partial approval metadata
updates, and preventing allocation resident/bed switches), withdrawal bed release
on update and direct closed insert, terminal allocation status, reference-width
generation, anonymous-complaint identity guard, escalation/rating/status checks,
maintenance/notice/notification constraints, audit append-only behavior and JSONB
containment, settings singleton/range/trigger updates, SIS sync/backup consistency,
and all four views (including availability excluding nonexistent and unusable beds).
Observed expected SQLSTATEs:
`23505` (unique_violation), `23514` (check_violation), `42501`
(insufficient_privilege).

A defect found during testing — `block_assignments` was listed in the `updated_at`
trigger array without an `updated_at` column — was fixed by adding the column to both
the ER and SQL models.

### Reproduce

Run these from the repository root (the folder that contains `database/`).

```powershell
$schema = "database/ondo_dormitory_postgres.sql"
$skill  = Join-Path $env:USERPROFILE ".agents\skills\designing-databases\scripts\schema_audit.py"

# 1) Audit with the designing-databases skill (set $skill to your install location)
python $skill $schema --engine postgres

# 2) Parse with a real PostgreSQL parser (pip install pglast)
python -c "import pglast, sys; s=open(sys.argv[1], encoding='utf-8').read(); print(len(pglast.parse_sql(s)), 'statements OK')" $schema

# 3) Execute + invariant tests
cd database/validation
npm install @electric-sql/pglite
node invariant_tests.mjs
```

---

## Design notes and trade-offs

- **Statuses are enums.** They are self-documenting and compact for a bounded
  workflow; adding a value requires `ALTER TYPE … ADD VALUE` (a migration), which is
  acceptable for ONDO's fixed workflow states. Reference data with free-form growth
  (e.g. departments) stays `text`.
- **Reference numbers use sequences** (`clearance_reference_seq`,
  `complaint_reference_seq`) via helper functions; sequence values are not rolled
  back, so references are unique but may have gaps.
- **`audit_logs.metadata` GIN index:** added to support JSONB containment queries
  (`@>`). For a very write-heavy audit stream, monitor GIN write overhead; the index
  can be dropped if metadata queries are never used.
- **`system_settings.id` is `BIGINT`** even though the table is a singleton; the
  `CHECK (id = 1)` is the real bound. This keeps key width uniform across the schema
  and passes PK005.
- **`clearance_certificates`** is intentionally nearly append-only: revocation is the
  only permitted mutation; deletes and truncates are rejected by triggers. Revoked
  rows are retained and a partial unique index permits one active replacement per
  withdrawal.
- **`students` uses `ON DELETE RESTRICT`**; students exit by status change, never
  deletion, preserving allocation/fee/clearance history.
- **DB Mastermind/DBML caveat:** expression and partial indexes cannot be parsed in
  `.dbml` index blocks; keep them in the SQL migration. The existing v0.1.0 workspace
  model `schema.dbml` still uses unsupported expression-index syntax and reports a
  parse error; the new v1.0.0 `ondo_dormitory.dbml` is clean.

---

## Workspace backup

Before opening new tabs, the original DB Mastermind workspace state was preserved at:

`C:\Users\abene\AppData\Local\Temp\opencode\dbm\workspace-backup-20261220-151712.json`

Original downloads (`schema (1).dbml`, `001_init_schema.sql`) and the `C:\Users\abene\ondo`
skeleton were not modified.
