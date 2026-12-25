-- =============================================================================
-- ONDO — Online Dormitory System
-- PostgreSQL schema v1.0.0 (target: PostgreSQL 15+)
--
-- ER model:   ondo_dormitory.dbml (open in DB Mastermind for the diagram / ER)
-- SQL model:  this file (authoritative physical schema)
-- Supersedes: 001_init_schema.sql (v0.1.0). Adds FeeFine, staff block
--             assignments, admin/SIS/backup/security tables, and the supporting
--             indexes and guards required by the v1.0 architecture baseline.
--
-- Design order (designing-databases, Workflow A):
--   invariants -> 3NF -> keys/types -> FK indexes -> query-driven indexes
-- All money is NUMERIC(12,2) in NGN; all wall-clock events are TIMESTAMPTZ.
-- =============================================================================

BEGIN;

-- -----------------------------------------------------------------------------
-- Enumerated domains
-- -----------------------------------------------------------------------------

CREATE TYPE user_role AS ENUM (
    'student', 'dormitory_officer', 'proctor', 'store_keeper', 'registrar', 'system_admin'
);

CREATE TYPE gender_type AS ENUM ('male', 'female');

CREATE TYPE student_status AS ENUM ('active', 'graduated', 'withdrawn', 'suspended');

CREATE TYPE room_status AS ENUM ('available', 'occupied', 'maintenance', 'out_of_service');

CREATE TYPE bed_status AS ENUM ('available', 'occupied', 'maintenance', 'retired');

CREATE TYPE application_type AS ENUM ('new', 'room_change');

CREATE TYPE application_status AS ENUM (
    'submitted', 'under_review', 'approved', 'waitlisted', 'rejected', 'cancelled'
);

CREATE TYPE allocation_status AS ENUM ('active', 'completed', 'cancelled');

CREATE TYPE item_condition AS ENUM ('good', 'fair', 'damaged', 'missing');

CREATE TYPE item_status AS ENUM ('issued', 'returned', 'damaged', 'lost');

-- Draft -> Submitted -> Inspection scheduled -> Inspected -> Approved
--       -> Certificate issued -> Closed
-- Inspected may branch to Issues found -> Resolved before approval.
CREATE TYPE withdrawal_status AS ENUM (
    'draft', 'submitted', 'inspection_scheduled', 'inspected',
    'issues_found', 'resolved', 'approved', 'certificate_issued',
    'closed', 'rejected', 'cancelled'
);

CREATE TYPE inspection_result AS ENUM ('pass', 'issues_found', 'failed');

CREATE TYPE complaint_category AS ENUM (
    'noise', 'cleanliness', 'safety', 'damage', 'behavior',
    'plumbing', 'electrical', 'furniture', 'key', 'other'
);

CREATE TYPE complaint_status AS ENUM (
    'open', 'in_progress', 'escalated', 'resolved', 'closed', 'reopened'
);

CREATE TYPE maintenance_category AS ENUM (
    'plumbing', 'electricity', 'furniture', 'internet', 'cleanliness', 'other'
);

CREATE TYPE maintenance_status AS ENUM ('open', 'in_progress', 'resolved', 'closed');

CREATE TYPE fee_type AS ENUM (
    'accommodation', 'damage', 'late_payment', 'key_replacement', 'other'
);

CREATE TYPE fee_status AS ENUM ('unpaid', 'partially_paid', 'paid', 'waived');

CREATE TYPE notice_audience AS ENUM ('all', 'students', 'staff', 'block');

CREATE TYPE notification_channel AS ENUM ('in_app', 'email', 'sms');

CREATE TYPE notification_status AS ENUM ('pending', 'sent', 'failed', 'read');

CREATE TYPE sis_sync_mode AS ENUM ('manual', 'scheduled');

CREATE TYPE sis_sync_status AS ENUM ('running', 'succeeded', 'completed_with_errors', 'failed');

CREATE TYPE backup_type AS ENUM ('automatic', 'manual');

CREATE TYPE backup_status AS ENUM ('running', 'succeeded', 'failed');

-- -----------------------------------------------------------------------------
-- Shared functions and reference sequences
-- -----------------------------------------------------------------------------

CREATE FUNCTION fn_set_updated_at() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- Human-readable, year-scoped references printed on certificates and complaints.
CREATE SEQUENCE clearance_reference_seq;
CREATE SEQUENCE complaint_reference_seq;

CREATE FUNCTION fn_next_clearance_reference() RETURNS text
LANGUAGE sql VOLATILE AS $$
    SELECT format(
        'ONDO-CLR-%s-%s',
        to_char(CURRENT_DATE, 'YYYY'),
        lpad(s.n::text, GREATEST(6, length(s.n::text)), '0')
    )
      FROM (SELECT nextval('clearance_reference_seq') AS n) AS s;
$$;

CREATE FUNCTION fn_next_complaint_reference() RETURNS text
LANGUAGE sql VOLATILE AS $$
    SELECT format(
        'ONDO-CMP-%s-%s',
        to_char(CURRENT_DATE, 'YYYY'),
        lpad(s.n::text, GREATEST(6, length(s.n::text)), '0')
    )
      FROM (SELECT nextval('complaint_reference_seq') AS n) AS s;
$$;

-- -----------------------------------------------------------------------------
-- Identity and people
-- -----------------------------------------------------------------------------

