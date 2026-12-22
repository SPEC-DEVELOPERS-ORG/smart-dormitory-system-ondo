import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs';

const sql = fs.readFileSync('C:/Users/abene/ondo-database/ondo_dormitory_postgres.sql', 'utf8');
const db = new PGlite();
await db.exec(sql);

const results = [];
const q = async (text, params) => db.query(text, params);

async function expectOk(name, text, params) {
  try {
    const r = await q(text, params);
    results.push({ name, ok: true, got: r.rows });
    return r;
  } catch (e) {
    results.push({ name, ok: false, error: e.message });
    return null;
  }
}
async function expectFail(name, text, params, code) {
  try {
    const r = await q(text, params);
    results.push({ name, ok: false, error: 'unexpected success', rows: r.rows });
  } catch (e) {
    const got = e.code;
    results.push({ name, ok: got === code, code: got, expectedCode: code, message: e.message });
  }
}

// Seed actors
const mkUser = async (uid, name, role, email) =>
  (await q(
    `INSERT INTO users (university_id, full_name, role, email, password_hash)
     VALUES ($1,$2,$3,$4,'$argon2id$test') RETURNING id`,
    [uid, name, role, email]
  )).rows[0].id;

const admin = await mkUser('ADM-001', 'Amina Admin', 'system_admin', 'admin@ondo.edu.ng');
const proctor = await mkUser('STF-001', 'Peter Proctor', 'proctor', 'proctor@ondo.edu.ng');
const s1 = await mkUser('CSC/2023/001', 'Musa Male', 'student', 'musa@student.ondo.edu.ng');
const s2 = await mkUser('CSC/2023/002', 'Ngozi Female', 'student', 'ngozi@student.ondo.edu.ng');
const s3 = await mkUser('CSC/2023/003', 'Tunde Male', 'student', 'tunde@student.ondo.edu.ng');

await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Computer Science',2,'male')`, [s1]);
await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Computer Science',2,'female')`, [s2]);
await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Electrical Engineering',3,'male')`, [s3]);

// Case-insensitive email uniqueness
await expectFail('duplicate email differing by case rejected',
  `INSERT INTO users (university_id, full_name, role, email, password_hash)
   VALUES ('CSC/2023/099','Duplicate Email','student','MUSA@student.ondo.edu.ng','x')`, [], '23505');
await expectFail('duplicate university_id rejected',
  `INSERT INTO users (university_id, full_name, role, email, password_hash)
   VALUES ('CSC/2023/001','Duplicate ID','student','new@student.ondo.edu.ng','x')`, [], '23505');

// Hierarchy
const maleBlock = (await q(`INSERT INTO blocks (name, gender_type, floors) VALUES ('Unity Hall','male',4) RETURNING id`)).rows[0].id;
const femaleBlock = (await q(`INSERT INTO blocks (name, gender_type, floors) VALUES ('Harmony Hall','female',4) RETURNING id`)).rows[0].id;
await expectFail('duplicate block name rejected',
  `INSERT INTO blocks (name, gender_type, floors) VALUES ('Unity Hall','male',4)`, [], '23505');
const r1 = (await q(`INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,1,'A101',2) RETURNING id`, [maleBlock])).rows[0].id;
const r2 = (await q(`INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,1,'B101',2) RETURNING id`, [femaleBlock])).rows[0].id;
await expectFail('duplicate room number in block rejected',
  `INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,1,'A101',2)`, [maleBlock], '23505');
const bed1 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed 1') RETURNING id`, [r1])).rows[0].id;
const bed2 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed 2') RETURNING id`, [r1])).rows[0].id;
const fbed1 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed 1') RETURNING id`, [r2])).rows[0].id;

// Block assignments (active uniqueness via partial index)
await expectOk('proctor assigned to male block', `INSERT INTO block_assignments (user_id, block_id) VALUES ($1,$2)`, [proctor, maleBlock]);
await expectFail('duplicate active proctor assignment rejected',
  `INSERT INTO block_assignments (user_id, block_id) VALUES ($1,$2)`, [proctor, maleBlock], '23505');
await expectOk('ended assignment closed',
  `UPDATE block_assignments SET ended_at = assigned_at + interval '1 day' WHERE user_id=$1 AND block_id=$2`, [proctor, maleBlock]);
