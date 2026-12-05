-- SPDX-License-Identifier: GPL-3.0-or-later
--
-- mgc_delete_entry and mgc_get_entry -- delete a transaction, and read one
-- whole so the phone can edit it. Also opens mgc_edit_entry to the phone.
--
--   sudo -u postgres psql -d <your_gnucash_db> -f sql/49_delete_and_phone_edit.sql
--
-- RUN AS postgres (it grants to gnucash_owner and creates a table).
-- Run 47_edit_entry.sql first: this file relies on its grants and its log.
--
-- Until now the phone never edited and never deleted. On Seno's word of
-- 5 Dec 2026 ("Ok add delete", after asking for edit and delete from the
-- phone) that changes. What widens, and nothing else:
--
--   * gnucash_owner gets DELETE on transactions. (47 already gave it UPDATE on
--     transactions and DELETE on splits and slots.) The phone's role gets no
--     table privilege at all; it still only calls functions.
--   * gnucash_mgc_user, the phone's role, may now run mgc_edit_entry (47) and
--     mgc_delete_entry (this file), and read one entry with mgc_get_entry.
--   * gnucash_mcp may also run mgc_delete_entry and mgc_get_entry.
--
-- Before a delete, the whole transaction, its splits and its slots are saved in
-- mgc_delete_log. That table is the undo record, and a delete can be put back
-- by hand from it. It has no grants to anyone but its owner, same as
-- mgc_edit_log.
--
-- Refuses, in the same words as the edit: a locked book, a missing transaction,
-- any reconciled split, and any transaction that touches a stock, crypto,
-- trading or other-currency account.
--
-- A repeat of the same request id answers 'already_deleted' and writes nothing.
-- The idempotency lookup comes before the lock check, so a repeat still gets
-- its answer while desktop has the book open (the rule from 46).
--
-- mgc_get_entry changes nothing. It returns one transaction with its splits,
-- each with the split guid, the account and its full path, the amount in the
-- account's own currency, the memo and the reconcile state. It also says
-- whether the entry can be changed from the phone, and if not, why.

\set ON_ERROR_STOP on

GRANT DELETE ON transactions TO gnucash_owner;

CREATE TABLE IF NOT EXISTS public.mgc_delete_log (
  id         bigserial PRIMARY KEY,
  request_id text UNIQUE NOT NULL,
  tx_guid    varchar(32) NOT NULL,
  deleted_at timestamptz NOT NULL DEFAULT now(),
  old        jsonb NOT NULL   -- {"transaction":{..},"splits":[..],"slots":[..]} as it was
);
ALTER TABLE public.mgc_delete_log OWNER TO gnucash_owner;
REVOKE ALL ON public.mgc_delete_log FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.mgc_delete_log_id_seq FROM PUBLIC;