-- FR-01, FR-15: every actor that can authenticate; roles drive server-side RBAC.
CREATE TABLE users (
    id                    bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    university_id         text        NOT NULL UNIQUE,
    full_name             text        NOT NULL,
    role                  user_role   NOT NULL,
    email                 text        NOT NULL,
    phone                 text,
    password_hash         text        NOT NULL,
    is_active             boolean     NOT NULL DEFAULT true,
    failed_login_attempts smallint    NOT NULL DEFAULT 0,
    locked_until          timestamptz,
    last_login_at         timestamptz,
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT users_university_id_format
        CHECK (university_id ~ '^[A-Za-z0-9/-]{4,32}$'),
    CONSTRAINT users_email_format
        CHECK (email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
    CONSTRAINT users_full_name_not_blank CHECK (btrim(full_name) <> ''),
    CONSTRAINT users_failed_login_attempts_non_negative CHECK (failed_login_attempts >= 0)
);

-- Case-insensitive uniqueness of email (not expressible in DBML index syntax).
CREATE UNIQUE INDEX users_email_lower_uidx ON users (lower(email));
CREATE INDEX users_role_idx ON users (role);

COMMENT ON TABLE users IS 'All authenticatable actors; users are deactivated, never deleted.';
COMMENT ON COLUMN users.university_id IS 'Login identifier issued by the university (staff or student format).';
COMMENT ON COLUMN users.password_hash IS 'Argon2id/bcrypt hash; plaintext passwords are never stored or logged.';
COMMENT ON COLUMN users.failed_login_attempts IS 'Consecutive failed sign-ins; lockout threshold comes from system_settings.max_failed_signins.';

-- 1:1 profile for users with role = student. Gender drives block segregation.
CREATE TABLE students (
    user_id                  bigint        PRIMARY KEY REFERENCES users (id) ON DELETE RESTRICT,
    department               text          NOT NULL,
    year                     smallint      NOT NULL,
    gender                   gender_type   NOT NULL,
    special_needs            text,
    distance_from_campus_km  numeric(5,1),
    status                   student_status NOT NULL DEFAULT 'active',
    is_blacklisted           boolean       NOT NULL DEFAULT false,
    blacklist_reason         text,
    created_at               timestamptz   NOT NULL DEFAULT now(),
    updated_at               timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT students_department_not_blank CHECK (btrim(department) <> ''),
    CONSTRAINT students_year_range CHECK (year BETWEEN 1 AND 6),
    CONSTRAINT students_distance_non_negative
        CHECK (distance_from_campus_km IS NULL OR distance_from_campus_km >= 0),
    CONSTRAINT students_blacklist_reason_required
        CHECK (NOT is_blacklisted OR blacklist_reason IS NOT NULL)
);

CREATE INDEX students_status_idx ON students (status);

COMMENT ON TABLE students IS 'Dormitory profile of a student user (1:1 with users).';
COMMENT ON COLUMN students.distance_from_campus_km IS 'Allocation priority input for rule-based bed allocation.';

-- -----------------------------------------------------------------------------
-- Physical hierarchy: Block -> Room -> Bed
-- -----------------------------------------------------------------------------

CREATE TABLE blocks (
    id          bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text        NOT NULL UNIQUE,
    gender_type gender_type NOT NULL,
    floors      smallint    NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    updated_at  timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT blocks_name_not_blank CHECK (btrim(name) <> ''),
    CONSTRAINT blocks_floors_range CHECK (floors BETWEEN 1 AND 20)
);

COMMENT ON TABLE blocks IS 'Dormitory block; single-gender by policy.';

CREATE TABLE rooms (
    id         bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    block_id   bigint      NOT NULL REFERENCES blocks (id) ON DELETE RESTRICT,
    floor      smallint    NOT NULL,
    number     text        NOT NULL,
    capacity   smallint    NOT NULL,
    status     room_status NOT NULL DEFAULT 'available',
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT rooms_block_number_unique UNIQUE (block_id, number),
    CONSTRAINT rooms_floor_non_negative CHECK (floor >= 0),
    CONSTRAINT rooms_capacity_positive CHECK (capacity > 0),
    CONSTRAINT rooms_number_not_blank CHECK (btrim(number) <> '')
);

CREATE INDEX rooms_status_idx ON rooms (status);

-- Proctor -> block assignment used to route inspections and complaints.
CREATE TABLE block_assignments (
    id          bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id     bigint      NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    block_id    bigint      NOT NULL REFERENCES blocks (id) ON DELETE CASCADE,
    assigned_at timestamptz NOT NULL DEFAULT now(),
    ended_at    timestamptz,
    updated_at  timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT block_assignments_period_valid
        CHECK (ended_at IS NULL OR ended_at > assigned_at)
);

CREATE INDEX block_assignments_user_block_idx ON block_assignments (user_id, block_id);
CREATE INDEX block_assignments_block_idx ON block_assignments (block_id);
-- One active assignment per staff member and block.
CREATE UNIQUE INDEX block_assignments_one_active_uidx
    ON block_assignments (user_id, block_id) WHERE ended_at IS NULL;

COMMENT ON TABLE block_assignments IS 'Proctor/block supervisor assignments. ended_at NULL means active.';

CREATE TABLE beds (
    id         bigint     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    room_id    bigint     NOT NULL REFERENCES rooms (id) ON DELETE CASCADE,
    label      text       NOT NULL,
    status     bed_status NOT NULL DEFAULT 'available',
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT beds_room_label_unique UNIQUE (room_id, label),
    CONSTRAINT beds_label_not_blank CHECK (btrim(label) <> '')
);

CREATE INDEX beds_status_idx ON beds (status);

COMMENT ON TABLE beds IS 'A single allocatable bed; at most one active allocation (partial unique index below).';

-- -----------------------------------------------------------------------------
-- Applications, allocations, issued items, withdrawal and clearance
-- -----------------------------------------------------------------------------

-- FR-02..FR-06: new bed application or room-change request.
CREATE TABLE applications (
    id                    bigint             GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_id            bigint             NOT NULL REFERENCES students (user_id) ON DELETE RESTRICT,
    academic_year         text               NOT NULL,
    application_type      application_type   NOT NULL DEFAULT 'new',
    preferred_roommate_id bigint             REFERENCES students (user_id) ON DELETE SET NULL,
    requested_room_id     bigint             REFERENCES rooms (id) ON DELETE SET NULL,
    reason                text,
    doc_path              text,
    status                application_status NOT NULL DEFAULT 'submitted',
    submitted_at          timestamptz        NOT NULL DEFAULT now(),
    decision_by           bigint             REFERENCES users (id) ON DELETE SET NULL,
    decision_at           timestamptz,
    decision_notes        text,
    created_at            timestamptz        NOT NULL DEFAULT now(),
    updated_at            timestamptz        NOT NULL DEFAULT now(),
    CONSTRAINT applications_academic_year_format
        CHECK (academic_year ~ '^[0-9]{4}/[0-9]{4}$'),
    CONSTRAINT applications_no_self_roommate
        CHECK (preferred_roommate_id IS NULL OR preferred_roommate_id <> student_id),
    CONSTRAINT applications_room_change_needs_room
        CHECK (application_type <> 'room_change' OR requested_room_id IS NOT NULL),
    CONSTRAINT applications_decision_consistency
        CHECK (decision_at IS NULL OR decision_by IS NOT NULL),
    CONSTRAINT applications_decided_status_has_decision
        CHECK (status NOT IN ('approved', 'rejected', 'waitlisted') OR decision_at IS NOT NULL)
);

CREATE INDEX applications_student_year_idx ON applications (student_id, academic_year);
CREATE INDEX applications_status_submitted_idx ON applications (status, submitted_at);
CREATE INDEX applications_preferred_roommate_idx ON applications (preferred_roommate_id);
CREATE INDEX applications_requested_room_idx ON applications (requested_room_id);
CREATE INDEX applications_decision_by_idx ON applications (decision_by);

-- One open application of each kind per student.
CREATE UNIQUE INDEX applications_one_open_new_uidx
    ON applications (student_id, academic_year)
    WHERE application_type = 'new'
      AND status IN ('submitted', 'under_review', 'waitlisted', 'approved');

CREATE UNIQUE INDEX applications_one_open_room_change_uidx
    ON applications (student_id)
    WHERE application_type = 'room_change'
      AND status IN ('submitted', 'under_review');

COMMENT ON TABLE applications IS 'Dormitory application and room-change request workflow.';
COMMENT ON COLUMN applications.status IS 'approved/rejected/waitlisted require decision_by + decision_at; approval checks eligibility and unpaid fees.';

-- FR-05: student <-> bed occupancy.
CREATE TABLE allocations (
    id             bigint            GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_id     bigint            NOT NULL REFERENCES students (user_id) ON DELETE RESTRICT,
    bed_id         bigint            NOT NULL REFERENCES beds (id) ON DELETE RESTRICT,
    application_id bigint            REFERENCES applications (id) ON DELETE SET NULL,
    start_date     date              NOT NULL DEFAULT CURRENT_DATE,
    end_date       date,
    status         allocation_status NOT NULL DEFAULT 'active',
    allocated_by   bigint            REFERENCES users (id) ON DELETE SET NULL,
    notes          text,
    created_at     timestamptz       NOT NULL DEFAULT now(),
    updated_at     timestamptz       NOT NULL DEFAULT now(),
    CONSTRAINT allocations_date_order CHECK (end_date IS NULL OR end_date >= start_date)
);

CREATE INDEX allocations_student_status_idx ON allocations (student_id, status);
CREATE INDEX allocations_bed_status_idx ON allocations (bed_id, status);
CREATE INDEX allocations_application_idx ON allocations (application_id);
CREATE INDEX allocations_allocated_by_idx ON allocations (allocated_by);

-- The double-booking guarantee: at most one active allocation per bed and per student.
CREATE UNIQUE INDEX allocations_one_active_per_bed_uidx
    ON allocations (bed_id) WHERE status = 'active';

CREATE UNIQUE INDEX allocations_one_active_per_student_uidx
    ON allocations (student_id) WHERE status = 'active';

COMMENT ON TABLE allocations IS 'Bed occupancy. Partial unique indexes prevent double booking; trigger enforces gender and allocatable state.';

-- FR-08: furniture/key handed over at check-in and returned at check-out.
CREATE TABLE issued_items (
    id            bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    allocation_id bigint         NOT NULL REFERENCES allocations (id) ON DELETE CASCADE,
    item_name     text           NOT NULL,
    item_code     text,
    condition_out item_condition NOT NULL DEFAULT 'good',
    condition_in  item_condition,
    status        item_status    NOT NULL DEFAULT 'issued',
    issued_at     timestamptz    NOT NULL DEFAULT now(),
    returned_at   timestamptz,
    notes         text,
    created_at    timestamptz    NOT NULL DEFAULT now(),
    updated_at    timestamptz    NOT NULL DEFAULT now(),
    CONSTRAINT issued_items_name_not_blank CHECK (btrim(item_name) <> ''),
    CONSTRAINT issued_items_allocation_item_unique
        UNIQUE NULLS NOT DISTINCT (allocation_id, item_name, item_code),
    CONSTRAINT issued_items_return_consistency CHECK (
        (status = 'issued' AND returned_at IS NULL AND condition_in IS NULL)
        OR (status = 'returned' AND returned_at IS NOT NULL
            AND condition_in IS NOT NULL AND condition_in IN ('good', 'fair'))
        OR (status = 'damaged' AND returned_at IS NOT NULL
            AND condition_in IS NOT NULL AND condition_in = 'damaged')
        OR (status = 'lost' AND returned_at IS NOT NULL
            AND condition_in IS NOT NULL AND condition_in = 'missing')
    )
);

CREATE INDEX issued_items_allocation_status_idx ON issued_items (allocation_id, status);

COMMENT ON TABLE issued_items IS 'Bed, mattress, locker and key issued to a student; returned condition feeds clearance.';

-- FR-07..FR-09: 9-step withdrawal close-out; blocked while dues or damages remain.
CREATE TABLE withdrawal_requests (
    id                bigint            GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    allocation_id     bigint            NOT NULL REFERENCES allocations (id) ON DELETE RESTRICT,
    reason            text              NOT NULL,
    leave_date        date              NOT NULL,
    status            withdrawal_status NOT NULL DEFAULT 'draft',
    clearance_blocked boolean           NOT NULL DEFAULT false,
    blocked_reason    text,
    submitted_at      timestamptz,
    approved_by       bigint            REFERENCES users (id) ON DELETE SET NULL,
    approved_at       timestamptz,
    closed_at         timestamptz,
    created_at        timestamptz       NOT NULL DEFAULT now(),
    updated_at        timestamptz       NOT NULL DEFAULT now(),
    CONSTRAINT withdrawal_requests_allocation_unique UNIQUE (allocation_id),
    CONSTRAINT withdrawal_requests_reason_not_blank CHECK (btrim(reason) <> ''),
    CONSTRAINT withdrawal_requests_blocked_reason_required
        CHECK (NOT clearance_blocked OR blocked_reason IS NOT NULL),
    CONSTRAINT withdrawal_requests_approver_consistency
        CHECK (approved_at IS NULL OR approved_by IS NOT NULL),
    CONSTRAINT withdrawal_requests_approved_status_has_approval
        CHECK (status NOT IN ('approved', 'certificate_issued', 'closed')
               OR (approved_at IS NOT NULL AND approved_by IS NOT NULL)),
    CONSTRAINT withdrawal_requests_not_blocked_when_approved
        CHECK (NOT clearance_blocked OR status NOT IN ('approved', 'certificate_issued', 'closed')),
    CONSTRAINT withdrawal_requests_closed_has_time
        CHECK (status <> 'closed' OR closed_at IS NOT NULL)
);

CREATE INDEX withdrawal_requests_status_leave_idx ON withdrawal_requests (status, leave_date);
CREATE INDEX withdrawal_requests_approved_by_idx ON withdrawal_requests (approved_by);

COMMENT ON TABLE withdrawal_requests IS 'Close-out request; clearance_blocked is set when items are damaged/lost or fees are unpaid.';

-- FR-08: proctor room inspection; multiple inspections allow re-inspection.
CREATE TABLE inspections (
    id              bigint            GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    withdrawal_id   bigint            NOT NULL REFERENCES withdrawal_requests (id) ON DELETE CASCADE,
    inspector_id    bigint            NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    scheduled_for   timestamptz,
    inspected_at    timestamptz,
    result          inspection_result,
    notes           text,
    photo_paths     text[]            NOT NULL DEFAULT '{}',
    damages_resolved boolean          NOT NULL DEFAULT false,
    created_at      timestamptz       NOT NULL DEFAULT now(),
    updated_at      timestamptz       NOT NULL DEFAULT now(),
    CONSTRAINT inspections_result_needs_time
        CHECK (result IS NULL OR inspected_at IS NOT NULL),
    CONSTRAINT inspections_resolved_needs_result
        CHECK (NOT damages_resolved
               OR (result IS NOT NULL AND result = 'issues_found'))
);

CREATE INDEX inspections_withdrawal_inspected_idx ON inspections (withdrawal_id, inspected_at);
CREATE INDEX inspections_inspector_idx ON inspections (inspector_id);

-- FR-10, FR-11: immutable, QR-verifiable certificate; one active per withdrawal,
-- and only one revocation is allowed before the row becomes immutable history.
CREATE TABLE clearance_certificates (
    id             bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    withdrawal_id  bigint      NOT NULL REFERENCES withdrawal_requests (id) ON DELETE RESTRICT,
    reference_no   text        NOT NULL UNIQUE DEFAULT fn_next_clearance_reference(),
    issued_at      timestamptz NOT NULL DEFAULT now(),
    qr_payload     text        NOT NULL,
    content_hash   text        NOT NULL,
    pdf_path       text        NOT NULL,
    signature_path text,
    approved_by    bigint      NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    revoked_at     timestamptz,
    revoke_reason  text,
    created_at     timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT clearance_certificates_reference_format
        CHECK (reference_no ~ '^ONDO-CLR-[0-9]{4}-[0-9]{6,}$'),
    CONSTRAINT clearance_certificates_revoke_consistency
        CHECK ((revoked_at IS NULL) = (revoke_reason IS NULL)),
    CONSTRAINT clearance_certificates_qr_payload_not_blank CHECK (btrim(qr_payload) <> ''),
    CONSTRAINT clearance_certificates_content_hash_not_blank CHECK (btrim(content_hash) <> ''),
    CONSTRAINT clearance_certificates_pdf_path_not_blank CHECK (btrim(pdf_path) <> ''),
    CONSTRAINT clearance_certificates_signature_path_not_blank
        CHECK (signature_path IS NULL OR btrim(signature_path) <> '')
);

CREATE INDEX clearance_certificates_approved_by_idx ON clearance_certificates (approved_by);
CREATE INDEX clearance_certificates_issued_at_idx ON clearance_certificates (issued_at);
CREATE INDEX clearance_certificates_withdrawal_idx ON clearance_certificates (withdrawal_id);
-- One live certificate per withdrawal; revoked rows stay as history so a
-- replacement can be issued once the prerequisites are met.
CREATE UNIQUE INDEX clearance_certificates_one_active_uidx
    ON clearance_certificates (withdrawal_id) WHERE revoked_at IS NULL;

COMMENT ON TABLE clearance_certificates IS 'Append-only clearance proof; one active certificate per withdrawal, updates limited to one revocation, deletes and truncates rejected by triggers.';
COMMENT ON COLUMN clearance_certificates.signature_path IS 'Optional scanned/drawn officer signature image stored with the certificate.';

-- -----------------------------------------------------------------------------
-- Services and governance
-- -----------------------------------------------------------------------------

-- Optional anonymity + auto-escalation (7 days without reply -> next level).
CREATE TABLE complaints (
    id               bigint             GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reference_no     text               NOT NULL UNIQUE DEFAULT fn_next_complaint_reference(),
    student_id       bigint             REFERENCES students (user_id) ON DELETE SET NULL,
    room_id          bigint             REFERENCES rooms (id) ON DELETE SET NULL,
    category         complaint_category NOT NULL,
    description      text               NOT NULL,
    is_anonymous     boolean            NOT NULL DEFAULT false,
    photo_paths      text[]             NOT NULL DEFAULT '{}',
    status           complaint_status   NOT NULL DEFAULT 'open',
    escalation_level smallint           NOT NULL DEFAULT 1,
    assigned_to      bigint             REFERENCES users (id) ON DELETE SET NULL,
    escalated_at     timestamptz,
    resolved_at      timestamptz,
    closed_at        timestamptz,
    reopened_at      timestamptz,
    rating           smallint,
    created_at       timestamptz        NOT NULL DEFAULT now(),
    updated_at       timestamptz        NOT NULL DEFAULT now(),
    CONSTRAINT complaints_reference_format
        CHECK (reference_no ~ '^ONDO-CMP-[0-9]{4}-[0-9]{6,}$'),
    CONSTRAINT complaints_description_not_blank CHECK (btrim(description) <> ''),
    CONSTRAINT complaints_anonymous_has_no_identity
        CHECK (NOT is_anonymous OR student_id IS NULL),
    CONSTRAINT complaints_escalation_range CHECK (escalation_level BETWEEN 1 AND 3),
    CONSTRAINT complaints_rating_range CHECK (rating IS NULL OR rating BETWEEN 1 AND 5),
    CONSTRAINT complaints_resolved_has_time
        CHECK (status NOT IN ('resolved', 'closed') OR resolved_at IS NOT NULL),
    CONSTRAINT complaints_closed_has_time
        CHECK (status <> 'closed' OR closed_at IS NOT NULL)
);

CREATE INDEX complaints_status_escalation_idx ON complaints (status, escalation_level);
CREATE INDEX complaints_student_idx ON complaints (student_id);
CREATE INDEX complaints_room_idx ON complaints (room_id);
CREATE INDEX complaints_assigned_to_idx ON complaints (assigned_to);
CREATE INDEX complaints_created_at_idx ON complaints (created_at);

COMMENT ON TABLE complaints IS 'Block complaints. Anonymous rows carry no student_id so identity cannot leak.';
COMMENT ON COLUMN complaints.escalation_level IS '1 = proctor, 2 = dormitory officer, 3 = office head / system admin.';

CREATE TABLE complaint_replies (
    id           bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    complaint_id bigint      NOT NULL REFERENCES complaints (id) ON DELETE CASCADE,
    author_id    bigint      NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    body         text        NOT NULL,
    is_internal  boolean     NOT NULL DEFAULT false,
    created_at   timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT complaint_replies_body_not_blank CHECK (btrim(body) <> '')
);

CREATE INDEX complaint_replies_complaint_created_idx ON complaint_replies (complaint_id, created_at);
CREATE INDEX complaint_replies_author_idx ON complaint_replies (author_id);

COMMENT ON TABLE complaint_replies IS 'Staff reply thread; is_internal hides a note from the student.';

-- FR-12: maintenance tickets, Open -> In progress -> Resolved -> Closed.
CREATE TABLE maintenance_tickets (
    id          bigint               GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_id  bigint               NOT NULL REFERENCES students (user_id) ON DELETE RESTRICT,
    room_id     bigint               NOT NULL REFERENCES rooms (id) ON DELETE RESTRICT,
    category    maintenance_category NOT NULL,
    description text                 NOT NULL,
    photo_paths text[]               NOT NULL DEFAULT '{}',
    status      maintenance_status   NOT NULL DEFAULT 'open',
    assigned_to bigint               REFERENCES users (id) ON DELETE SET NULL,
    resolved_at timestamptz,
    rating      smallint,
    created_at  timestamptz          NOT NULL DEFAULT now(),
    updated_at  timestamptz          NOT NULL DEFAULT now(),
    CONSTRAINT maintenance_tickets_description_not_blank CHECK (btrim(description) <> ''),
    CONSTRAINT maintenance_tickets_rating_range CHECK (rating IS NULL OR rating BETWEEN 1 AND 5),
    CONSTRAINT maintenance_tickets_resolved_has_time
        CHECK (status NOT IN ('resolved', 'closed') OR resolved_at IS NOT NULL)
);

CREATE INDEX maintenance_tickets_status_category_idx ON maintenance_tickets (status, category);
CREATE INDEX maintenance_tickets_student_idx ON maintenance_tickets (student_id);
CREATE INDEX maintenance_tickets_room_idx ON maintenance_tickets (room_id);
CREATE INDEX maintenance_tickets_assigned_to_idx ON maintenance_tickets (assigned_to);

-- Unpaid / partially paid rows reduce eligibility and block withdrawal clearance.
CREATE TABLE fee_fines (
    id            bigint        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    student_id    bigint        NOT NULL REFERENCES students (user_id) ON DELETE RESTRICT,
    inspection_id bigint        REFERENCES inspections (id) ON DELETE SET NULL,
    type          fee_type      NOT NULL,
    description   text,
    amount        numeric(12,2) NOT NULL,
    amount_paid   numeric(12,2) NOT NULL DEFAULT 0,
    status        fee_status    NOT NULL DEFAULT 'unpaid',
    academic_year text,
    due_date      date,
    paid_at       timestamptz,
    recorded_by   bigint        REFERENCES users (id) ON DELETE SET NULL,
    created_at    timestamptz   NOT NULL DEFAULT now(),
    updated_at    timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT fee_fines_amount_positive CHECK (amount > 0),
    CONSTRAINT fee_fines_amount_paid_non_negative CHECK (amount_paid >= 0),
    CONSTRAINT fee_fines_amount_paid_within_amount CHECK (amount_paid <= amount),
    CONSTRAINT fee_fines_academic_year_format
        CHECK (academic_year IS NULL OR academic_year ~ '^[0-9]{4}/[0-9]{4}$'),
    CONSTRAINT fee_fines_status_amount_consistency CHECK (
        (status = 'unpaid' AND amount_paid = 0)
        OR (status = 'partially_paid' AND amount_paid > 0 AND amount_paid < amount)
        OR (status = 'paid' AND amount_paid = amount)
        OR status = 'waived'
    ),
    CONSTRAINT fee_fines_status_paid_at_consistency CHECK (
        (status IN ('unpaid', 'partially_paid') AND paid_at IS NULL)
        OR (status IN ('paid', 'waived') AND paid_at IS NOT NULL)
    )
);

CREATE INDEX fee_fines_student_status_idx ON fee_fines (student_id, status);
CREATE INDEX fee_fines_inspection_idx ON fee_fines (inspection_id);
CREATE INDEX fee_fines_recorded_by_idx ON fee_fines (recorded_by);

COMMENT ON TABLE fee_fines IS 'Fees and fines in NGN; unpaid or partially paid blocks application approval and clearance.';
COMMENT ON COLUMN fee_fines.paid_at IS 'Settlement timestamp: set when status becomes paid or waived, NULL while unpaid/partially paid.';
COMMENT ON COLUMN fee_fines.inspection_id IS 'Optional source inspection when the fine comes from recorded damage.';

CREATE TABLE notices (
    id           bigint          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title        text            NOT NULL,
    body         text            NOT NULL,
    audience     notice_audience NOT NULL DEFAULT 'all',
    block_id     bigint          REFERENCES blocks (id) ON DELETE SET NULL,
    posted_by    bigint          NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    published_at timestamptz     NOT NULL DEFAULT now(),
    expires_at   timestamptz,
    is_pinned    boolean         NOT NULL DEFAULT false,
    created_at   timestamptz     NOT NULL DEFAULT now(),
    updated_at   timestamptz     NOT NULL DEFAULT now(),
    CONSTRAINT notices_title_not_blank CHECK (btrim(title) <> ''),
    CONSTRAINT notices_body_not_blank CHECK (btrim(body) <> ''),
    CONSTRAINT notices_block_audience_consistency
        CHECK ((audience = 'block') = (block_id IS NOT NULL)),
    CONSTRAINT notices_expiry_after_publish
        CHECK (expires_at IS NULL OR expires_at > published_at)
);

CREATE INDEX notices_published_at_idx ON notices (published_at);
CREATE INDEX notices_audience_published_idx ON notices (audience, published_at);
CREATE INDEX notices_block_published_idx ON notices (block_id, published_at);
CREATE INDEX notices_posted_by_idx ON notices (posted_by);

-- FR-13: email / SMS / in-app alerts and their delivery state.
CREATE TABLE notifications (
    id                bigint               GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id           bigint               NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    channel           notification_channel NOT NULL DEFAULT 'in_app',
    title             text                 NOT NULL,
    body              text                 NOT NULL,
    related_entity    text,
    related_entity_id bigint,
    status            notification_status  NOT NULL DEFAULT 'pending',
    sent_at           timestamptz,
    read_at           timestamptz,
    created_at        timestamptz          NOT NULL DEFAULT now(),
    CONSTRAINT notifications_title_not_blank CHECK (btrim(title) <> ''),
    CONSTRAINT notifications_body_not_blank CHECK (btrim(body) <> ''),
    CONSTRAINT notifications_sent_has_time
        CHECK (status NOT IN ('sent', 'read') OR sent_at IS NOT NULL),
    CONSTRAINT notifications_read_has_time
        CHECK (status <> 'read' OR read_at IS NOT NULL)
);

CREATE INDEX notifications_user_created_idx ON notifications (user_id, created_at);
CREATE INDEX notifications_pending_idx ON notifications (status) WHERE status = 'pending';

-- FR-15: append-only audit trail.
CREATE TABLE audit_logs (
    id         bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    user_id    bigint      REFERENCES users (id) ON DELETE RESTRICT,
    action     text        NOT NULL,
    entity     text        NOT NULL,
    entity_id  bigint,
    metadata   jsonb       NOT NULL DEFAULT '{}'::jsonb,
    ip_address inet,
    user_agent text,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT audit_logs_action_not_blank CHECK (btrim(action) <> ''),
    CONSTRAINT audit_logs_entity_not_blank CHECK (btrim(entity) <> ''),
    CONSTRAINT audit_logs_metadata_is_object CHECK (jsonb_typeof(metadata) = 'object')
);

CREATE INDEX audit_logs_entity_idx ON audit_logs (entity, entity_id);
CREATE INDEX audit_logs_user_created_idx ON audit_logs (user_id, created_at);
CREATE INDEX audit_logs_created_idx ON audit_logs (created_at);
CREATE INDEX audit_logs_metadata_gin_idx ON audit_logs USING gin (metadata);

COMMENT ON TABLE audit_logs IS 'Append-only audit trail; UPDATE, DELETE and TRUNCATE are rejected by trigger. Never logs passwords or tokens.';

-- -----------------------------------------------------------------------------
-- Administration: security policy, SIS sync, backup metadata
-- -----------------------------------------------------------------------------

-- Single-row typed configuration backing the Administrator Console security page.
CREATE TABLE system_settings (
    id                     bigint      PRIMARY KEY DEFAULT 1,
    session_timeout_minutes smallint   NOT NULL DEFAULT 15,
    min_password_length    smallint    NOT NULL DEFAULT 10,
    max_failed_signins     smallint    NOT NULL DEFAULT 5,
    max_upload_mb          smallint    NOT NULL DEFAULT 2,
    password_hash_algorithm text       NOT NULL DEFAULT 'argon2id',
    https_enforced         boolean     NOT NULL DEFAULT true,
    allowed_upload_mimes   text[]      NOT NULL DEFAULT ARRAY[
        'application/pdf', 'image/jpeg', 'image/png',
        'image/webp', 'video/mp4', 'video/webm'
    ],
    sis_auto_sync_enabled  boolean     NOT NULL DEFAULT true,
    sis_sync_local_time    time        NOT NULL DEFAULT '03:00',
    updated_by             bigint      REFERENCES users (id) ON DELETE SET NULL,
    updated_at             timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT system_settings_singleton CHECK (id = 1),
    CONSTRAINT system_settings_session_timeout_range CHECK (session_timeout_minutes BETWEEN 5 AND 120),
    CONSTRAINT system_settings_min_password_length_range CHECK (min_password_length BETWEEN 8 AND 32),
    CONSTRAINT system_settings_max_failed_signins_range CHECK (max_failed_signins BETWEEN 3 AND 10),
    CONSTRAINT system_settings_max_upload_mb_range CHECK (max_upload_mb BETWEEN 1 AND 10),
    CONSTRAINT system_settings_password_algorithm_allowed
        CHECK (password_hash_algorithm IN ('argon2id', 'bcrypt')),
    CONSTRAINT system_settings_allowed_upload_mimes_not_empty
        CHECK (cardinality(allowed_upload_mimes) > 0)
);

CREATE INDEX system_settings_updated_by_idx ON system_settings (updated_by);

COMMENT ON TABLE system_settings IS 'Singleton (id = 1) security policy and SIS schedule; ranges mirror the Administrator Console inputs.';

-- Admin console SIS Sync page: one row per manual or scheduled sync run.
CREATE TABLE sis_sync_runs (
    id               bigint          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    mode             sis_sync_mode   NOT NULL DEFAULT 'scheduled',
    status           sis_sync_status NOT NULL DEFAULT 'running',
    started_at       timestamptz     NOT NULL DEFAULT now(),
    finished_at      timestamptz,
    triggered_by     bigint          REFERENCES users (id) ON DELETE SET NULL,
    records_updated  integer         NOT NULL DEFAULT 0,
    students_created integer         NOT NULL DEFAULT 0,
    errors_count     integer         NOT NULL DEFAULT 0,
    error_message    text,
    CONSTRAINT sis_sync_runs_counts_non_negative
        CHECK (records_updated >= 0 AND students_created >= 0 AND errors_count >= 0),
    CONSTRAINT sis_sync_runs_finish_consistency
        CHECK ((status = 'running' AND finished_at IS NULL)
               OR (status <> 'running' AND finished_at IS NOT NULL)),
    CONSTRAINT sis_sync_runs_finish_after_start
        CHECK (finished_at IS NULL OR finished_at >= started_at),
    CONSTRAINT sis_sync_runs_succeeded_has_no_errors
        CHECK (status <> 'succeeded' OR errors_count = 0),
    CONSTRAINT sis_sync_runs_completed_with_errors_consistent
        CHECK (status <> 'completed_with_errors' OR errors_count > 0),
    CONSTRAINT sis_sync_runs_failed_has_message
        CHECK (status <> 'failed' OR (error_message IS NOT NULL AND btrim(error_message) <> ''))
);

CREATE INDEX sis_sync_runs_started_at_idx ON sis_sync_runs (started_at);
CREATE INDEX sis_sync_runs_triggered_by_idx ON sis_sync_runs (triggered_by);

COMMENT ON TABLE sis_sync_runs IS 'SIS synchronisation run history; last sync is the newest started_at row.';

CREATE TABLE sis_sync_errors (
    id            bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id        bigint      NOT NULL REFERENCES sis_sync_runs (id) ON DELETE CASCADE,
    university_id text,
    error_code    text,
    message       text        NOT NULL,
    resolved      boolean     NOT NULL DEFAULT false,
    resolved_at   timestamptz,
    resolved_by   bigint      REFERENCES users (id) ON DELETE SET NULL,
    created_at    timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT sis_sync_errors_message_not_blank CHECK (btrim(message) <> ''),
    CONSTRAINT sis_sync_errors_resolution_consistency
        CHECK (resolved = (resolved_at IS NOT NULL))
);

CREATE INDEX sis_sync_errors_run_created_idx ON sis_sync_errors (run_id, created_at);
CREATE INDEX sis_sync_errors_resolved_by_idx ON sis_sync_errors (resolved_by);

-- Admin console Backups page: metadata for each dump; restoring is audited in audit_logs.
CREATE TABLE backup_runs (
    id            bigint        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    backup_type   backup_type   NOT NULL DEFAULT 'automatic',
    status        backup_status NOT NULL DEFAULT 'running',
    started_at    timestamptz   NOT NULL DEFAULT now(),
    finished_at   timestamptz,
    file_path     text,
    size_bytes    bigint,
    checksum      text,
    triggered_by  bigint        REFERENCES users (id) ON DELETE SET NULL,
    error_message text,
    created_at    timestamptz   NOT NULL DEFAULT now(),
    CONSTRAINT backup_runs_size_non_negative CHECK (size_bytes IS NULL OR size_bytes >= 0),
    CONSTRAINT backup_runs_finish_consistency
        CHECK ((status = 'running' AND finished_at IS NULL)
               OR (status <> 'running' AND finished_at IS NOT NULL)),
    CONSTRAINT backup_runs_finish_after_start
        CHECK (finished_at IS NULL OR finished_at >= started_at),
    CONSTRAINT backup_runs_succeeded_has_file
        CHECK (status <> 'succeeded'
               OR (file_path IS NOT NULL AND btrim(file_path) <> '' AND size_bytes IS NOT NULL)),
    CONSTRAINT backup_runs_failed_has_message
        CHECK (status <> 'failed' OR (error_message IS NOT NULL AND btrim(error_message) <> '')),
    CONSTRAINT backup_runs_file_path_not_blank
        CHECK (file_path IS NULL OR btrim(file_path) <> '')
);

CREATE INDEX backup_runs_started_at_idx ON backup_runs (started_at);
CREATE INDEX backup_runs_triggered_by_idx ON backup_runs (triggered_by);

COMMENT ON TABLE backup_runs IS 'Daily automatic and manual backup metadata (file, size, checksum, outcome).';

-- -----------------------------------------------------------------------------
-- Business-rule helpers (FR-03, FR-09)
-- -----------------------------------------------------------------------------

CREATE FUNCTION fn_student_has_outstanding_fees(p_student_id bigint) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1
          FROM fee_fines f
         WHERE f.student_id = p_student_id
           AND f.status IN ('unpaid', 'partially_paid')
    );