await expectOk('new active assignment allowed after prior ended',
  `INSERT INTO block_assignments (user_id, block_id) VALUES ($1,$2)`, [proctor, maleBlock]);

// Allocation rules
await expectFail('female student cannot be allocated a male-block bed',
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3)`, [s2, bed1, admin], '23514');
const alloc1 = (await q(`INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`, [s1, bed1, admin])).rows[0].id;
await expectFail('bed cannot be double-booked',
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3)`, [s3, bed1, admin], '23505');
await expectFail('student cannot hold two active allocations',
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3)`, [s1, bed2, admin], '23505');
await expectOk('bed placed in maintenance', `UPDATE beds SET status='maintenance' WHERE id=$1`, [bed2]);
await expectFail('maintenance bed not allocatable',
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3)`, [s3, bed2, admin], '23514');
const alloc2 = (await q(`INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`, [s2, fbed1, admin])).rows[0].id;

// Applications
const app1 = (await q(
  `INSERT INTO applications (student_id, academic_year, application_type, requested_room_id)
   VALUES ($1,'2025/2026','new',$2) RETURNING id`, [s1, r1])).rows[0].id;
await expectFail('one open new application per student/year',
  `INSERT INTO applications (student_id, academic_year, application_type) VALUES ($1,'2025/2026','new')`, [s1], '23505');
await expectFail('decided status requires decision time',
  `UPDATE applications SET status='approved', decision_by=$2 WHERE id=$1`, [app1, admin], '23514');

// Fee rules
const fine = (await q(
  `INSERT INTO fee_fines (student_id, type, description, amount, recorded_by)
   VALUES ($1,'damage','Broken window pane', 15000.00, $2) RETURNING id`, [s1, admin])).rows[0].id;
await expectFail('unpaid fee cannot carry paid_at',
  `UPDATE fee_fines SET paid_at = now() WHERE id=$1`, [fine], '23514');
await expectFail('partially paid with full amount rejected',
  `UPDATE fee_fines SET status='partially_paid', amount_paid=15000 WHERE id=$1`, [fine], '23514');
await expectOk('partial payment recorded',
  `UPDATE fee_fines SET status='partially_paid', amount_paid=5000 WHERE id=$1`, [fine]);
const elig1 = await q(`SELECT fn_student_has_outstanding_fees($1) AS outstanding, fn_student_is_eligible($1) AS eligible`, [s1]);
await expectFail('approval blocked when outstanding fees exist',
  `UPDATE applications SET status='approved', decision_by=$2, decision_at=now() WHERE id=$1`, [app1, admin], '23514');
const app2 = (await q(
  `INSERT INTO applications (student_id, academic_year, application_type) VALUES ($1,'2025/2026','new') RETURNING id`, [s2])).rows[0].id;
await expectOk('eligible student application approved',
  `UPDATE applications SET status='approved', decision_by=$2, decision_at=now() WHERE id=$1`, [app2, admin]);
// settle fine -> approval unblocked
await expectOk('fee marked paid with paid_at',
  `UPDATE fee_fines SET status='paid', amount_paid=15000, paid_at=now() WHERE id=$1`, [fine]);
await expectOk('approval succeeds after fees settled',
  `UPDATE applications SET status='approved', decision_by=$2, decision_at=now() WHERE id=$1`, [app1, admin]);

// Issued items + withdrawal + certificate
const item = (await q(
  `INSERT INTO issued_items (allocation_id, item_name, item_code) VALUES ($1,'Mattress','MAT-01') RETURNING id`, [alloc1])).rows[0].id;
await expectFail('issued item cannot be returned without return timestamp',
  `UPDATE issued_items SET status='returned', condition_in='good' WHERE id=$1`, [item], '23514');
await expectFail('duplicate active application ID semantics: unique issued item',
  `INSERT INTO issued_items (allocation_id, item_name, item_code) VALUES ($1,'Mattress','MAT-01')`, [alloc1], '23505');
await expectOk('issued item returned in fair condition',
  `UPDATE issued_items SET status='returned', condition_in='fair', returned_at=now() WHERE id=$1`, [item]);
