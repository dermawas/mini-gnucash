-- SPDX-License-Identifier: GPL-3.0-or-later
--
-- Exercises mgc_get_entry, mgc_edit_entry and mgc_delete_entry as the phone's
-- own role (gnucash_mgc_user), inside a transaction that is ROLLED BACK, so it
-- can be run against a clone without leaving anything behind.
--
--   sudo -u postgres psql -d gnucash_clone -f scripts/test-delete-and-edit.sql
--
-- Needs 46, 47 and 49 applied. NOT a migration -- deliberately outside sql/ and
-- unnumbered so it cannot be applied by mistake alongside the schema files.
--
-- The GUIDs below come from this book. On another book, re-resolve them. The
-- stock transaction is looked up (any transaction with a split in the BBRI
-- account), not named.
--
-- Cases that must succeed (as the phone role): a read of one entry, an edit, a
-- repeat of that edit, a delete, a repeat of that delete, and a repeat of a
-- delete while the book is locked. Cases that must be refused: a reconciled
-- entry (edit and delete), a missing transaction (edit and delete), a stock
-- entry (edit and delete), a locked book (edit and delete). Last, the phone
-- role must still hold no table privilege of its own.

\set ON_ERROR_STOP off
\pset pager off
\timing off

BEGIN;

\set bank    '''83090c9e3f314d85bb86b05054a50b95'''
\set wallet  '''c15e080593aa4c6abed255fb8406f647'''
\set expense '''f2fc095c6fdf432aa2b7a9f05a8bbcf2'''
\set fee     '''0faf868ee9134f6bacebe7165c0b3d07'''
\set stock   '''49edca00612e4b2a8b47b0bd5d7fcfcf'''

-- ---------------------------------------------------------------------------
-- Setup, as postgres: four plain entries to work on, one stock entry that
-- already exists in the book.
-- ---------------------------------------------------------------------------
SELECT mgc_record_entry('s-a', jsonb_build_array(
  jsonb_build_object('account_guid', :expense, 'amount', 50000, 'memo', 'before'),
  jsonb_build_object('account_guid', :bank)), DATE '2026-12-01', 'S-A to edit')->>'tx_guid' AS tx_a \gset
SELECT mgc_record_entry('s-b', jsonb_build_array(
  jsonb_build_object('account_guid', :expense, 'amount', 20000),
  jsonb_build_object('account_guid', :wallet)), DATE '2026-12-01', 'S-B to delete')->>'tx_guid' AS tx_b \gset
SELECT mgc_record_entry('s-c', jsonb_build_array(
  jsonb_build_object('account_guid', :expense, 'amount', 30000),
  jsonb_build_object('account_guid', :bank)), DATE '2026-12-01', 'S-C reconciled')->>'tx_guid' AS tx_c \gset
SELECT mgc_record_entry('s-d', jsonb_build_array(
  jsonb_build_object('account_guid', :expense, 'amount', 10000),
  jsonb_build_object('account_guid', :bank)), DATE '2026-12-01', 'S-D for the lock')->>'tx_guid' AS tx_d \gset
SELECT s.tx_guid AS tx_stock FROM splits s WHERE s.account_guid = :stock LIMIT 1 \gset

-- C is made reconciled directly, as desktop would leave it.
UPDATE splits SET reconcile_state = 'y' WHERE tx_guid = :'tx_c' AND account_guid = :bank;

-- The DO blocks below cannot see psql variables, so they read these.
SELECT set_config('t.a', :'tx_a', true), set_config('t.b', :'tx_b', true),
       set_config('t.c', :'tx_c', true), set_config('t.d', :'tx_d', true),
       set_config('t.stock', :'tx_stock', true) \gset

\echo '=============== AS THE PHONE ROLE: SHOULD SUCCEED ==============='
SET ROLE gnucash_mgc_user;

\echo '--- 1. read one entry whole (mgc_get_entry): editable, two splits, each with a guid'
SELECT (e->>'editable')::boolean AS editable, e->>'description' AS description,
       jsonb_array_length(e->'splits') AS splits,
       e->'splits'->0->>'account_path' AS first_path,
       e->'splits'->0->>'amount' AS first_amount,
       e->'splits'->0->>'reconcile_state' AS first_state
  FROM (SELECT mgc_get_entry(:'tx_a') AS e) q;

\echo '--- 2. a real edit: new date, wording, an added fee line, new amounts'
SELECT r->>'status' AS status, r->>'date' AS date, r->>'description' AS description,
       jsonb_array_length(r->'lines') AS lines
  FROM (SELECT mgc_edit_entry('e-1', :'tx_a', jsonb_build_array(
    jsonb_build_object('account_guid', :expense, 'amount', 60000, 'memo', 'after'),
    jsonb_build_object('account_guid', :fee,     'amount', 1000,  'memo', 'fee'),
    jsonb_build_object('account_guid', :bank)),
    DATE '2026-12-02', 'S-A edited', '') AS r) q;