-- ---------------------------------------------------------------------------
-- mgc_delete_entry
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.mgc_delete_entry(
  p_request_id text,
  p_tx_guid    varchar
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $FN$
DECLARE
  v_tx_ccy   varchar(32);
  v_tx       varchar(32);
  v_date     date;
  v_desc     text;
  v_old      jsonb;
  v_lines    jsonb;
BEGIN
  IF p_request_id IS NULL OR p_request_id = '' THEN
    RAISE EXCEPTION 'A request id is required.';
  END IF;

  -- Idempotency first, before the lock check, as in 46 and 47.
  SELECT l.tx_guid INTO v_tx FROM mgc_delete_log l WHERE l.request_id = p_request_id;
  IF v_tx IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_deleted', 'tx_guid', v_tx);
  END IF;

  SELECT t.guid, t.currency_guid, t.post_date::date, COALESCE(t.description, '')
    INTO v_tx, v_tx_ccy, v_date, v_desc
    FROM transactions t WHERE t.guid = p_tx_guid;
  IF v_tx IS NULL THEN
    RAISE EXCEPTION 'No transaction with guid %.', p_tx_guid USING ERRCODE = 'no_data_found';
  END IF;

  -- The same three refusals as mgc_edit_entry.
  IF EXISTS (SELECT 1 FROM splits s WHERE s.tx_guid = v_tx AND s.reconcile_state = 'y') THEN
    RAISE EXCEPTION 'This transaction has a reconciled split, so it cannot be deleted here. Un-reconcile it in GnuCash desktop first.';
  END IF;
  IF EXISTS (
       SELECT 1 FROM splits s
         JOIN accounts a ON a.guid = s.account_guid
         LEFT JOIN commodities c ON c.guid = a.commodity_guid
        WHERE s.tx_guid = v_tx
          AND (c.namespace IS DISTINCT FROM 'CURRENCY' OR a.account_type = 'TRADING')) THEN
    RAISE EXCEPTION 'This transaction touches a stock, bond, crypto or trading account, so it belongs in GnuCash desktop.';
  END IF;
  IF EXISTS (
       SELECT 1 FROM splits s JOIN accounts a ON a.guid = s.account_guid
        WHERE s.tx_guid = v_tx AND a.commodity_guid IS DISTINCT FROM v_tx_ccy) THEN
    RAISE EXCEPTION 'This transaction has an account in another currency than the transaction itself (a cross-currency entry), so it belongs in GnuCash desktop.';
  END IF;

  -- Lock check immediately before the first write.
  PERFORM mgc_assert_unlocked();

  -- The undo record: the transaction as it is now, whole.
  v_old := jsonb_build_object(
    'transaction', (SELECT to_jsonb(t) FROM transactions t WHERE t.guid = v_tx),
    'splits', COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.guid)
                          FROM splits s WHERE s.tx_guid = v_tx), '[]'::jsonb),
    'slots',  COALESCE((SELECT jsonb_agg(to_jsonb(sl) ORDER BY sl.id)
                          FROM slots sl
                         WHERE sl.obj_guid = v_tx
                            OR sl.obj_guid IN (SELECT s.guid FROM splits s WHERE s.tx_guid = v_tx)),
                       '[]'::jsonb));

  -- What the answer shows back: the lines that went.
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'split_guid', s.guid,
           'account_guid', s.account_guid,
           'amount', round(s.quantity_num::numeric / s.quantity_denom, 6),
           'memo', COALESCE(s.memo, '')) ORDER BY s.guid), '[]'::jsonb)
    INTO v_lines FROM splits s WHERE s.tx_guid = v_tx;

  INSERT INTO mgc_delete_log (request_id, tx_guid, old)
  VALUES (p_request_id, v_tx, v_old);

  DELETE FROM slots WHERE obj_guid IN (SELECT s.guid FROM splits s WHERE s.tx_guid = v_tx);
  DELETE FROM slots WHERE obj_guid = v_tx;
  DELETE FROM splits WHERE tx_guid = v_tx;
  DELETE FROM transactions WHERE guid = v_tx;

  RETURN jsonb_build_object(
    'status',      'deleted',
    'tx_guid',     v_tx,
    'date',        v_date,
    'description', v_desc,
    'lines',       v_lines
  );
END;
$FN$;

ALTER FUNCTION public.mgc_delete_entry(text, varchar) OWNER TO gnucash_owner;
REVOKE ALL ON FUNCTION public.mgc_delete_entry(text, varchar) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mgc_delete_entry(text, varchar) TO gnucash_mgc_user, gnucash_mcp;

-- ---------------------------------------------------------------------------
-- mgc_get_entry -- one transaction, whole, for the edit screen
-- ---------------------------------------------------------------------------
-- No existing read does this. mgc_recent_entries (36) has the legs but not the
-- split guids or the reconcile state, and only inside a time window; the
-- register (35) shows one account's side of an entry.
--
-- 'amount' is the split's quantity, in its own account's currency, signed:
-- negative means money leaves that account. That is the same sign mgc_edit_entry
-- takes, so the screen can send what it read. 'editable' is false, with a plain
-- 'blocked_reason', when mgc_edit_entry and mgc_delete_entry would refuse.
CREATE OR REPLACE FUNCTION public.mgc_get_entry(p_tx_guid varchar)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $FN$
DECLARE
  v_tx_guid   varchar(32);
  v_tx_ccy    varchar(32);
  v_ccy_name  text;
  v_reason    text;
  v_result    jsonb;
