import { PGlite } from '@electric-sql/pglite';
import fs from 'node:fs';

const sql = fs.readFileSync(new URL('../ondo_dormitory_postgres.sql', import.meta.url), 'utf8');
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
const s4 = await mkUser('CSC/2023/004', 'Ada Male', 'student', 'ada@student.ondo.edu.ng');

await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Computer Science',2,'male')`, [s1]);
await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Computer Science',2,'female')`, [s2]);
await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Electrical Engineering',3,'male')`, [s3]);
await q(`INSERT INTO students (user_id, department, year, gender) VALUES ($1,'Electrical Engineering',3,'male')`, [s4]);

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
const bed3 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed 3') RETURNING id`, [r1])).rows[0].id;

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

// Room capacity and housing-policy coordination
await expectOk('maintenance bed returned to available', `UPDATE beds SET status='available' WHERE id=$1`, [bed2]);
const alloc3 = (await q(`INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`, [s3, bed2, admin])).rows[0].id;
await expectFail('room capacity cannot be exceeded',
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3)`, [s4, bed3, admin], '23514');
await expectFail('block gender cannot change while active allocations conflict',
  `UPDATE blocks SET gender_type='female' WHERE id=$1`, [maleBlock], '23514');
await expectFail('student gender cannot change while an active allocation conflicts',
  `UPDATE students SET gender='female' WHERE user_id=$1`, [s1], '23514');
await expectFail('room capacity cannot drop below active allocations',
  `UPDATE rooms SET capacity=1 WHERE id=$1`, [r1], '23514');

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
await expectFail('decided application cannot move student without a fresh decision',
  `UPDATE applications SET student_id=$2 WHERE id=$1`, [app1, s3], '23514');
await expectOk('decision notes recorded on approved application',
  `UPDATE applications SET decision_notes='Approved for Musa' WHERE id=$1`, [app1]);
await expectOk('approved application moved to another student as submitted clears stale decision',
  `UPDATE applications SET student_id=$2, status='submitted' WHERE id=$1`, [app1, s3]);
const app1AfterMove = (await q(
  `SELECT student_id, status, decision_by, decision_at, decision_notes FROM applications WHERE id=$1`, [app1])).rows[0];
results.push({
  name: 'student change without fresh decision clears decision metadata',
  ok: app1AfterMove.student_id === s3
      && app1AfterMove.status === 'submitted'
      && app1AfterMove.decision_by === null
      && app1AfterMove.decision_at === null
      && app1AfterMove.decision_notes === null,
  got: app1AfterMove
});
await expectFail('cleared decision metadata cannot be reused for approval',
  `UPDATE applications SET status='approved' WHERE id=$1`, [app1], '23514');
await expectOk('fresh decision supplies new metadata and approves replacement student',
  `UPDATE applications SET status='approved', decision_by=$2, decision_at=now(), decision_notes='Approved for Tunde' WHERE id=$1`, [app1, admin]);
const app1Fresh = (await q(
  `SELECT student_id, status, decision_by, decision_notes FROM applications WHERE id=$1`, [app1])).rows[0];
results.push({
  name: 'fresh decision metadata retained on new student',
  ok: app1Fresh.student_id === s3
      && app1Fresh.status === 'approved'
      && app1Fresh.decision_by === admin
      && app1Fresh.decision_notes === 'Approved for Tunde',
  got: app1Fresh
});

// Issued items + withdrawal + certificate
const item = (await q(
  `INSERT INTO issued_items (allocation_id, item_name, item_code) VALUES ($1,'Mattress','MAT-01') RETURNING id`, [alloc1])).rows[0].id;
await expectFail('issued item cannot be returned without return timestamp',
  `UPDATE issued_items SET status='returned', condition_in='good' WHERE id=$1`, [item], '23514');
await expectFail('returned item requires non-null condition_in',
  `UPDATE issued_items SET status='returned', returned_at=now(), condition_in=NULL WHERE id=$1`, [item], '23514');
await expectFail('duplicate active application ID semantics: unique issued item',
  `INSERT INTO issued_items (allocation_id, item_name, item_code) VALUES ($1,'Mattress','MAT-01')`, [alloc1], '23505');
await expectOk('issued item returned in fair condition',
  `UPDATE issued_items SET status='returned', condition_in='fair', returned_at=now() WHERE id=$1`, [item]);
const wr = (await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date) VALUES ($1,'Graduating', CURRENT_DATE + 14) RETURNING id`, [alloc1])).rows[0].id;
await expectFail('resolved damages require issues_found result',
  `INSERT INTO inspections (withdrawal_id, inspector_id, damages_resolved) VALUES ($1,$2,true)`, [wr, proctor], '23514');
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
await expectFail('certificate subject: withdrawal allocation cannot change',
  `UPDATE withdrawal_requests SET allocation_id=$2 WHERE id=$1`, [wr, alloc3], '42501');
