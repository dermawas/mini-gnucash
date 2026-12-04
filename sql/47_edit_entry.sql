-- SPDX-License-Identifier: GPL-3.0-or-later
--
-- mgc_edit_entry -- replace an existing transaction's date, description, num
-- and whole set of splits.
--
--   sudo -u postgres psql -d <your_gnucash_db> -f sql/47_edit_entry.sql
--
-- RUN AS postgres (it grants to gnucash_owner and creates a table).
--
-- Until now this app never edited and never deleted (see 10_roles_and_grants.sql).
-- This file changes that, in one place only, and on purpose:
--
--   * gnucash_owner gets UPDATE on transactions, DELETE on splits and DELETE on
--     slots. Nothing else widens. gnucash_mcp and the phone roles get no table
--     privilege at all; they can only call functions.
--   * The only caller allowed to run mgc_edit_entry is gnucash_mcp.
--   * Before anything changes, the old transaction, its splits and its slots
--     are saved whole in mgc_edit_log. That table is the undo record. It has no
--     grants to anyone but its owner.
--
-- Refuses: a locked book, a missing transaction, any reconciled split, a
-- transaction in another currency than the new splits, and any transaction that
-- touches a stock, crypto, trading or other-currency account.
--
-- The split rules are those of mgc_record_entry (46), copied, not shared: same
-- balancing, one currency, at most one split without an amount, no placeholder,
-- signed amounts in the account's currency.

\set ON_ERROR_STOP on

GRANT UPDATE ON transactions TO gnucash_owner;
GRANT DELETE ON splits       TO gnucash_owner;
GRANT DELETE ON slots        TO gnucash_owner;

CREATE TABLE IF NOT EXISTS public.mgc_edit_log (
  id         bigserial PRIMARY KEY,
  request_id text UNIQUE NOT NULL,
  tx_guid    varchar(32) NOT NULL,
  edited_at  timestamptz NOT NULL DEFAULT now(),
  old        jsonb NOT NULL,   -- {"transaction":{..},"splits":[..],"slots":[..]} as it was
  new        jsonb NOT NULL    -- what was written
);
ALTER TABLE public.mgc_edit_log OWNER TO gnucash_owner;
REVOKE ALL ON public.mgc_edit_log FROM PUBLIC;
REVOKE ALL ON SEQUENCE public.mgc_edit_log_id_seq FROM PUBLIC;