BEGIN
  SELECT t.guid, t.currency_guid, c.mnemonic
    INTO v_tx_guid, v_tx_ccy, v_ccy_name
    FROM transactions t LEFT JOIN commodities c ON c.guid = t.currency_guid
   WHERE t.guid = p_tx_guid;
  IF v_tx_guid IS NULL THEN
    RAISE EXCEPTION 'No transaction with guid %.', p_tx_guid USING ERRCODE = 'no_data_found';
  END IF;

  IF EXISTS (SELECT 1 FROM splits s WHERE s.tx_guid = v_tx_guid AND s.reconcile_state = 'y') THEN
    v_reason := 'This entry is reconciled. Un-reconcile it in GnuCash desktop first, then it can be changed here.';
  ELSIF EXISTS (
       SELECT 1 FROM splits s
         JOIN accounts a ON a.guid = s.account_guid
         LEFT JOIN commodities c ON c.guid = a.commodity_guid
        WHERE s.tx_guid = v_tx_guid
          AND (c.namespace IS DISTINCT FROM 'CURRENCY' OR a.account_type = 'TRADING')) THEN
    v_reason := 'This entry touches a stock, bond, crypto or trading account, so it belongs in GnuCash desktop.';
  ELSIF EXISTS (
       SELECT 1 FROM splits s JOIN accounts a ON a.guid = s.account_guid
        WHERE s.tx_guid = v_tx_guid AND a.commodity_guid IS DISTINCT FROM v_tx_ccy) THEN
    v_reason := 'This entry has an account in another currency, so it belongs in GnuCash desktop.';
  END IF;

  WITH RECURSIVE acct AS (
    SELECT a.guid, a.name::text AS path
      FROM accounts a JOIN accounts r ON r.guid = a.parent_guid WHERE r.account_type = 'ROOT'
    UNION ALL
    SELECT a.guid, p.path || ':' || a.name
      FROM accounts a JOIN acct p ON a.parent_guid = p.guid
  )
  SELECT jsonb_build_object(
           'tx_guid',     t.guid,
           'post_date',   t.post_date::date,
           'num',         COALESCE(t.num, ''),
           'description', COALESCE(t.description, ''),
           'currency',    v_ccy_name,
           'editable',    v_reason IS NULL,
           'blocked_reason', v_reason,
           'splits', COALESCE((
             SELECT jsonb_agg(jsonb_build_object(
                      'split_guid',      s.guid,
                      'account_guid',    s.account_guid,
                      'account_name',    a.name,
                      'account_path',    COALESCE(ac.path, a.name),
                      'account_type',    a.account_type,
                      'commodity',       c.mnemonic,
                      'amount',          (s.quantity_num::numeric / s.quantity_denom)::float8,
                      'memo',            COALESCE(s.memo, ''),
                      'reconcile_state', s.reconcile_state)
                    ORDER BY (s.value_num::numeric / s.value_denom) DESC, s.guid)
               FROM splits s
               JOIN accounts a         ON a.guid = s.account_guid
               LEFT JOIN acct ac       ON ac.guid = a.guid
               LEFT JOIN commodities c ON c.guid = a.commodity_guid
              WHERE s.tx_guid = t.guid), '[]'::jsonb))
    INTO v_result
    FROM transactions t WHERE t.guid = v_tx_guid;

  RETURN v_result;
END;
$FN$;

ALTER FUNCTION public.mgc_get_entry(varchar) OWNER TO gnucash_owner;
REVOKE ALL ON FUNCTION public.mgc_get_entry(varchar) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mgc_get_entry(varchar) TO gnucash_mgc_user, gnucash_mcp;

-- ---------------------------------------------------------------------------
-- mgc_edit_entry (47) -- now also for the phone
-- ---------------------------------------------------------------------------
-- gnucash_mcp already has it, from 47. Granting again is harmless.
GRANT EXECUTE ON FUNCTION public.mgc_edit_entry(text, varchar, jsonb, date, text, text)
  TO gnucash_mgc_user, gnucash_mcp;

NOTIFY pgrst, 'reload schema';