await expectFail('certificate subject: allocation student cannot change',
  `UPDATE allocations SET student_id=$2 WHERE id=$1`, [alloc1, s4], '42501');
await expectFail('certificate subject: allocation bed cannot change',
  `UPDATE allocations SET bed_id=$2 WHERE id=$1`, [alloc1, bed3], '42501');
await expectFail('certificate id cannot be changed',
  `UPDATE clearance_certificates SET id = DEFAULT WHERE id=$1`, [cert.id], '42501');
await expectFail('certificate core fields immutable',
  `UPDATE clearance_certificates SET pdf_path='/files/tampered.pdf' WHERE id=$1`, [cert.id], '42501');
await expectOk('certificate revoked once',
  `UPDATE clearance_certificates SET revoked_at=now(), revoke_reason='Issued in error' WHERE id=$1`, [cert.id]);
await expectFail('second revocation/update blocked',
  `UPDATE clearance_certificates SET revoke_reason='Again' WHERE id=$1`, [cert.id], '42501');
await expectFail('certificate delete blocked',
  `DELETE FROM clearance_certificates WHERE id=$1`, [cert.id], '42501');
await expectFail('certificate truncate blocked',
  `TRUNCATE clearance_certificates`, [], '42501');
const cert2 = (await q(
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-PAYLOAD-2','sha256:replacement','/files/clearance/cert-2.pdf',$2) RETURNING id, reference_no`,
  [wr, admin])).rows[0];
results.push({
  name: 'replacement certificate issued after revocation',
  ok: cert2.id !== cert.id && cert2.reference_no !== certNo,
  got: cert2
});
await expectFail('second active certificate rejected',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-PAYLOAD-3','sha256:third','/files/clearance/cert-3.pdf',$2)`, [wr, admin], '23505');

// Certificate issuance prerequisites
const wr2 = (await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date) VALUES ($1,'Transfer', CURRENT_DATE + 7) RETURNING id`, [alloc2])).rows[0].id;
await expectFail('certificate rejected for draft withdrawal',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-DRAFT','sha256:draft','/files/clearance/draft.pdf',$2)`, [wr2, admin], '23514');
await expectOk('second withdrawal approved',
  `UPDATE withdrawal_requests SET status='approved', approved_by=$2, approved_at=now() WHERE id=$1`, [wr2, admin]);