CREATE OR REPLACE FUNCTION public.mgc_edit_entry(
  p_request_id  text,
  p_tx_guid     varchar,
  p_splits      jsonb,
  p_post_date   date,
  p_description text,
  p_num         text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $FN$
DECLARE
  v_tx_ccy      varchar(32);
  v_n           integer;
  v_split       jsonb;
  v_acct        record;
  v_idx         integer := 0;
  v_ccy         varchar(32);
  v_scu         bigint;
  v_ccy_name    text;
  v_amount      numeric;
  v_num         bigint;
  v_total       bigint := 0;
  v_balancer    integer := NULL;
  v_tx          varchar(32);
  v_g           varchar(32);
  v_val_sum     numeric;
  v_nums        bigint[] := '{}';
  v_accts       varchar(32)[] := '{}';
  v_memos       text[] := '{}';
  v_old         jsonb;
  v_new         jsonb;
  v_lines       jsonb := '[]';
BEGIN
  IF jsonb_typeof(p_splits) <> 'array' THEN
    RAISE EXCEPTION 'Splits must be a list.';
  END IF;
  v_n := jsonb_array_length(p_splits);
  IF v_n < 2 THEN
    RAISE EXCEPTION 'An entry needs at least two splits; got %.', v_n;
  END IF;
  IF p_post_date IS NULL THEN
    RAISE EXCEPTION 'A date is required.';
  END IF;

  -- Idempotency first, before the lock check, as in 46.
  SELECT l.tx_guid INTO v_tx FROM mgc_edit_log l WHERE l.request_id = p_request_id;
  IF v_tx IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_edited', 'tx_guid', v_tx);
  END IF;

  SELECT t.guid, t.currency_guid INTO v_tx, v_tx_ccy
    FROM transactions t WHERE t.guid = p_tx_guid;
  IF v_tx IS NULL THEN
    RAISE EXCEPTION 'No transaction with guid %.', p_tx_guid USING ERRCODE = 'no_data_found';
  END IF;

  -- The existing transaction: nothing reconciled, nothing but plain currency
  -- accounts in the transaction's own currency.
  IF EXISTS (SELECT 1 FROM splits s WHERE s.tx_guid = v_tx AND s.reconcile_state = 'y') THEN
    RAISE EXCEPTION 'This transaction has a reconciled split, so it cannot be edited here. Un-reconcile it in GnuCash desktop first.';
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

  -- Pass 1: validate the new splits, same as 46. Nothing is written here.
  FOR v_split IN SELECT * FROM jsonb_array_elements(p_splits)
  LOOP
    v_idx := v_idx + 1;

    SELECT a.guid, a.name, a.account_type, a.commodity_guid, a.commodity_scu,
           COALESCE(a.placeholder, 0) AS placeholder,
           c.mnemonic, c.namespace
      INTO v_acct
      FROM accounts a LEFT JOIN commodities c ON c.guid = a.commodity_guid
     WHERE a.guid = (v_split->>'account_guid')::varchar(32);

    IF v_acct.guid IS NULL THEN
      RAISE EXCEPTION 'Split %: account not found.', v_idx USING ERRCODE = 'no_data_found';
    END IF;
    IF v_acct.placeholder = 1 THEN
      RAISE EXCEPTION 'Split %: % is a placeholder account and cannot hold transactions.',
        v_idx, v_acct.name;
    END IF;
    IF v_acct.namespace IS DISTINCT FROM 'CURRENCY' THEN
      RAISE EXCEPTION
        'Split %: % is held in % (%), not a currency. Stocks, bonds and crypto have a quantity separate from their value, so they belong in GnuCash desktop.',
        v_idx, v_acct.name, COALESCE(v_acct.mnemonic, '?'),
        COALESCE(v_acct.namespace, 'unknown');
    END IF;
    IF v_acct.account_type = 'TRADING' THEN
      RAISE EXCEPTION 'Split %: % is a trading account, which this app never writes to directly.',
        v_idx, v_acct.name;
    END IF;
    IF v_acct.account_type NOT IN
       ('BANK','CASH','ASSET','CREDIT','LIABILITY','EXPENSE','INCOME') THEN
      RAISE EXCEPTION 'Split %: % is %, which this app does not post to.',
        v_idx, v_acct.name, v_acct.account_type;
    END IF;

    IF v_idx = 1 THEN
      v_ccy      := v_acct.commodity_guid;
      v_scu      := v_acct.commodity_scu;
      v_ccy_name := COALESCE(v_acct.mnemonic, '?');
    ELSE
      IF v_acct.commodity_guid IS DISTINCT FROM v_ccy THEN
        RAISE EXCEPTION
          'Every account in one entry must share a currency. Split % (%) is in %, but the entry is in %. A movement between two currencies is a transfer, where you state both amounts.',
          v_idx, v_acct.name, COALESCE(v_acct.mnemonic, '?'), v_ccy_name;
      END IF;
      IF v_acct.commodity_scu IS DISTINCT FROM v_scu THEN
        RAISE EXCEPTION 'Split %: % records % to a different precision than the rest of the entry.',
          v_idx, v_acct.name, v_ccy_name;
      END IF;
    END IF;

    v_accts := v_accts || v_acct.guid;
    v_memos := v_memos || COALESCE(v_split->>'memo', '');

    IF v_split ? 'amount' AND jsonb_typeof(v_split->'amount') <> 'null' THEN
      v_amount := (v_split->>'amount')::numeric;
      IF v_amount = 0 THEN
        RAISE EXCEPTION 'Split % has an amount of zero. Leave the split out instead.', v_idx;
      END IF;
      v_num   := round(v_amount * v_scu);
      IF v_num = 0 THEN
        RAISE EXCEPTION 'Split % rounds to zero at %''s precision.', v_idx, v_ccy_name;
      END IF;
      v_nums  := v_nums || v_num;
      v_total := v_total + v_num;
    ELSE
      IF v_balancer IS NOT NULL THEN
        RAISE EXCEPTION
          'Only one split may be left without an amount, to balance the entry; splits % and % both were.',
          v_balancer, v_idx;
      END IF;
      v_balancer := v_idx;
      v_nums     := v_nums || 0::bigint;
    END IF;
  END LOOP;

  IF v_ccy IS DISTINCT FROM v_tx_ccy THEN
    RAISE EXCEPTION
      'The new splits are in %, but this transaction is in another currency. A currency cannot be changed by an edit.',
      v_ccy_name;
  END IF;

  IF v_balancer IS NOT NULL THEN
    IF v_total = 0 THEN
      RAISE EXCEPTION
        'The other splits already balance, so split % would be zero. Give it an amount or leave it out.',
        v_balancer;
    END IF;
    v_nums[v_balancer] := -v_total;
  ELSIF v_total <> 0 THEN
    RAISE EXCEPTION
      'The splits do not balance: they come to % %. Every entry must sum to zero, or leave one split without an amount to absorb the difference.',
      round(v_total::numeric / v_scu, 2), v_ccy_name;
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

  -- New splits get their guids now so the log can carry them.
  FOR v_idx IN 1 .. v_n LOOP
    v_lines := v_lines || jsonb_build_object(
      'split_guid', mgc_new_guid('e' || v_idx::text),
      'account_guid', v_accts[v_idx],
      'amount', round(v_nums[v_idx]::numeric / v_scu, 6),
      'value_num', v_nums[v_idx], 'value_denom', v_scu,
      'memo', v_memos[v_idx]);
  END LOOP;
  v_new := jsonb_build_object(
    'post_date', p_post_date, 'description', COALESCE(p_description, ''),
    'num', COALESCE(p_num, ''), 'splits', v_lines);

  INSERT INTO mgc_edit_log (request_id, tx_guid, old, new)
  VALUES (p_request_id, v_tx, v_old, v_new);

  UPDATE transactions
     SET post_date = mgc_neutral_ts(p_post_date),
         description = COALESCE(p_description, ''),
         num = COALESCE(p_num, '')
   WHERE guid = v_tx;

  DELETE FROM slots WHERE obj_guid IN (SELECT s.guid FROM splits s WHERE s.tx_guid = v_tx);
  DELETE FROM splits WHERE tx_guid = v_tx;

  FOR v_idx IN 1 .. v_n LOOP
    v_g := v_lines->(v_idx - 1)->>'split_guid';
    INSERT INTO splits (guid, tx_guid, account_guid, memo, action, reconcile_state,
                        reconcile_date, value_num, value_denom,
                        quantity_num, quantity_denom, lot_guid)
    VALUES (v_g, v_tx, v_accts[v_idx], v_memos[v_idx], '', 'n', NULL,
            v_nums[v_idx], v_scu,
            v_nums[v_idx], v_scu, NULL);
  END LOOP;

  -- Transaction slots: date-posted follows the new date; the edit marker is
  -- replaced (the log keeps every request id, so older ones are not lost).
  DELETE FROM slots WHERE obj_guid = v_tx AND name IN ('date-posted', 'mgc_edit_req_id');
  INSERT INTO slots (obj_guid, name, slot_type, timespec_val, gdate_val)
  VALUES (v_tx, 'date-posted', 10, '1970-01-01 00:00:00', p_post_date);
  INSERT INTO slots (obj_guid, name, slot_type, string_val)
  VALUES (v_tx, 'mgc_edit_req_id', 4, p_request_id);

  SELECT sum(value_num::numeric / value_denom) INTO v_val_sum
    FROM splits WHERE tx_guid = v_tx;
  IF v_val_sum <> 0 THEN
    RAISE EXCEPTION 'Refusing to write: splits do not balance (value sums to %).', v_val_sum;
  END IF;

  RETURN jsonb_build_object(
    'status',      'edited',
    'tx_guid',     v_tx,
    'date',        p_post_date,
    'description', COALESCE(p_description, ''),
    'num',         COALESCE(p_num, ''),
    'currency',    v_ccy_name,
    'lines',       v_lines
  );
END;
$FN$;

ALTER FUNCTION public.mgc_edit_entry(text, varchar, jsonb, date, text, text)
  OWNER TO gnucash_owner;
REVOKE ALL ON FUNCTION public.mgc_edit_entry(text, varchar, jsonb, date, text, text)
  FROM PUBLIC;
-- Only the MCP login. Not the phone roles: nobody asked for editing there.
GRANT EXECUTE ON FUNCTION public.mgc_edit_entry(text, varchar, jsonb, date, text, text)
  TO gnucash_mcp;