$$;

COMMENT ON FUNCTION fn_student_has_outstanding_fees(bigint) IS
    'True when the student has any unpaid or partially paid fee/fine; blocks approval and clearance.';

CREATE FUNCTION fn_student_has_unresolved_damage(p_student_id bigint) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1
          FROM issued_items ii
          JOIN allocations a ON a.id = ii.allocation_id
         WHERE a.student_id = p_student_id
           AND a.status = 'active'
           AND ii.status IN ('damaged', 'lost')
    );
$$;

CREATE FUNCTION fn_student_is_eligible(p_student_id bigint) RETURNS boolean
LANGUAGE sql STABLE AS $$
    SELECT EXISTS (
        SELECT 1
          FROM students s
         WHERE s.user_id = p_student_id
           AND s.status = 'active'
           AND NOT s.is_blacklisted
    )
    AND NOT fn_student_has_outstanding_fees(p_student_id);
$$;

COMMENT ON FUNCTION fn_student_is_eligible(bigint) IS
    'FR-03 eligibility: active enrolment, not blacklisted, and no unpaid or partially paid fees.';

-- -----------------------------------------------------------------------------
-- Triggers: allocation guard, approval guard, append-only audit and certificates
-- -----------------------------------------------------------------------------

-- Gender segregation, room capacity, allocatable bed/room state and active
-- enrolment are enforced in the database so a buggy service layer cannot create
-- an invalid active allocation.
CREATE FUNCTION fn_validate_allocation() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_block_gender        gender_type;
    v_bed_status          bed_status;
    v_room_status         room_status;
    v_room_id             bigint;
    v_room_capacity       smallint;
    v_student_gender      gender_type;
    v_student_status      student_status;
    v_student_blacklisted boolean;
    v_active_count        integer;