const wr = (await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date) VALUES ($1,'Graduating', CURRENT_DATE + 14) RETURNING id`, [alloc1])).rows[0].id;
await expectFail('withdrawal without inspection cannot be certificate_issued (needs approval)',
  `UPDATE withdrawal_requests SET status='certificate_issued' WHERE id=$1`, [wr], '23514');
await expectOk('withdrawal approved',
  `UPDATE withdrawal_requests SET status='approved', approved_by=$2, approved_at=now() WHERE id=$1`, [wr, admin]);
await expectOk('inspection pass recorded',
  `INSERT INTO inspections (withdrawal_id, inspector_id, inspected_at, result) VALUES ($1,$2,now(),'pass')`, [wr, proctor]);
const cert = (await q(
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, signature_path, approved_by)
   VALUES ($1,'ONDO-CLR-PAYLOAD','sha256:abcdef','/files/clearance/cert.pdf','/files/signatures/officer.png',$2) RETURNING id, reference_no`,
  [wr, admin])).rows[0];
const certNo = cert.reference_no;
await expectFail('certificate core fields immutable',
  `UPDATE clearance_certificates SET pdf_path='/files/tampered.pdf' WHERE id=$1`, [cert.id], '42501');
await expectOk('certificate revoked once',
  `UPDATE clearance_certificates SET revoked_at=now(), revoke_reason='Issued in error' WHERE id=$1`, [cert.id]);
await expectFail('second revocation/update blocked',
  `UPDATE clearance_certificates SET revoke_reason='Again' WHERE id=$1`, [cert.id], '42501');
await expectFail('certificate delete blocked',
  `DELETE FROM clearance_certificates WHERE id=$1`, [cert.id], '42501');

// Complaints anonymity + escalation checks
await expectFail('anonymous complaint cannot reference a student',
  `INSERT INTO complaints (reference_no, student_id, category, description, is_anonymous)
   VALUES (fn_next_complaint_reference(), $1, 'noise', 'Loud music', true)`, [s1], '23514');
const cmp = (await q(
  `INSERT INTO complaints (student_id, room_id, category, description)
   VALUES ($1,$2,'safety','Loose balcony rail') RETURNING id, reference_no`, [s1, r1])).rows[0];
await expectOk('anonymous complaint without identity accepted',
  `INSERT INTO complaints (reference_no, category, description, is_anonymous) VALUES (fn_next_complaint_reference(), 'cleanliness', 'Corridor not swept', true)`);
await expectOk('staff reply logged', `INSERT INTO complaint_replies (complaint_id, author_id, body, is_internal) VALUES ($1,$2,'Inspection booked',true)`, [cmp.id, proctor]);
await expectOk('complaint resolved', `UPDATE complaints SET status='resolved', resolved_at=now() WHERE id=$1`, [cmp.id]);
await expectFail('resolved complaint requires resolved_at', `UPDATE complaints SET status='resolved', resolved_at=NULL WHERE id=$1`, [cmp.id], '23514');

// Maintenance
await expectFail('maintenance resolved requires resolved_at',
  `INSERT INTO maintenance_tickets (student_id, room_id, category, description, status)
   VALUES ($1,$2,'plumbing','Leaking tap','resolved')`, [s1, r1], '23514');
await expectOk('maintenance ticket opened',
  `INSERT INTO maintenance_tickets (student_id, room_id, category, description) VALUES ($1,$2,'plumbing','Leaking tap')`, [s1, r1]);

// Notices / notifications
await expectFail('block-audience notice needs block_id',
  `INSERT INTO notices (title, body, audience, posted_by) VALUES ('Block notice','Body','block',$1)`, [admin], '23514');
await expectOk('block notice posted',
  `INSERT INTO notices (title, body, audience, block_id, posted_by) VALUES ('Water outage','No water 10am-2pm','block',$1,$2)`, [maleBlock, admin]);
await expectFail('sent notification needs sent_at',
  `INSERT INTO notifications (user_id, channel, title, body, status) VALUES ($1,'email','Notice','Body','sent')`, [s1], '23514');
await expectOk('in-app notification queued',
  `INSERT INTO notifications (user_id, channel, title, body) VALUES ($1,'in_app','Notice','Check announcements')`, [s1]);

