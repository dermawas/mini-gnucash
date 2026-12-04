-- SPDX-License-Identifier: GPL-3.0-or-later
--
-- mgc_set_reconcile -- set the reconcile state of splits to 'n' (not cleared),
-- 'c' (cleared) or 'y' (reconciled), from any state to any state.
--
--   sudo -u postgres psql -d <your_gnucash_db> -f sql/48_set_reconcile.sql
--
-- RUN AS postgres (it creates a table owned by gnucash_owner).
--
-- This is separate from 50_set_split_cleared.sql, which is the phone's own
-- n <-> c switch and stays as it is: it still refuses 'y'. This function is
-- for the A1's Claude tool (gnucash_mcp) alone. EXECUTE goes to gnucash_mcp
-- only; the phone's roles cannot call it.
--
-- It needs no new table privilege: gnucash_owner already holds UPDATE on
-- splits (10_roles_and_grants.sql, for mgc_set_split_cleared).
--
-- reconcile_date follows what the book itself shows (checked 2026-12-04 on the
-- live book, read only):
--   'y'  every one of 2,254 splits has a real date at 16:59:59, that is the
--        day at 23:59:59 Jakarta time. So setting 'y' writes today's Jakarta
--        date at 16:59:59, which is what a reconcile in desktop leaves.
--   'c'  1,922 of 2,074 carry 1970-01-01 00:00:00, the rest 1969-12-31 23:59:59.
--   'n'  19,037 carry 1970-01-01 00:00:00, and 939 (all written by this app)
--        carry NULL.
-- So 'n' and 'c' write 1970-01-01 00:00:00, and 'y' writes the date above.
--
-- Every change is logged first, old state and date and new state and date, in
-- mgc_reconcile_log (no grants to anyone but its owner). That is the undo record.

\set ON_ERROR_STOP on