BEGIN
    IF TG_OP = 'UPDATE'
       AND OLD.status IN ('completed', 'cancelled')
       AND NEW.status = 'active' THEN
        RAISE EXCEPTION 'Allocation % is % and cannot be reactivated', NEW.id, OLD.status
            USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.status <> 'active' THEN
        RETURN NEW;
    END IF;

    -- Lock the room (capacity counter) and share-lock the bed (location),
    -- block gender and student gender so concurrent policy changes, bed moves
    -- and allocations serialise.
    SELECT b.gender_type, bd.status, r.status, r.id, r.capacity,
           s.gender, s.status, s.is_blacklisted
      INTO v_block_gender, v_bed_status, v_room_status, v_room_id, v_room_capacity,
           v_student_gender, v_student_status, v_student_blacklisted
      FROM beds bd
      JOIN rooms r    ON r.id = bd.room_id
      JOIN blocks b   ON b.id = r.block_id
      JOIN students s ON s.user_id = NEW.student_id
     WHERE bd.id = NEW.bed_id
       FOR UPDATE OF r
       FOR SHARE OF bd, b, s;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Bed % or student % does not exist', NEW.bed_id, NEW.student_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    IF v_student_status <> 'active' OR v_student_blacklisted THEN
        RAISE EXCEPTION 'Student % is not active/eligible for allocation', NEW.student_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_block_gender <> v_student_gender THEN
        RAISE EXCEPTION 'Bed % belongs to a % block but student % is %',
            NEW.bed_id, v_block_gender, NEW.student_id, v_student_gender
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_bed_status IN ('maintenance', 'retired') THEN
        RAISE EXCEPTION 'Bed % is not allocatable (status %)', NEW.bed_id, v_bed_status
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_room_status IN ('maintenance', 'out_of_service') THEN
        RAISE EXCEPTION 'Room of bed % is not allocatable (status %)', NEW.bed_id, v_room_status
            USING ERRCODE = 'check_violation';
    END IF;

    SELECT count(*) INTO v_active_count
      FROM allocations a
      JOIN beds bd ON bd.id = a.bed_id
     WHERE bd.room_id = v_room_id
       AND a.status = 'active'
       AND (TG_OP = 'INSERT' OR a.id <> NEW.id);

    IF v_active_count >= v_room_capacity THEN
        RAISE EXCEPTION 'Room % is already at capacity (% beds)', v_room_id, v_room_capacity
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_allocations_validate
    BEFORE INSERT OR UPDATE ON allocations
    FOR EACH ROW EXECUTE FUNCTION fn_validate_allocation();