await expectFail('certificate rejected without qualifying inspection',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-NOINSPECT','sha256:noinspect','/files/clearance/noinspect.pdf',$2)`, [wr2, admin], '23514');
await expectOk('second inspection pass recorded',
  `INSERT INTO inspections (withdrawal_id, inspector_id, inspected_at, result) VALUES ($1,$2,now(),'pass')`, [wr2, proctor]);
await q(`INSERT INTO issued_items (allocation_id, item_name, item_code, status, condition_in, returned_at)
         VALUES ($1,'Locker','LCK-01','damaged','damaged',now())`, [alloc2]);
await expectFail('certificate rejected with damaged item outstanding',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-DAMAGE','sha256:damage','/files/clearance/damage.pdf',$2)`, [wr2, admin], '23514');
await expectOk('damaged locker regularised before testing outstanding fees',
  `UPDATE issued_items SET status='returned', condition_in='fair', returned_at=now()
   WHERE allocation_id=$1 AND item_code='LCK-01'`, [alloc2]);
await q(`INSERT INTO fee_fines (student_id, type, description, amount, recorded_by)
         VALUES ($1,'damage','Unsettled lab fee', 5000.00, $2)`, [s2, admin]);
await expectFail('certificate rejected while fees outstanding',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-FEES','sha256:fees','/files/clearance/fees.pdf',$2)`, [wr2, admin], '23514');

// Closing the withdrawal releases the bed
await expectOk('withdrawal closed',
  `UPDATE withdrawal_requests SET status='closed', closed_at=now() WHERE id=$1`, [wr]);
const allocAfter = (await q(`SELECT status, end_date FROM allocations WHERE id=$1`, [alloc1])).rows[0];
results.push({
  name: 'closing withdrawal completes allocation and sets end_date',
  ok: allocAfter.status === 'completed' && allocAfter.end_date !== null,
  got: allocAfter
});

// Withdrawal <-> allocation binding for approved (but not yet certified) requests
const alloc4 = (await q(
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`,
  [s4, bed3, admin])).rows[0].id;
const wr3 = (await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date)
   VALUES ($1,'Room change', CURRENT_DATE + 5) RETURNING id`, [alloc4])).rows[0].id;
await expectOk('draft withdrawal allocation can be reassigned',
  `UPDATE withdrawal_requests SET allocation_id=$2 WHERE id=$1`, [wr3, alloc3]);
await expectOk('draft withdrawal allocation reassigned back',
  `UPDATE withdrawal_requests SET allocation_id=$2 WHERE id=$1`, [wr3, alloc4]);
await expectOk('third withdrawal approved',
  `UPDATE withdrawal_requests SET status='approved', approved_by=$2, approved_at=now() WHERE id=$1`, [wr3, admin]);
await expectFail('approved withdrawal without certificate cannot change allocation',
  `UPDATE withdrawal_requests SET allocation_id=$2 WHERE id=$1`, [wr3, alloc3], '42501');
await expectOk('approved withdrawal can return to draft retaining its approval metadata',
  `UPDATE withdrawal_requests SET status='draft' WHERE id=$1`, [wr3]);
const wr3Draft = (await q(
  `SELECT status, allocation_id, approved_by, approved_at FROM withdrawal_requests WHERE id=$1`, [wr3])).rows[0];
results.push({
  name: 'draft transition preserves approval metadata and approved allocation',
  ok: wr3Draft.status === 'draft'
      && wr3Draft.allocation_id === alloc4
      && wr3Draft.approved_by === admin
      && wr3Draft.approved_at !== null,
  got: wr3Draft
});
await expectFail('approved withdrawal returned to draft cannot change allocation',
  `UPDATE withdrawal_requests SET allocation_id=$2 WHERE id=$1`, [wr3, alloc3], '42501');
await expectFail('approval metadata cannot be cleared to evade allocation binding',
  `UPDATE withdrawal_requests SET approved_by=NULL, approved_at=NULL WHERE id=$1`, [wr3], '23514');

// Housing segregation covers bed -> room moves and room -> block moves
const maleBlock2 = (await q(
  `INSERT INTO blocks (name, gender_type, floors) VALUES ('Valour Hall','male',3) RETURNING id`)).rows[0].id;
const rMove = (await q(
  `INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,1,'V101',2) RETURNING id`,
  [maleBlock2])).rows[0].id;
const rF2 = (await q(
  `INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,1,'H201',2) RETURNING id`,
  [femaleBlock])).rows[0].id;
await expectFail('occupied bed cannot move to an incompatible block',
  `UPDATE beds SET room_id=$2 WHERE id=$1`, [bed2, rF2], '23514');
await expectOk('occupied bed can move to a compatible block room',
  `UPDATE beds SET room_id=$2 WHERE id=$1`, [bed2, rMove]);
await expectOk('compatible bed move reverted',
  `UPDATE beds SET room_id=$2 WHERE id=$1`, [bed2, r1]);
const s6 = await mkUser('CSC/2023/006', 'Sule Male', 'student', 'sule@student.ondo.edu.ng');
await q(`INSERT INTO students (user_id, department, year, gender)
         VALUES ($1,'Computer Science',2,'male')`, [s6]);
const rFull = (await q(
  `INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,2,'V201',1) RETURNING id`,
  [maleBlock2])).rows[0].id;
const fullBed = (await q(
  `INSERT INTO beds (room_id, label) VALUES ($1,'Bed 1') RETURNING id`, [rFull])).rows[0].id;
await q(`INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3)`,
  [s6, fullBed, admin]);
await expectFail('occupied bed cannot move into a full same-gender room',
  `UPDATE beds SET room_id=$2 WHERE id=$1`, [bed2, rFull], '23514');
await expectOk('vacant bed can move to another block while vacant',
  `UPDATE beds SET room_id=$2 WHERE id=$1`, [bed1, rF2]);
await expectOk('vacant bed moved back',
  `UPDATE beds SET room_id=$2 WHERE id=$1`, [bed1, r1]);
await expectFail('room with incompatible active residents cannot move blocks',
  `UPDATE rooms SET block_id=$2 WHERE id=$1`, [r1, femaleBlock], '23514');
await expectOk('room with compatible active residents can move blocks',
  `UPDATE rooms SET block_id=$2 WHERE id=$1`, [r1, maleBlock2]);
await expectOk('compatible room move reverted',
  `UPDATE rooms SET block_id=$2 WHERE id=$1`, [r1, maleBlock]);

// A withdrawal inserted directly as closed still releases its allocation
const s5 = await mkUser('CSC/2023/005', 'Zainab Female', 'student', 'zainab@student.ondo.edu.ng');
await q(`INSERT INTO students (user_id, department, year, gender)
         VALUES ($1,'Computer Science',2,'female')`, [s5]);
const fbed2 = (await q(
  `INSERT INTO beds (room_id, label) VALUES ($1,'Bed 2') RETURNING id`, [r2])).rows[0].id;
const alloc5 = (await q(
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`,
  [s5, fbed2, admin])).rows[0].id;
await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date, status, approved_by, approved_at, closed_at)
   VALUES ($1,'Graduated early', CURRENT_DATE, 'closed', $2, now(), now())`, [alloc5, admin]);
const alloc5After = (await q(`SELECT status, end_date FROM allocations WHERE id=$1`, [alloc5])).rows[0];
results.push({
  name: 'inserting a closed withdrawal completes allocation and sets end_date',
  ok: alloc5After.status === 'completed' && alloc5After.end_date !== null,
  got: alloc5After
});
await expectFail('completed allocation cannot be reactivated',
  `UPDATE allocations SET status='active' WHERE id=$1`, [alloc5], '23514');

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
const staleUpdatedAt = new Date(Date.now() - 24 * 60 * 60 * 1000);
const ssUpdate = await expectOk('system_settings valid update + updated_at trigger',
  `UPDATE system_settings SET session_timeout_minutes = 30, updated_by=$1, updated_at=$2
   WHERE id=1 RETURNING session_timeout_minutes, updated_by, updated_at`,
  [admin, staleUpdatedAt]);
const ss = ssUpdate?.rows?.[0];
const gotUpdatedAtMs = ss?.updated_at instanceof Date
  ? ss.updated_at.getTime()
  : Date.parse(ss?.updated_at);
results.push({
  name: 'updated_at trigger replaces stale supplied timestamp',
  ok: ss !== undefined && Number.isFinite(gotUpdatedAtMs)
      && gotUpdatedAtMs > staleUpdatedAt.getTime(),
  got: ss?.updated_at,
  supplied: staleUpdatedAt
});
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

// Regression: latest inspection supersedes older pass, approved allocation
// subject binding, partial approval metadata updates, and availability views.
const s7 = await mkUser('CSC/2023/007', 'Bello Male', 'student', 'bello@student.ondo.edu.ng');
await q(`INSERT INTO students (user_id, department, year, gender)
         VALUES ($1,'Computer Science',2,'male')`, [s7]);
const rAvail = (await q(
  `INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,3,'V301',3) RETURNING id`,
  [maleBlock2])).rows[0].id;
const rNoBed = (await q(
  `INSERT INTO rooms (block_id, floor, number, capacity) VALUES ($1,3,'V302',2) RETURNING id`,
  [maleBlock2])).rows[0].id;
const rMaint = (await q(
  `INSERT INTO rooms (block_id, floor, number, capacity, status) VALUES ($1,3,'V303',1,'maintenance') RETURNING id`,
  [maleBlock2])).rows[0].id;
const bedA1 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed A1') RETURNING id`, [rAvail])).rows[0].id;
const bedA2 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed A2') RETURNING id`, [rAvail])).rows[0].id;
const bedA3 = (await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed A3') RETURNING id`, [rAvail])).rows[0].id;
await q(`UPDATE beds SET status='maintenance' WHERE id=$1`, [bedA3]);
await q(`INSERT INTO beds (room_id, label) VALUES ($1,'Bed M1')`, [rMaint]);
const allocA = (await q(
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`,
  [s7, bedA1, admin])).rows[0].id;
const wrA = (await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date)
   VALUES ($1,'Graduating', CURRENT_DATE + 6) RETURNING id`, [allocA])).rows[0].id;
await expectOk('fourth withdrawal approved',
  `UPDATE withdrawal_requests SET status='approved', approved_by=$2, approved_at=now() WHERE id=$1`, [wrA, admin]);
await expectFail('approved withdrawal allocation cannot switch resident',
  `UPDATE allocations SET student_id=$2 WHERE id=$1`, [allocA, s1], '42501');
await expectFail('approved withdrawal allocation cannot switch bed',
  `UPDATE allocations SET bed_id=$2 WHERE id=$1`, [allocA, bedA2], '42501');
await expectOk('older inspection pass recorded',
  `INSERT INTO inspections (withdrawal_id, inspector_id, inspected_at, result)
   VALUES ($1,$2, now() - interval '4 hours', 'pass')`, [wrA, proctor]);
await expectOk('newer failed inspection recorded',
  `INSERT INTO inspections (withdrawal_id, inspector_id, inspected_at, result)
   VALUES ($1,$2, now() - interval '3 hours', 'failed')`, [wrA, proctor]);
await expectFail('certificate rejected when latest inspection failed',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-STALE-PASS','sha256:stalepass','/files/clearance/stale-pass.pdf',$2)`, [wrA, admin], '23514');
await expectOk('newer unresolved issues_found inspection recorded',
  `INSERT INTO inspections (withdrawal_id, inspector_id, inspected_at, result)
   VALUES ($1,$2, now() - interval '2 hours', 'issues_found')`, [wrA, proctor]);
await expectFail('certificate rejected when latest inspection has unresolved issues',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-UNRESOLVED','sha256:unresolved','/files/clearance/unresolved.pdf',$2)`, [wrA, admin], '23514');
await expectOk('newest resolved issues_found inspection recorded',
  `INSERT INTO inspections (withdrawal_id, inspector_id, inspected_at, result, damages_resolved)
   VALUES ($1,$2, now() - interval '1 hour', 'issues_found', true)`, [wrA, proctor]);
await expectOk('certificate issued when latest inspection is resolved',
  `INSERT INTO clearance_certificates (withdrawal_id, qr_payload, content_hash, pdf_path, approved_by)
   VALUES ($1,'ONDO-CLR-LATEST-OK','sha256:latestok','/files/clearance/latest-ok.pdf',$2)`, [wrA, admin]);

const bedPartial = (await q(
  `INSERT INTO beds (room_id, label) VALUES ($1,'Bed Partial') RETURNING id`, [rMove])).rows[0].id;
const allocPartial = (await q(
  `INSERT INTO allocations (student_id, bed_id, allocated_by) VALUES ($1,$2,$3) RETURNING id`,
  [s1, bedPartial, admin])).rows[0].id;
const wrPartial = (await q(
  `INSERT INTO withdrawal_requests (allocation_id, reason, leave_date, approved_by)
   VALUES ($1,'Partial approval metadata', CURRENT_DATE + 3, $2) RETURNING id`,
  [allocPartial, admin])).rows[0].id;
await expectOk('draft with partial approval metadata can update approved_by to itself',
  `UPDATE withdrawal_requests SET approved_by=approved_by WHERE id=$1`, [wrPartial]);
await expectOk('draft with partial approval metadata can reassign approver',
  `UPDATE withdrawal_requests SET approved_by=$2 WHERE id=$1`, [wrPartial, proctor]);
await expectFail('draft partial approval metadata cannot be cleared',
  `UPDATE withdrawal_requests SET approved_by=NULL WHERE id=$1`, [wrPartial], '23514');
await expectFail('draft partial approval metadata still binds withdrawal allocation',
  `UPDATE withdrawal_requests SET allocation_id=$2 WHERE id=$1`, [wrPartial, alloc3], '42501');
await expectFail('draft partial approval metadata still binds allocation resident',
  `UPDATE allocations SET student_id=$2 WHERE id=$1`, [allocPartial, s2], '42501');

const availRows = (await q(
  `SELECT room_id, occupied_beds, available_beds
     FROM v_room_occupancy
    WHERE room_id IN ($1,$2,$3)`, [rAvail, rNoBed, rMaint])).rows;
const availByRoom = Object.fromEntries(availRows.map(r => [Number(r.room_id), r]));
const availableOk = Number(availByRoom[rAvail]?.occupied_beds) === 1
  && Number(availByRoom[rAvail]?.available_beds) === 1
  && Number(availByRoom[rNoBed]?.occupied_beds) === 0
  && Number(availByRoom[rNoBed]?.available_beds) === 0
  && Number(availByRoom[rMaint]?.occupied_beds) === 0
  && Number(availByRoom[rMaint]?.available_beds) === 0
  && availRows.length === 3;
results.push({
  name: 'room availability counts only usable vacant physical beds within capacity',
  ok: availableOk,
  got: availRows
});

// Views
const views = {};
for (const v of ['v_bed_occupancy', 'v_room_occupancy', 'v_withdrawal_overview', 'v_student_outstanding_fees']) {
  views[v] = (await q(`SELECT count(*)::int AS n FROM ${v}`)).rows[0].n;
}

// Reference generators must not truncate once the sequence passes six digits
await q(`SELECT setval('clearance_reference_seq', 999999, true)`);
await q(`SELECT setval('complaint_reference_seq', 999999, true)`);
const wideClearance = (await q(`SELECT fn_next_clearance_reference() AS ref`)).rows[0].ref;
const wideComplaint = (await q(`SELECT fn_next_complaint_reference() AS ref`)).rows[0].ref;
results.push({
  name: 'clearance reference does not truncate a seven-digit suffix',
  ok: /^ONDO-CLR-\d{4}-\d{7}$/.test(wideClearance),
  got: wideClearance
});
results.push({
  name: 'complaint reference does not truncate a seven-digit suffix',
  ok: /^ONDO-CMP-\d{4}-\d{7}$/.test(wideComplaint),
  got: wideComplaint
});
await expectOk('seven-digit complaint reference accepted by format check',
  `INSERT INTO complaints (reference_no, category, description, is_anonymous)
   VALUES ($1,'other','Reference width check',true)`, [wideComplaint]);

// Print compact report
const failed = results.filter(r => !r.ok);
const passed = results.filter(r => r.ok);
console.log(JSON.stringify({
  tests: results.length, passed: passed.length, failed: failed.length,
  failedDetails: failed,
  eligibilityWhileUnpaid: elig1.rows[0],
  settings: ss,
  views,
  sample: {
    certificateReference: certNo,
    complaintReference: cmp.reference_no
  },
  failureCodesObserved: [...new Set(results.filter(r => r.code).map(r => `${r.code}`))].sort()
}, null, 2));
fs.writeFileSync(new URL('./invariant-tests-report.json', import.meta.url), JSON.stringify({ generatedAt: new Date().toISOString(), database: 'PostgreSQL (PGlite)', summary: { tests: results.length, passed: passed.length, failed: failed.length }, tests: results }, null, 2));
process.exit(failed.length ? 1 : 0);