CREATE TABLE IF NOT EXISTS public.mgc_reconcile_log (
  id         bigserial PRIMARY KEY,
  request_id text NOT NULL,
  split_guid varchar(32) NOT NULL,
  tx_guid    varchar(32) NOT NULL,
  changed_at timestamptz NOT NULL DEFAULT now(),
  old_state  char(1),
  old_date   timestamp,
  new_state  char(1) NOT NULL,
  new_date   timestamp,
  UNIQUE (request_id, split_guid)
);
ALTER TABLE public.mgc_reconcile_log OWNER TO gnucash_owner;
REVOKE ALL ON public.mgc_reconcile_log FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.mgc_reconcile_log_id_seq FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mgc_set_reconcile(
  p_request_id  text,
  p_split_guids varchar[],
  p_state       text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $FN$
DECLARE
  v_n        integer;
  v_missing  varchar(32);
  v_dup      varchar(32);
  v_template varchar(32);
  v_new_date timestamp;
  v_changed  integer;
  v_lines    jsonb;
  v_before   jsonb;
BEGIN
  IF p_state IS NULL OR p_state NOT IN ('n', 'c', 'y') THEN
    RAISE EXCEPTION 'State must be n (not cleared), c (cleared) or y (reconciled); got %.',
      COALESCE('"' || p_state || '"', 'nothing');
  END IF;
  IF p_request_id IS NULL OR p_request_id = '' THEN
    RAISE EXCEPTION 'A request id is required.';
  END IF;
  v_n := COALESCE(array_length(p_split_guids, 1), 0);
  IF v_n < 1 OR v_n > 500 THEN
    RAISE EXCEPTION 'Give 1 to 500 splits; got %.', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(p_split_guids) g WHERE g IS NULL) THEN
    RAISE EXCEPTION 'A split guid in the list is empty.';
  END IF;

  SELECT g INTO v_dup FROM unnest(p_split_guids) g GROUP BY g HAVING count(*) > 1 LIMIT 1;
  IF v_dup IS NOT NULL THEN
    RAISE EXCEPTION 'Split % is in the list more than once.', v_dup;
  END IF;

  -- Idempotency first, before the lock check, as in 46 and 47.
  IF EXISTS (SELECT 1 FROM mgc_reconcile_log l WHERE l.request_id = p_request_id) THEN
    RETURN jsonb_build_object('status', 'already_set', 'state', p_state,
      'changed', (SELECT count(*) FROM mgc_reconcile_log l WHERE l.request_id = p_request_id));
  END IF;

  SELECT g INTO v_missing FROM unnest(p_split_guids) g
   WHERE NOT EXISTS (SELECT 1 FROM splits s WHERE s.guid = g) LIMIT 1;
  IF v_missing IS NOT NULL THEN
    RAISE EXCEPTION 'No split with guid %.', v_missing USING ERRCODE = 'no_data_found';
  END IF;

  -- Scheduled-transaction splits sit in accounts under the Template Root.
  WITH RECURSIVE up AS (
    SELECT a.guid AS start_guid, a.guid, a.parent_guid, a.account_type
      FROM accounts a WHERE a.guid IN (SELECT s.account_guid FROM splits s WHERE s.guid = ANY (p_split_guids))
    UNION ALL
    SELECT u.start_guid, p.guid, p.parent_guid, p.account_type
      FROM up u JOIN accounts p ON p.guid = u.parent_guid
  )
  SELECT s.guid INTO v_template
    FROM splits s JOIN up u ON u.start_guid = s.account_guid
    JOIN accounts r ON r.guid = u.guid AND r.account_type = 'ROOT' AND r.name = 'Template Root'
   WHERE s.guid = ANY (p_split_guids) LIMIT 1;
  IF v_template IS NOT NULL THEN
    RAISE EXCEPTION 'Split % belongs to a scheduled transaction template, which this app does not change.', v_template;
  END IF;

  PERFORM mgc_assert_unlocked();

  v_new_date := CASE WHEN p_state = 'y'
                     THEN (now() AT TIME ZONE 'Asia/Jakarta')::date::timestamp + interval '16 hours 59 minutes 59 seconds'
                     ELSE timestamp '1970-01-01 00:00:00' END;

  -- Capture the "before" (for the log and the answer), then log and update only what differs.
  SELECT jsonb_agg(jsonb_build_object('split_guid', s.guid, 'tx_guid', s.tx_guid,
                                      'old_state', s.reconcile_state, 'old_date', s.reconcile_date))
    INTO v_before FROM splits s WHERE s.guid = ANY (p_split_guids);

  INSERT INTO mgc_reconcile_log (request_id, split_guid, tx_guid, old_state, old_date, new_state, new_date)
  SELECT p_request_id, r.split_guid, r.tx_guid, r.old_state, r.old_date, p_state, v_new_date
    FROM jsonb_to_recordset(v_before) AS r(split_guid varchar, tx_guid varchar, old_state char, old_date timestamp)
   WHERE r.old_state <> p_state;

  UPDATE splits s
     SET reconcile_state = p_state, reconcile_date = v_new_date
    FROM jsonb_to_recordset(v_before) AS r(split_guid varchar, tx_guid varchar, old_state char, old_date timestamp)
   WHERE s.guid = r.split_guid AND r.old_state <> p_state;
  GET DIAGNOSTICS v_changed = ROW_COUNT;

  WITH RECURSIVE acct AS (
    SELECT a.guid, a.account_type, a.name::text AS path
      FROM accounts a JOIN accounts r ON r.guid = a.parent_guid WHERE r.account_type = 'ROOT'
    UNION ALL
    SELECT a.guid, a.account_type, p.path || ':' || a.name
      FROM accounts a JOIN acct p ON a.parent_guid = p.guid
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'split_guid', r.split_guid, 'tx_guid', r.tx_guid,
           'date', t.post_date::date, 'description', t.description,
           'account', ac.path,
           'amount', round(s.quantity_num::numeric / s.quantity_denom, 2)
                     * CASE WHEN ac.account_type IN ('INCOME','LIABILITY','EQUITY','CREDIT','PAYABLE') THEN -1 ELSE 1 END,
           'old_state', r.old_state, 'new_state', s.reconcile_state,
           'changed', (r.old_state <> p_state))
         ORDER BY t.post_date, r.split_guid), '[]'::jsonb)
    INTO v_lines
    FROM jsonb_to_recordset(v_before) AS r(split_guid varchar, tx_guid varchar, old_state char, old_date timestamp)
    JOIN splits s ON s.guid = r.split_guid
    JOIN transactions t ON t.guid = r.tx_guid
    LEFT JOIN acct ac ON ac.guid = s.account_guid;

  RETURN jsonb_build_object(
    'status',    'set',
    'state',     p_state,
    'changed',   v_changed,
    'unchanged', v_n - v_changed,
    'splits',    v_lines
  );
END;
$FN$;

ALTER FUNCTION public.mgc_set_reconcile(text, varchar[], text) OWNER TO gnucash_owner;
REVOKE ALL ON FUNCTION public.mgc_set_reconcile(text, varchar[], text) FROM PUBLIC;
-- Only the MCP login. Not the phone roles.
GRANT EXECUTE ON FUNCTION public.mgc_set_reconcile(text, varchar[], text) TO gnucash_mcp;