-- Reject housing-policy changes that would strand an active allocation in a
-- block whose gender designation no longer matches the assigned student.
CREATE FUNCTION fn_guard_block_gender_change() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.gender_type IS DISTINCT FROM OLD.gender_type THEN
        -- Lock the block row before scanning so a concurrent room/bed move
        -- (which share-locks the destination block) has either committed and
        -- is visible here, or waits and sees the new designation.
        PERFORM 1 FROM blocks b WHERE b.id = OLD.id FOR UPDATE;

        IF EXISTS (
            SELECT 1
              FROM allocations a
              JOIN beds bd     ON bd.id = a.bed_id
              JOIN rooms r     ON r.id = bd.room_id
              JOIN students s  ON s.user_id = a.student_id
             WHERE r.block_id = OLD.id
               AND a.status = 'active'
               AND s.gender <> NEW.gender_type
        ) THEN
            RAISE EXCEPTION 'Block % has active allocations incompatible with gender %',
                OLD.id, NEW.gender_type
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_blocks_guard_gender
    BEFORE UPDATE OF gender_type ON blocks
    FOR EACH ROW EXECUTE FUNCTION fn_guard_block_gender_change();

CREATE FUNCTION fn_guard_student_gender_change() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.gender IS DISTINCT FROM OLD.gender THEN
        -- Lock the student row before scanning so allocation validation (which
        -- share-locks the student) has either committed and is visible here,
        -- or waits and sees the new gender.
        PERFORM 1 FROM students s WHERE s.user_id = OLD.user_id FOR UPDATE;

        IF EXISTS (
            SELECT 1
              FROM allocations a
              JOIN beds bd     ON bd.id = a.bed_id
              JOIN rooms r     ON r.id = bd.room_id
              JOIN blocks b    ON b.id = r.block_id
             WHERE a.student_id = OLD.user_id
               AND a.status = 'active'
               AND b.gender_type <> NEW.gender
        ) THEN
            RAISE EXCEPTION 'Student % has an active allocation in a block of gender %',
                OLD.user_id, NEW.gender
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_students_guard_gender
    BEFORE UPDATE OF gender ON students
    FOR EACH ROW EXECUTE FUNCTION fn_guard_student_gender_change();