// Audit append-only
const aud = (await q(
  `INSERT INTO audit_logs (user_id, action, entity, entity_id, metadata, ip_address)
   VALUES ($1,'fee.waive','fee_fines',$2,'{"amount":15000,"reason":"hardship"}','10.0.0.5') RETURNING id`, [admin, fine])).rows[0].id;
await expectFail('audit logs cannot be updated', `UPDATE audit_logs SET action='x' WHERE id=$1`, [aud], '42501');
await expectFail('audit logs cannot be deleted', `DELETE FROM audit_logs WHERE id=$1`, [aud], '42501');
await expectOk('audit metadata GIN containment query works',
  `SELECT id FROM audit_logs WHERE metadata @> '{"reason":"hardship"}'`);

// Admin system tables
await expectFail('system_settings is singleton',
  `INSERT INTO system_settings (id) VALUES (2)`, [], '23514');
await expectFail('system_settings timeout range enforced',
  `UPDATE system_settings SET session_timeout_minutes = 4 WHERE id=1`, [], '23514');
await expectFail('system_settings max_upload range enforced',
  `UPDATE system_settings SET max_upload_mb = 50 WHERE id=1`, [], '23514');
await expectOk('system_settings valid update + updated_at trigger',
  `UPDATE system_settings SET session_timeout_minutes = 30, updated_by=$1 WHERE id=1`, [admin]);
const ss = await q(`SELECT session_timeout_minutes, updated_by, updated_at > now() - interval '1 minute' AS fresh FROM system_settings`);
const run = (await q(
  `INSERT INTO sis_sync_runs (mode, triggered_by) VALUES ('manual',$1) RETURNING id`, [admin])).rows[0].id;
await expectFail('failed sync run requires message',
  `UPDATE sis_sync_runs SET status='failed', finished_at=now() WHERE id=$1`, [run], '23514');
await expectFail('completed_with_errors requires errors_count > 0',
  `UPDATE sis_sync_runs SET status='completed_with_errors', finished_at=now() WHERE id=$1`, [run], '23514');
await expectOk('manual sync finished with errors',
  `UPDATE sis_sync_runs SET status='completed_with_errors', finished_at=now(), records_updated=120, students_created=4, errors_count=1 WHERE id=$1`, [run]);
await expectOk('sync error logged', `INSERT INTO sis_sync_errors (run_id, university_id, error_code, message) VALUES ($1,'CSC/2024/777','E_DUPLICATE','Duplicate record')`, [run]);
await expectFail('sync error resolved flag needs timestamp',
  `UPDATE sis_sync_errors SET resolved=true WHERE run_id=$1`, [run], '23514');
const bk = (await q(
  `INSERT INTO backup_runs (backup_type) VALUES ('automatic') RETURNING id`)).rows[0].id;
await expectFail('succeeded backup requires file + size',
  `UPDATE backup_runs SET status='succeeded', finished_at=now() WHERE id=$1`, [bk], '23514');
await expectOk('backup succeeded with file metadata',
  `UPDATE backup_runs SET status='succeeded', finished_at=now(), file_path='/var/backups/ondo/2026-12-20.dump', size_bytes=524288, checksum='sha256:1234' WHERE id=$1`, [bk]);

// Views
const views = {};
for (const v of ['v_bed_occupancy', 'v_room_occupancy', 'v_withdrawal_overview', 'v_student_outstanding_fees']) {
  views[v] = (await q(`SELECT count(*)::int AS n FROM ${v}`)).rows[0].n;
}

// Print compact report
const failed = results.filter(r => !r.ok);
const passed = results.filter(r => r.ok);
console.log(JSON.stringify({
  tests: results.length, passed: passed.length, failed: failed.length,
  failedDetails: failed,
  eligibilityWhileUnpaid: elig1.rows[0],
  settings: ss.rows[0],
  views,
  sample: {
    certificateReference: certNo,
    complaintReference: cmp.reference_no
  },
  failureCodesObserved: [...new Set(results.filter(r => r.code).map(r => `${r.code}`))].sort()
}, null, 2));
fs.writeFileSync('C:/Users/abene/ondo-database/invariant-tests-report.json', JSON.stringify({ generatedAt: new Date().toISOString(), database: 'PostgreSQL (PGlite)', summary: { tests: results.length, passed: passed.length, failed: failed.length }, tests: results }, null, 2));
process.exit(failed.length ? 1 : 0);