\echo '--- 3. repeat of the edit by request id: already_edited, nothing written'
SELECT mgc_edit_entry('e-1', :'tx_a', jsonb_build_array(
    jsonb_build_object('account_guid', :expense, 'amount', 1),
    jsonb_build_object('account_guid', :bank)),
    DATE '2026-12-03', 'S-A repeat')->>'status' AS status;

\echo '--- 4. read it back: three splits, the new description, still editable'
SELECT e->>'post_date' AS post_date, e->>'description' AS description,
       jsonb_array_length(e->'splits') AS splits, (e->>'editable')::boolean AS editable
  FROM (SELECT mgc_get_entry(:'tx_a') AS e) q;

\echo '--- 5. a real delete'
SELECT r->>'status' AS status, r->>'description' AS description,
       r->>'date' AS date, jsonb_array_length(r->'lines') AS lines
  FROM (SELECT mgc_delete_entry('d-1', :'tx_b') AS r) q;

\echo '--- 6. repeat of the delete by request id: already_deleted'
SELECT mgc_delete_entry('d-1', :'tx_b')->>'status' AS status;

RESET ROLE;

\echo '--- 7. as postgres: A balances to zero and carries 3 new splits, all n'
SELECT count(*) AS splits, sum(value_num::numeric/value_denom) AS sum_value,
       string_agg(DISTINCT reconcile_state, ',') AS states
  FROM splits WHERE tx_guid = :'tx_a';

\echo '--- 8. as postgres: B is gone, and the log holds it whole (1 transaction, 2 splits)'
SELECT (SELECT count(*) FROM transactions WHERE guid = :'tx_b') AS tx_left,
       (SELECT count(*) FROM splits WHERE tx_guid = :'tx_b') AS splits_left,
       (SELECT count(*) FROM slots WHERE obj_guid = :'tx_b') AS slots_left,
       (SELECT jsonb_array_length(old->'splits') FROM mgc_delete_log WHERE request_id = 'd-1') AS logged_splits,
       (SELECT jsonb_array_length(old->'slots') FROM mgc_delete_log WHERE request_id = 'd-1') AS logged_slots,
       (SELECT old->'transaction'->>'description' FROM mgc_delete_log WHERE request_id = 'd-1') AS logged_desc;

\echo ''
\echo '=============== AS THE PHONE ROLE: SHOULD BE REFUSED ==============='
SET ROLE gnucash_mgc_user;

\echo '--- the reconciled entry reads as not editable, with a reason'
SELECT (e->>'editable')::boolean AS editable, e->>'blocked_reason' AS reason
  FROM (SELECT mgc_get_entry(:'tx_c') AS e) q;

DO $$ BEGIN PERFORM mgc_edit_entry('x-1', current_setting('t.c'), jsonb_build_array(
  jsonb_build_object('account_guid','f2fc095c6fdf432aa2b7a9f05a8bbcf2','amount',1),
  jsonb_build_object('account_guid','83090c9e3f314d85bb86b05054a50b95')),
  DATE '2026-12-02','x'); RAISE NOTICE 'X1 edit reconciled  : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X1 edit reconciled  : %', SQLERRM; END $$;

DO $$ BEGIN PERFORM mgc_delete_entry('x-2', current_setting('t.c'));
  RAISE NOTICE 'X2 delete reconciled: NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X2 delete reconciled: %', SQLERRM; END $$;

DO $$ BEGIN PERFORM mgc_edit_entry('x-3', 'ffffffffffffffffffffffffffffffff', jsonb_build_array(
  jsonb_build_object('account_guid','f2fc095c6fdf432aa2b7a9f05a8bbcf2','amount',1),
  jsonb_build_object('account_guid','83090c9e3f314d85bb86b05054a50b95')),
  DATE '2026-12-02','x'); RAISE NOTICE 'X3 edit missing     : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X3 edit missing     : %', SQLERRM; END $$;

DO $$ BEGIN PERFORM mgc_delete_entry('x-4', 'ffffffffffffffffffffffffffffffff');
  RAISE NOTICE 'X4 delete missing   : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X4 delete missing   : %', SQLERRM; END $$;

DO $$ BEGIN PERFORM mgc_get_entry('ffffffffffffffffffffffffffffffff');
  RAISE NOTICE 'X5 get missing      : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X5 get missing      : %', SQLERRM; END $$;

DO $$ BEGIN PERFORM mgc_edit_entry('x-6', current_setting('t.stock'), jsonb_build_array(
  jsonb_build_object('account_guid','f2fc095c6fdf432aa2b7a9f05a8bbcf2','amount',1),
  jsonb_build_object('account_guid','83090c9e3f314d85bb86b05054a50b95')),
  DATE '2026-12-02','x'); RAISE NOTICE 'X6 edit stock       : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X6 edit stock       : %', SQLERRM; END $$;

DO $$ BEGIN PERFORM mgc_delete_entry('x-7', current_setting('t.stock'));
  RAISE NOTICE 'X7 delete stock     : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X7 delete stock     : %', SQLERRM; END $$;

\echo '--- the stock entry reads as not editable, with a reason'
SELECT (e->>'editable')::boolean AS editable, e->>'blocked_reason' AS reason
  FROM (SELECT mgc_get_entry(:'tx_stock') AS e) q;