CREATE FUNCTION fn_guard_room_policy_change() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_active_count integer;
    v_conflict     integer;
    v_block_gender gender_type;
BEGIN
    IF NEW.capacity IS NOT DISTINCT FROM OLD.capacity
       AND NEW.block_id IS NOT DISTINCT FROM OLD.block_id THEN
        RETURN NEW;
    END IF;

    -- Lock the room first so allocation validation (which locks the room FOR
    -- UPDATE) and bed moves (which share-lock the destination room) serialise
    -- with the capacity and block policy check below.
    PERFORM 1 FROM rooms r WHERE r.id = OLD.id FOR UPDATE;

    SELECT count(*) INTO v_active_count
      FROM allocations a
      JOIN beds bd ON bd.id = a.bed_id
     WHERE bd.room_id = OLD.id
       AND a.status = 'active';

    IF v_active_count > NEW.capacity THEN
        RAISE EXCEPTION 'Room % has % active allocations; capacity cannot be %',
            OLD.id, v_active_count, NEW.capacity
            USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.block_id IS DISTINCT FROM OLD.block_id THEN
        -- Share-lock the target block for the remainder of the transaction so
        -- a concurrent block gender change cannot invalidate this move.
        SELECT b.gender_type INTO v_block_gender
          FROM blocks b
         WHERE b.id = NEW.block_id
           FOR SHARE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Block % does not exist', NEW.block_id
                USING ERRCODE = 'foreign_key_violation';
        END IF;

        SELECT count(*) INTO v_conflict
          FROM allocations a
          JOIN beds bd    ON bd.id = a.bed_id
          JOIN students s ON s.user_id = a.student_id
         WHERE bd.room_id = OLD.id
           AND a.status = 'active'
           AND s.gender <> v_block_gender;

        IF v_conflict > 0 THEN
            RAISE EXCEPTION 'Room % has active allocations incompatible with block gender %',
                OLD.id, v_block_gender
                USING ERRCODE = 'check_violation';
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_rooms_guard_policy
    BEFORE UPDATE OF capacity, block_id ON rooms
    FOR EACH ROW EXECUTE FUNCTION fn_guard_room_policy_change();

-- Moving a bed to another room must not strand an active resident in a block
-- whose gender designation does not match the student (nor lose a concurrent
-- allocation or room move).
CREATE FUNCTION fn_guard_bed_room_change() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_block_gender       gender_type;
    v_conflict           integer;
    v_room_capacity      smallint;
    v_destination_active integer;
BEGIN
    IF NEW.room_id IS NOT DISTINCT FROM OLD.room_id THEN
        RETURN NEW;
    END IF;

    -- Lock the destination room FOR UPDATE (it is the capacity counter) and
    -- share-lock its block, then lock the bed row itself, so room moves, block
    -- re-designation and allocation validation serialise with this move before
    -- the destination capacity and gender are inspected.
    SELECT r.capacity, b.gender_type
      INTO v_room_capacity, v_block_gender
      FROM rooms r
      JOIN blocks b ON b.id = r.block_id
     WHERE r.id = NEW.room_id
       FOR UPDATE OF r
       FOR SHARE OF b;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Room % does not exist', NEW.room_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    PERFORM 1 FROM beds bd WHERE bd.id = OLD.id FOR UPDATE;

    SELECT count(*) INTO v_destination_active
      FROM allocations a
      JOIN beds bd ON bd.id = a.bed_id
     WHERE a.status = 'active'
       AND (bd.room_id = NEW.room_id OR bd.id = OLD.id);

    IF v_destination_active > v_room_capacity THEN
        RAISE EXCEPTION 'Room % would hold % active allocations after move; capacity is %',
            NEW.room_id, v_destination_active, v_room_capacity
            USING ERRCODE = 'check_violation';
    END IF;

    SELECT count(*) INTO v_conflict
      FROM allocations a
      JOIN students s ON s.user_id = a.student_id
     WHERE a.bed_id = OLD.id
       AND a.status = 'active'
       AND s.gender <> v_block_gender;

    IF v_conflict > 0 THEN
        RAISE EXCEPTION 'Bed % has an active allocation incompatible with destination block gender %',
            OLD.id, v_block_gender
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_beds_guard_room_change
    BEFORE UPDATE OF room_id ON beds
    FOR EACH ROW EXECUTE FUNCTION fn_guard_bed_room_change();

-- Unpaid/partially paid fees and ineligibility block approval at the DB boundary.
-- Changing the student on a decided application also requires a fresh decision;
-- an undecided move clears the previous student's decision metadata.
CREATE FUNCTION fn_validate_application_approval() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_fresh_decision boolean;
BEGIN
    IF TG_OP = 'UPDATE'
       AND NEW.student_id IS DISTINCT FROM OLD.student_id THEN
        v_fresh_decision := NEW.decision_at IS NOT NULL
                            AND NEW.decision_at IS DISTINCT FROM OLD.decision_at;

        IF NEW.status IN ('approved', 'rejected', 'waitlisted')
           AND NOT v_fresh_decision THEN
            RAISE EXCEPTION 'Application % cannot move to student % without a fresh decision',
                NEW.id, NEW.student_id
                USING ERRCODE = 'check_violation';
        END IF;

        IF NOT v_fresh_decision THEN
            NEW.decision_by := NULL;
            NEW.decision_at := NULL;
            NEW.decision_notes := NULL;
        END IF;
    END IF;

    IF NEW.status = 'approved' AND NOT fn_student_is_eligible(NEW.student_id) THEN
        RAISE EXCEPTION 'Student % is not eligible for approval (inactive, blacklisted, or outstanding fees)',
            NEW.student_id
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_applications_validate_approval
    BEFORE INSERT OR UPDATE OF status, student_id ON applications
    FOR EACH ROW EXECUTE FUNCTION fn_validate_application_approval();

-- Issuance is the clearance decision: the withdrawal must be approved and
-- unblocked, fees settled, no damaged/lost items outstanding, and the latest
-- recorded inspection must be passing or resolved. Revoked rows stay as
-- history; the partial unique index allows a replacement certificate.
CREATE FUNCTION fn_validate_certificate_issuance() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_status               withdrawal_status;
    v_blocked              boolean;
    v_allocation_id        bigint;
    v_locked_allocation_id bigint;
    v_student_id           bigint;
BEGIN
    -- Lock both the allocation and the withdrawal so the certified subject
    -- cannot change between validation and commit. Acquire the allocation
    -- lock first and the withdrawal lock second, matching
    -- fn_guard_allocation_subject, so the two paths always use one lock order.
    SELECT a.id, a.student_id
      INTO v_locked_allocation_id, v_student_id
      FROM allocations a
     WHERE a.id = (SELECT w.allocation_id
                     FROM withdrawal_requests w
                    WHERE w.id = NEW.withdrawal_id)
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Withdrawal % does not exist', NEW.withdrawal_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    SELECT w.status, w.clearance_blocked, w.allocation_id
      INTO v_status, v_blocked, v_allocation_id
      FROM withdrawal_requests w
     WHERE w.id = NEW.withdrawal_id
       FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Withdrawal % does not exist', NEW.withdrawal_id
            USING ERRCODE = 'foreign_key_violation';
    END IF;

    IF v_allocation_id IS DISTINCT FROM v_locked_allocation_id THEN
        RAISE EXCEPTION 'Withdrawal % changed allocation concurrently; retry certificate issuance',
            NEW.withdrawal_id
            USING ERRCODE = 'serialization_failure';
    END IF;

    IF v_status NOT IN ('approved', 'certificate_issued', 'closed') THEN
        RAISE EXCEPTION 'Certificate requires an approved withdrawal (status %)', v_status
            USING ERRCODE = 'check_violation';
    END IF;

    IF v_blocked THEN
        RAISE EXCEPTION 'Withdrawal % is clearance-blocked', NEW.withdrawal_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF fn_student_has_outstanding_fees(v_student_id) THEN
        RAISE EXCEPTION 'Student % has outstanding fees; clearance cannot be certified',
            v_student_id
            USING ERRCODE = 'check_violation';
    END IF;

    IF EXISTS (
        SELECT 1
          FROM issued_items ii
         WHERE ii.allocation_id = v_allocation_id
           AND ii.status IN ('damaged', 'lost')
    ) THEN
        RAISE EXCEPTION 'Allocation % has unresolved damaged or lost items', v_allocation_id
            USING ERRCODE = 'check_violation';
    END IF;

    -- Only the latest recorded inspection counts: a later failure or unresolved
    -- issues_found supersedes an older pass.
    IF NOT EXISTS (
        SELECT 1
          FROM (
                SELECT i.result, i.damages_resolved
                  FROM inspections i
                 WHERE i.withdrawal_id = NEW.withdrawal_id
                   AND i.result IS NOT NULL
                 ORDER BY i.inspected_at DESC, i.id DESC
                 LIMIT 1
               ) latest
         WHERE latest.result = 'pass'
            OR (latest.result = 'issues_found' AND latest.damages_resolved)
    ) THEN
        RAISE EXCEPTION 'Withdrawal % latest inspection is not passing or resolved', NEW.withdrawal_id
            USING ERRCODE = 'check_violation';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_clearance_certificates_validate_issuance
    BEFORE INSERT ON clearance_certificates
    FOR EACH ROW EXECUTE FUNCTION fn_validate_certificate_issuance();

-- Certificates are immutable once issued; revocation is the only allowed update.
CREATE FUNCTION fn_guard_certificate_update() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.revoked_at IS NOT NULL THEN
        RAISE EXCEPTION 'Certificate % is already revoked and immutable', OLD.reference_no
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF NEW.id            IS DISTINCT FROM OLD.id
       OR NEW.reference_no  IS DISTINCT FROM OLD.reference_no
       OR NEW.withdrawal_id IS DISTINCT FROM OLD.withdrawal_id
       OR NEW.issued_at     IS DISTINCT FROM OLD.issued_at
       OR NEW.qr_payload    IS DISTINCT FROM OLD.qr_payload
       OR NEW.content_hash  IS DISTINCT FROM OLD.content_hash
       OR NEW.pdf_path      IS DISTINCT FROM OLD.pdf_path
       OR NEW.signature_path IS DISTINCT FROM OLD.signature_path
       OR NEW.approved_by   IS DISTINCT FROM OLD.approved_by
       OR NEW.created_at    IS DISTINCT FROM OLD.created_at THEN
        RAISE EXCEPTION 'Certificate % fields are immutable; only revocation is allowed',
            OLD.reference_no USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN NEW;
END;
$$;

CREATE FUNCTION fn_forbid_certificate_delete() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Certificate % cannot be deleted; revoke it instead', OLD.reference_no
        USING ERRCODE = 'insufficient_privilege';
END;
$$;

CREATE FUNCTION fn_forbid_certificate_truncate() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'clearance_certificates cannot be truncated; revoke instead'
        USING ERRCODE = 'insufficient_privilege';
END;
$$;

CREATE TRIGGER trg_clearance_certificates_guard
    BEFORE UPDATE ON clearance_certificates
    FOR EACH ROW EXECUTE FUNCTION fn_guard_certificate_update();

CREATE TRIGGER trg_clearance_certificates_no_delete
    BEFORE DELETE ON clearance_certificates
    FOR EACH ROW EXECUTE FUNCTION fn_forbid_certificate_delete();

CREATE TRIGGER trg_clearance_certificates_no_truncate
    BEFORE TRUNCATE ON clearance_certificates
    FOR EACH STATEMENT EXECUTE FUNCTION fn_forbid_certificate_truncate();

-- The issued subject is fixed: once a withdrawal is approved (even if its
-- status later changes) or has a certificate, it cannot be repointed to
-- another allocation. Approval metadata is sticky so an approved withdrawal
-- cannot erase the evidence binding it to its allocation. The allocation cannot
-- change student or bed once a certificate exists.
CREATE FUNCTION fn_guard_withdrawal_subject() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- Approval metadata is preserved once recorded; clearing a recorded field
    -- would erase the approved-allocation binding before the closure check
    -- below runs. Check each field independently so a draft with only one
    -- approval field populated can still update the non-null field.
    IF (OLD.approved_by IS NOT NULL AND NEW.approved_by IS NULL)
       OR (OLD.approved_at IS NOT NULL AND NEW.approved_at IS NULL) THEN
        RAISE EXCEPTION 'Withdrawal % has approval metadata that cannot be cleared',
            OLD.id USING ERRCODE = 'check_violation';
    END IF;

    IF NEW.allocation_id IS DISTINCT FROM OLD.allocation_id
       AND (OLD.status IN ('approved', 'certificate_issued', 'closed')
            OR OLD.approved_by IS NOT NULL
            OR OLD.approved_at IS NOT NULL
            OR EXISTS (
                SELECT 1 FROM clearance_certificates c
                 WHERE c.withdrawal_id = OLD.id
            )) THEN
        RAISE EXCEPTION 'Withdrawal % is approved or has an issued certificate; its allocation cannot change',
            OLD.id USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_withdrawal_requests_guard_subject
    BEFORE UPDATE OF allocation_id, approved_by, approved_at ON withdrawal_requests
    FOR EACH ROW EXECUTE FUNCTION fn_guard_withdrawal_subject();

-- An approved or certified withdrawal binds both its allocation and that
-- allocation's resident/bed: the withdrawal cannot be repointed, and the
-- allocation cannot be switched to another resident or bed.
CREATE FUNCTION fn_guard_allocation_subject() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_withdrawal_id     bigint;
    v_withdrawal_status withdrawal_status;
    v_approved_by       bigint;
    v_approved_at       timestamptz;