RESET ROLE;

\echo '--- GnuCash desktop has the book open (a row in gnclock)'
INSERT INTO gnclock (hostname, pid) VALUES ('test-desktop', 1);
SET ROLE gnucash_mgc_user;

DO $$ BEGIN PERFORM mgc_edit_entry('x-8', current_setting('t.d'), jsonb_build_array(
  jsonb_build_object('account_guid','f2fc095c6fdf432aa2b7a9f05a8bbcf2','amount',1),
  jsonb_build_object('account_guid','83090c9e3f314d85bb86b05054a50b95')),
  DATE '2026-12-02','x'); RAISE NOTICE 'X8 edit locked      : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X8 edit locked      : % (sqlstate %)', SQLERRM, SQLSTATE; END $$;

DO $$ BEGIN PERFORM mgc_delete_entry('x-9', current_setting('t.d'));
  RAISE NOTICE 'X9 delete locked    : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'X9 delete locked    : % (sqlstate %)', SQLERRM, SQLSTATE; END $$;

\echo '--- a repeat of the earlier edit and delete still answers while locked'
SELECT mgc_edit_entry('e-1', :'tx_a', jsonb_build_array(
    jsonb_build_object('account_guid', :expense, 'amount', 1),
    jsonb_build_object('account_guid', :bank)), DATE '2026-12-03', 'x')->>'status' AS edit_repeat,
  mgc_delete_entry('d-1', :'tx_b')->>'status' AS delete_repeat;

RESET ROLE;
DELETE FROM gnclock WHERE hostname = 'test-desktop';

\echo ''
\echo '=============== THE PHONE ROLE STILL HAS NO TABLE PRIVILEGE ==============='
\echo '--- expect zero rows'
SELECT table_name, privilege_type FROM information_schema.table_privileges
 WHERE grantee = 'gnucash_mgc_user';

\echo '--- expect every column f'
SELECT has_table_privilege('gnucash_mgc_user', 'transactions',  'INSERT,UPDATE,DELETE,SELECT') AS tx,
       has_table_privilege('gnucash_mgc_user', 'splits',        'INSERT,UPDATE,DELETE,SELECT') AS splits,
       has_table_privilege('gnucash_mgc_user', 'slots',         'INSERT,UPDATE,DELETE,SELECT') AS slots,
       has_table_privilege('gnucash_mgc_user', 'mgc_edit_log',  'INSERT,UPDATE,DELETE,SELECT') AS edit_log,
       has_table_privilege('gnucash_mgc_user', 'mgc_delete_log','INSERT,UPDATE,DELETE,SELECT') AS delete_log;

SET ROLE gnucash_mgc_user;
DO $$ BEGIN DELETE FROM transactions WHERE guid = current_setting('t.a');
  RAISE NOTICE 'P1 direct DELETE    : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'P1 direct DELETE    : %', SQLERRM; END $$;
DO $$ BEGIN UPDATE splits SET memo = 'x' WHERE tx_guid = current_setting('t.a');
  RAISE NOTICE 'P2 direct UPDATE    : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'P2 direct UPDATE    : %', SQLERRM; END $$;
DO $$ BEGIN INSERT INTO slots (obj_guid, name, slot_type) VALUES ('x', 'x', 4);
  RAISE NOTICE 'P3 direct INSERT    : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'P3 direct INSERT    : %', SQLERRM; END $$;
DO $$ BEGIN PERFORM count(*) FROM mgc_delete_log;
  RAISE NOTICE 'P4 read delete log  : NOT REFUSED';
EXCEPTION WHEN OTHERS THEN RAISE NOTICE 'P4 read delete log  : %', SQLERRM; END $$;
RESET ROLE;

\echo ''
\echo '--- the MCP login can run the read and the delete, and public cannot'
SELECT has_function_privilege('gnucash_mcp', 'mgc_delete_entry(text,varchar)', 'EXECUTE') AS mcp_delete,
       has_function_privilege('gnucash_mcp', 'mgc_get_entry(varchar)', 'EXECUTE') AS mcp_get,
       has_function_privilege('gnucash_mgc_user', 'mgc_edit_entry(text,varchar,jsonb,date,text,text)', 'EXECUTE') AS phone_edit,
       has_function_privilege('gnucash_mgc_user', 'mgc_delete_entry(text,varchar)', 'EXECUTE') AS phone_delete,
       has_function_privilege('gnucash_mgc_user', 'mgc_get_entry(varchar)', 'EXECUTE') AS phone_get,
       has_function_privilege('public', 'mgc_delete_entry(text,varchar)', 'EXECUTE') AS public_delete;

ROLLBACK;

\echo ''
\echo '--- rolled back: the book is unchanged (expect 0 leftover rows) ---'
SELECT (SELECT count(*) FROM transactions WHERE description LIKE 'S-%') +
       (SELECT count(*) FROM mgc_delete_log WHERE request_id IN ('d-1')) +
       (SELECT count(*) FROM mgc_edit_log WHERE request_id IN ('e-1')) AS leftover_test_rows;