BEGIN
    IF NEW.student_id IS DISTINCT FROM OLD.student_id
       OR NEW.bed_id IS DISTINCT FROM OLD.bed_id THEN
        -- Serialise with certificate issuance, withdrawal closure and the
        -- withdrawal subject guard using one lock order: allocation first,
        -- withdrawal second. The withdrawal lock makes the checks below run
        -- after any in-flight approval, issuance or closure commits/rolls back.
        PERFORM 1 FROM allocations a WHERE a.id = OLD.id FOR UPDATE;

        SELECT w.id, w.status, w.approved_by, w.approved_at
          INTO v_withdrawal_id, v_withdrawal_status, v_approved_by, v_approved_at
          FROM withdrawal_requests w
         WHERE w.allocation_id = OLD.id
           FOR UPDATE;

        IF v_withdrawal_id IS NOT NULL
           AND (v_withdrawal_status IN ('approved', 'certificate_issued', 'closed')
                OR v_approved_by IS NOT NULL
                OR v_approved_at IS NOT NULL
                OR EXISTS (
                    SELECT 1
                      FROM clearance_certificates c
                     WHERE c.withdrawal_id = v_withdrawal_id
                )) THEN
            RAISE EXCEPTION 'Allocation % has an approved or certified withdrawal; its student or bed cannot change',
                OLD.id USING ERRCODE = 'insufficient_privilege';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_allocations_guard_subject
    BEFORE UPDATE OF student_id, bed_id ON allocations
    FOR EACH ROW EXECUTE FUNCTION fn_guard_allocation_subject();

-- Derive the clearance flag from fee and damage records whenever a withdrawal
-- enters an approved state, so a stale false flag cannot bypass the check.
CREATE FUNCTION fn_derive_withdrawal_clearance() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    v_student_id bigint;
    v_blocked    boolean;
BEGIN
    IF NEW.status NOT IN ('approved', 'certificate_issued', 'closed') THEN
        RETURN NEW;
    END IF;

    SELECT a.student_id INTO v_student_id
      FROM allocations a
     WHERE a.id = NEW.allocation_id;

    v_blocked := fn_student_has_outstanding_fees(v_student_id)
                 OR EXISTS (
                        SELECT 1
                          FROM issued_items ii
                         WHERE ii.allocation_id = NEW.allocation_id
                           AND ii.status IN ('damaged', 'lost')
                    );

    IF v_blocked THEN
        NEW.clearance_blocked := true;
        NEW.blocked_reason := COALESCE(
            NEW.blocked_reason,
            'Outstanding fees or unresolved damaged/lost items');
    ELSE
        NEW.clearance_blocked := false;
        NEW.blocked_reason := NULL;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_withdrawal_requests_derive_clearance
    BEFORE INSERT OR UPDATE OF status ON withdrawal_requests
    FOR EACH ROW EXECUTE FUNCTION fn_derive_withdrawal_clearance();

-- Acquire the allocation lock before the withdrawal row is updated so closure
-- follows the allocation-first order used by certificate issuance and the
-- subject guards. Locking inside the AFTER release trigger would hold the
-- withdrawal row while waiting for the allocation and could deadlock with a
-- concurrent certificate insert.
CREATE FUNCTION fn_lock_withdrawal_allocation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status <> 'closed' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.status = 'closed' THEN
        RETURN NEW;
    END IF;
    PERFORM 1 FROM allocations a WHERE a.id = NEW.allocation_id FOR UPDATE;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_withdrawal_requests_lock_allocation
    BEFORE INSERT OR UPDATE OF status ON withdrawal_requests
    FOR EACH ROW EXECUTE FUNCTION fn_lock_withdrawal_allocation();

-- Closing a withdrawal completes the same allocation, releasing the bed so
-- occupancy views and the next resident's booking are correct. A withdrawal
-- inserted directly in closed status completes its allocation as well.
CREATE FUNCTION fn_release_allocation_on_close() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.status = 'closed' THEN
        IF TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'closed' THEN
            UPDATE allocations
               SET status = 'completed',
                   end_date = GREATEST(COALESCE(NEW.leave_date, CURRENT_DATE), start_date)
             WHERE id = NEW.allocation_id
               AND status = 'active';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER trg_withdrawal_requests_release_allocation
    AFTER INSERT OR UPDATE OF status ON withdrawal_requests
    FOR EACH ROW EXECUTE FUNCTION fn_release_allocation_on_close();

CREATE FUNCTION fn_audit_logs_append_only() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'audit_logs is append-only: % is not permitted', TG_OP
        USING ERRCODE = 'insufficient_privilege';
END;
$$;

CREATE TRIGGER trg_audit_logs_append_only_rows
    BEFORE UPDATE OR DELETE ON audit_logs
    FOR EACH ROW EXECUTE FUNCTION fn_audit_logs_append_only();

CREATE TRIGGER trg_audit_logs_append_only_truncate
    BEFORE TRUNCATE ON audit_logs
    FOR EACH STATEMENT EXECUTE FUNCTION fn_audit_logs_append_only();

-- -----------------------------------------------------------------------------
-- updated_at triggers
-- -----------------------------------------------------------------------------

DO $$
DECLARE
    t text;
BEGIN
    FOREACH t IN ARRAY ARRAY[
        'users', 'students', 'block_assignments', 'blocks', 'rooms', 'beds',
        'applications', 'allocations', 'issued_items', 'withdrawal_requests',
        'inspections', 'complaints', 'maintenance_tickets', 'fee_fines',
        'notices', 'system_settings'
    ]
    LOOP
        EXECUTE format(
            'CREATE TRIGGER trg_%1$s_updated_at BEFORE UPDATE ON %1$I
             FOR EACH ROW EXECUTE FUNCTION fn_set_updated_at()', t);
    END LOOP;
END;
$$;

-- -----------------------------------------------------------------------------
-- Initial configuration row
-- -----------------------------------------------------------------------------

INSERT INTO system_settings (id) VALUES (1);

-- -----------------------------------------------------------------------------
-- Reporting views (FR-14)
-- -----------------------------------------------------------------------------

CREATE VIEW v_bed_occupancy AS
SELECT bl.id        AS block_id,
       bl.name      AS block_name,
       r.id         AS room_id,
       r.number     AS room_number,
       r.floor,
       bd.id        AS bed_id,
       bd.label     AS bed_label,
       bd.status    AS bed_status,
       a.id         AS allocation_id,
       s.user_id    AS student_id,
       u.full_name  AS student_name,
       a.start_date,
       a.end_date
  FROM blocks bl
  JOIN rooms r  ON r.block_id = bl.id
  JOIN beds bd  ON bd.room_id = r.id
  LEFT JOIN allocations a ON a.bed_id = bd.id AND a.status = 'active'
  LEFT JOIN students s    ON s.user_id = a.student_id
  LEFT JOIN users u       ON u.id = s.user_id;

CREATE VIEW v_room_occupancy AS
SELECT r.id                              AS room_id,
       bl.name                           AS block_name,
       r.number                          AS room_number,
       r.floor,
       r.capacity,
       count(a.id)                       AS occupied_beds,
       -- Available beds are actual vacant, usable physical beds within the
       -- room's capacity; capacity alone is not supply, and beds in
       -- maintenance/retired or rooms under maintenance/out of service do not count.
       LEAST(
           count(bd.id) FILTER (
               WHERE a.id IS NULL
                 AND bd.status IN ('available', 'occupied')
                 AND r.status IN ('available', 'occupied')
           ),
           GREATEST(r.capacity - count(a.id), 0)
       )                                 AS available_beds
  FROM rooms r
  JOIN blocks bl ON bl.id = r.block_id
  LEFT JOIN beds bd ON bd.room_id = r.id
  LEFT JOIN allocations a ON a.bed_id = bd.id AND a.status = 'active'
 GROUP BY r.id, bl.name, r.number, r.floor, r.capacity, r.status;

CREATE VIEW v_withdrawal_overview AS
SELECT w.id,
       w.status,
       w.leave_date,
       w.clearance_blocked,
       w.blocked_reason,
       a.student_id,
       u.full_name  AS student_name,
       bl.name      AS block_name,
       r.number     AS room_number,
       bd.label     AS bed_label
  FROM withdrawal_requests w
  JOIN allocations a ON a.id = w.allocation_id
  JOIN students s    ON s.user_id = a.student_id
  JOIN users u       ON u.id = s.user_id
  JOIN beds bd       ON bd.id = a.bed_id
  JOIN rooms r       ON r.id = bd.room_id
  JOIN blocks bl     ON bl.id = r.block_id;

CREATE VIEW v_student_outstanding_fees AS
SELECT f.student_id,
       count(*)::integer AS open_fee_count,
       sum(f.amount - f.amount_paid) AS outstanding_amount
  FROM fee_fines f
 WHERE f.status IN ('unpaid', 'partially_paid')
 GROUP BY f.student_id;

COMMIT;
