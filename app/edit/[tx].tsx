// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Flowform Lab
//
// Edit or delete one existing entry.
//
// Opened by tapping a row on Recently added or in an account's register. It
// loads the entry whole (`mgc_get_entry`), lets the date, the description and
// every line be changed, and saves the WHOLE set of lines back
// (`mgc_edit_entry`). Delete asks first, then `mgc_delete_entry`, which saves
// the entry in a log on the server before it goes.
//
// Since 5 Dec 2026, on Seno's word. Before that this app never edited or
// deleted, and the screens that open this one said so.
//
// Reconciled entries, and entries touching a stock, a crypto or another
// currency, are shown but cannot be saved or deleted here. The server says why
// (`blocked_reason`) and refuses anyway; the buttons are off so nobody has to
// find that out by pressing them.
//
// An edit writes every line back as not cleared, and gives the lines new split
// guids. A line that was cleared says so on screen, because the dot in the
// register will be empty afterwards.
//
// Amounts are SIGNED, as everywhere else: negative means money leaves that
// account. The numeric keypad has no minus, so each line has a +/- switch.
// One line may be left without an amount to take whatever balances the entry.

import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  View, Text, ScrollView, Pressable, TextInput, StyleSheet, ActivityIndicator, Alert,
} from 'react-native';
import { SafeAreaView } from 'react-native-safe-area-context';
import { useLocalSearchParams, useRouter } from 'expo-router';
import { Icon } from '../../src/components/Icon';
import { ConnectionBanner } from '../../src/components/ConnectionBanner';
import { DateField } from '../../src/components/DateField';
import { TextField } from '../../src/components/TextField';
import AmountInput from '../../src/components/AmountInput';
import { AccountSheet } from '../../src/components/AccountSheet';
import { useConnection } from '../../src/store/connectionStore';
import { useAccounts, ASSET_TYPES, EXPENSE_TYPES, INCOME_TYPES } from '../../src/store/accountStore';
import {
  getEntry, editEntry, deleteEntry, type Entry, type EntrySplit,
} from '../../src/services/api';
import { generateTransactionId } from '../../src/utils/idempotency';
import { formatAmount } from '../../src/utils/currency';
import { isValidIsoDate, todayIso } from '../../src/utils/receiptDate';
import { theme, fonts } from '../../src/constants/theme';

// What mgc_edit_entry accepts. A liability or credit card is an ASSET_TYPES
// sibling in GnuCash's own list but is not in this app's three groups, so it is
// spelled out here.
const LINE_TYPES = [...ASSET_TYPES, 'CREDIT', 'LIABILITY', ...EXPENSE_TYPES, ...INCOME_TYPES];

type Line = {
  key: string;
  accountGuid: string | null;
  /** Shown on the row. Taken from the entry, then from the picker. */
  path: string;
  /** Digits only, no sign. Empty means "the rest". */
  raw: string;
  negative: boolean;
  memo: string;
  wasCleared: boolean;
};

let lineSeq = 0;
const nextKey = () => `l${++lineSeq}`;

function toLines(entry: Entry): Line[] {
  return entry.splits.map((s) => ({
    key: nextKey(),
    accountGuid: s.account_guid,
    path: s.account_path,
    // Six places is the most the server keeps; this drops float noise only.
    raw: String(Math.abs(Number(s.amount.toFixed(6)))),
    negative: s.amount < 0,
    memo: s.memo,
    wasCleared: s.reconcile_state === 'c',
  }));
}

export default function EditEntryScreen() {
  const { tx } = useLocalSearchParams<{ tx: string }>();
  const router = useRouter();
  const canWrite = useConnection((s) => s.canWrite());
  const noteFailure = useConnection((s) => s.noteFailure);
  const byGuid = useAccounts((s) => s.byGuid);
  const loadAccounts = useAccounts((s) => s.load);
  const accountsLoaded = useAccounts((s) => s.loadedOnce);

  const [entry, setEntry] = useState<Entry | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [date, setDate] = useState('');
  const [description, setDescription] = useState('');
  const [lines, setLines] = useState<Line[]>([]);
  const [picker, setPicker] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  // One request id per distinct form, so Save pressed again after a lost
  // answer repeats the SAME request (the server answers "already edited"), while
  // a changed form is a new request. Delete has one id for the whole screen.
  const editReq = useRef<{ fp: string; id: string } | null>(null);
  const deleteReq = useRef<string | null>(null);

  useEffect(() => { if (!accountsLoaded) void loadAccounts(); }, [accountsLoaded, loadAccounts]);

  const load = useCallback(async () => {
    if (!tx) return;
    setLoading(true);
    const result = await getEntry(tx);
    if (!result.ok) {
      noteFailure(result.kind, result.error);
      setError(result.error);
      setEntry(null);
    } else {
      setEntry(result.data);
      setDate(result.data.post_date);
      setDescription(result.data.description);
      setLines(toLines(result.data));
      setError(null);
    }
    setLoading(false);
  }, [tx, noteFailure]);

  useEffect(() => { void load(); }, [load]);

  const currency = entry?.currency ?? 'IDR';
  const editable = !!entry?.editable;

  function patch(key: string, change: Partial<Line>) {
    setLines((prev) => prev.map((l) => (l.key === key ? { ...l, ...change } : l)));
  }

  // The entry's currency, as the picker wants it: whatever the first chosen
  // account is held in. Every account in one entry shares it, and the server
  // refuses a different one anyway.
  const commodityGuid = useMemo(() => {
    for (const l of lines) {
      const a = l.accountGuid ? byGuid(l.accountGuid) : undefined;
      if (a?.commodity_guid) return a.commodity_guid;
    }
    return null;
  }, [lines, byGuid]);

  // Whole minor units, the way the server rounds: amount x the account's scu.
  function minor(l: Line): number {
    const scu = (l.accountGuid ? byGuid(l.accountGuid)?.commodity_scu : undefined) ?? 100;
    return Math.round((l.negative ? -1 : 1) * Number(l.raw) * scu);
  }
  const blank = (l: Line) => l.raw.trim() === '';
  const blanks = lines.filter(blank).length;
  const total = lines.filter((l) => !blank(l)).reduce((sum, l) => sum + minor(l), 0);
  const scuOfEntry = (lines[0]?.accountGuid ? byGuid(lines[0].accountGuid)?.commodity_scu : undefined) ?? 100;

  const problem: string | null =
    !editable ? (entry?.blocked_reason ?? 'This entry cannot be changed here.')
    : !isValidIsoDate(date) ? 'Pick a date'
    : date > todayIso() ? 'That date is in the future'
    : lines.length < 2 ? 'An entry needs at least two lines'
    : lines.some((l) => !l.accountGuid) ? 'Choose an account for every line'
    : lines.some((l) => !blank(l) && !(Number(l.raw) > 0)) ? 'Enter an amount, or leave it empty for the rest'
    : blanks > 1 ? 'Only one line can be left without an amount'
    : blanks === 1 && total === 0 ? 'The other lines already balance, so give the last one an amount or remove it'
    : blanks === 0 && total !== 0
      ? `Out of balance by ${formatAmount(Math.abs(total) / scuOfEntry, currency)}`
    : !canWrite ? 'Cannot save right now'
    : null;

  const clearedLost = lines.some((l) => l.wasCleared);

  function payload(): EntrySplit[] {
    return lines.map((l) => {
      const s: EntrySplit = { account_guid: l.accountGuid!, memo: l.memo.trim() };
      if (!blank(l)) s.amount = (l.negative ? -1 : 1) * Number(l.raw);
      return s;
    });
  }

  async function save() {
    if (!entry || problem || busy) return;
    const splits = payload();
    const fp = JSON.stringify([date, description.trim(), splits]);
    if (!editReq.current || editReq.current.fp !== fp) {
      editReq.current = { fp, id: generateTransactionId() };
    }
    setBusy(true);
    const result = await editEntry({
      requestId: editReq.current.id,
      txGuid: entry.tx_guid,
      splits,
      postDate: date,
      description: description.trim(),
      num: entry.num,
    });
    setBusy(false);

    if (result.ok) {
      Alert.alert(
        result.data.status === 'already_edited' ? 'Already saved' : 'Saved',
        result.data.status === 'already_edited'
          ? 'This change had already been written; nothing was changed twice.'
          : 'The entry is changed.',
        [{ text: 'OK', onPress: () => router.back() }],
      );
      return;
    }
    noteFailure(result.kind, result.error);
    if (result.kind === 'offline') {
      Alert.alert(
        'Connection lost',
        `${result.error}\n\nThe change may or may not have reached your book. Open this entry again to see, or press Save again: it is safe to repeat.`,
      );
      return;
    }
    Alert.alert('Not saved', result.error);
  }

  function askDelete() {
    if (!entry || !editable || busy || !canWrite) return;
    Alert.alert(
      'Delete this entry?',
      'It is saved in the log and can be restored by hand.',
      [
        { text: 'Keep it', style: 'cancel' },
        { text: 'Delete', style: 'destructive', onPress: () => void doDelete() },
      ],
    );
  }

  async function doDelete() {
    if (!entry) return;
    if (!deleteReq.current) deleteReq.current = generateTransactionId();
    setBusy(true);
    const result = await deleteEntry({ requestId: deleteReq.current, txGuid: entry.tx_guid });
    setBusy(false);

    if (result.ok) {
      Alert.alert(
        result.data.status === 'already_deleted' ? 'Already deleted' : 'Deleted',
        'The entry is gone from your book. It is saved in the log.',
        [{ text: 'OK', onPress: () => router.back() }],
      );
      return;
    }
    noteFailure(result.kind, result.error);
    if (result.kind === 'offline') {
      Alert.alert(
        'Connection lost',
        `${result.error}\n\nThe entry may or may not be deleted. Go back and refresh to see, or press Delete again: it is safe to repeat.`,
      );
      return;
    }
    Alert.alert('Not deleted', result.error);
  }

  const pickerLine = picker ? lines.find((l) => l.key === picker) : undefined;

  return (
    <SafeAreaView style={styles.safe} edges={['top']}>
      <ConnectionBanner />

      <Pressable onPress={() => router.back()} style={styles.crumbRow} hitSlop={8}>
        <Icon name="chevronLeft" size={14} color={theme.inkFaint} />
        <Text style={styles.crumb} numberOfLines={1}>Back</Text>
      </Pressable>

      <View style={styles.header}>
        <Text style={styles.h1} numberOfLines={1}>Edit entry</Text>
        <Text style={styles.sub} numberOfLines={1}>
          {entry ? `${entry.currency ?? ''} · ${lines.length} lines` : 'loading'}
        </Text>
      </View>

      {loading ? (
        <ActivityIndicator style={styles.spinner} color={theme.ink} />
      ) : !entry ? (
        <Text style={styles.empty}>{error ?? 'This entry could not be loaded.'}</Text>
      ) : (
        <ScrollView contentContainerStyle={styles.body} keyboardShouldPersistTaps="handled">
          {!editable ? (
            <View style={styles.notice}>
              <Text style={styles.noticeText}>{entry.blocked_reason}</Text>
            </View>
          ) : null}

          <Text style={styles.label}>Date</Text>
          {editable ? (
            <DateField value={date} onChange={setDate} />
          ) : (
            <Text style={styles.readValue}>{date}</Text>
          )}

          <Text style={styles.label}>Description</Text>
          <TextField
            value={description}
            onChangeText={setDescription}
            editable={editable}
            placeholder="Description"
          />

          <Text style={styles.label}>Lines</Text>
          {lines.map((l) => {
            const a = l.accountGuid ? byGuid(l.accountGuid) : undefined;
            const ccy = a?.commodity_mnemonic ?? currency;
            return (
              <View key={l.key} style={styles.line}>
                <View style={styles.lineTop}>
                  <Pressable
                    style={styles.lineAccount}
                    disabled={!editable}
                    onPress={() => setPicker(l.key)}
                    accessibilityRole="button"
                    accessibilityLabel={`Account ${l.path || 'not chosen'}. Tap to change.`}
                  >
                    <Text style={[styles.linePath, !l.accountGuid && styles.linePathEmpty]} numberOfLines={2}>
                      {l.path || 'Choose an account'}
                    </Text>
                  </Pressable>
                  {editable && lines.length > 2 ? (
                    <Pressable
                      style={styles.removeHit}
                      onPress={() => setLines((prev) => prev.filter((x) => x.key !== l.key))}
                      accessibilityRole="button"
                      accessibilityLabel="Remove this line"
                    >
                      <Text style={styles.remove}>×</Text>
                    </Pressable>
                  ) : null}
                </View>
                <View style={styles.lineBottom}>
                  <TextInput
                    style={styles.memo}
                    value={l.memo}
                    editable={editable}
                    onChangeText={(memo) => patch(l.key, { memo })}
                    placeholder="Note for this line"
                    placeholderTextColor={theme.disabled}
                  />
                  <Pressable
                    style={styles.sign}
                    disabled={!editable}
                    onPress={() => patch(l.key, { negative: !l.negative })}
                    accessibilityRole="button"
                    accessibilityLabel={l.negative ? 'Money leaves this account. Tap to flip.' : 'Money goes into this account. Tap to flip.'}
                  >
                    <Text style={styles.signText}>{l.negative ? '−' : '+'}</Text>
                  </Pressable>
                  <AmountInput
                    value={l.raw}
                    onChangeText={(raw) => patch(l.key, { raw })}
                    currency={ccy}
                    editable={editable}
                    style={styles.amount}
                    placeholder="rest"
                    placeholderTextColor={theme.inkFaint}
                  />
                </View>
                {l.wasCleared ? (
                  <Text style={styles.lineNote}>Cleared. Saving will clear this mark.</Text>
                ) : null}
              </View>
            );
          })}

          {editable ? (
            <Pressable
              style={styles.addLine}
              onPress={() => {
                const key = nextKey();
                setLines((prev) => [...prev, {
                  key, accountGuid: null, path: '', raw: '', negative: false, memo: '', wasCleared: false,
                }]);
                setPicker(key);
              }}
            >
              <Text style={styles.addLineText}>+ Add a line</Text>
            </Pressable>
          ) : null}

          {editable && clearedLost ? (
            <Text style={styles.hint}>
              Saving writes every line as not cleared. Mark them cleared again in the account's register.
            </Text>
          ) : null}

          {editable && problem ? <Text style={styles.warn}>{problem}</Text> : null}

          <Pressable
            style={[styles.save, (!!problem || busy) && styles.saveOff]}
            disabled={!!problem || busy}
            onPress={save}
            accessibilityRole="button"
          >
            <Text style={styles.saveText}>{busy ? 'Working…' : 'Save changes'}</Text>
          </Pressable>

          <Pressable
            style={[styles.del, (!editable || !canWrite || busy) && styles.delOff]}
            disabled={!editable || !canWrite || busy}
            onPress={askDelete}
            accessibilityRole="button"
          >
            <Text style={styles.delText}>Delete this entry</Text>
          </Pressable>
        </ScrollView>
      )}

      <AccountSheet
        visible={picker !== null}
        title="Account"
        types={LINE_TYPES}
        commodityGuid={commodityGuid}
        selectedGuid={pickerLine?.accountGuid ?? null}
        onSelect={(a) => {
          if (picker) patch(picker, { accountGuid: a.guid, path: a.full_path });
          setPicker(null);
        }}
        onDismiss={() => setPicker(null)}
      />
    </SafeAreaView>
  );
}

const styles = StyleSheet.create({
  safe: { flex: 1, backgroundColor: theme.bg },
  crumbRow: {
    flexDirection: 'row', alignItems: 'center',
    paddingHorizontal: 20, paddingTop: 8, paddingBottom: 4,
  },
  crumb: { color: theme.inkFaint, fontSize: 12, marginLeft: 3, fontFamily: fonts.sans },
  header: {
    paddingHorizontal: 20, paddingBottom: 12, paddingTop: 4,
    borderBottomWidth: 1, borderBottomColor: theme.hairlineStrong,
  },
  h1: { color: theme.ink, fontSize: 20, fontFamily: fonts.sansMedium },
  sub: { color: theme.inkFaint, fontSize: 12, marginTop: 3, fontFamily: fonts.sans },
  spinner: { marginTop: 40 },
  empty: {
    color: theme.inkFaint, fontSize: 14, lineHeight: 20, paddingTop: 40, paddingHorizontal: 20,
    textAlign: 'center', fontFamily: fonts.sans,
  },
  body: { paddingHorizontal: 20, paddingBottom: 40 },
  notice: {
    backgroundColor: theme.copperTint, borderRadius: 8, padding: 12, marginTop: 14,
  },
  noticeText: { color: theme.copperDark, fontSize: 13, lineHeight: 19, fontFamily: fonts.sans },
  label: {
    color: theme.inkFaint, fontSize: 11, letterSpacing: 0.6, textTransform: 'uppercase',
    marginTop: 18, marginBottom: 8, fontFamily: fonts.sansMedium,
  },
  readValue: { color: theme.ink, fontSize: 15, fontFamily: fonts.sans },
  line: { paddingVertical: 10, borderBottomWidth: 1, borderBottomColor: theme.hairline },
  lineTop: { flexDirection: 'row', alignItems: 'center' },
  lineAccount: { flex: 1, paddingVertical: 4 },
  linePath: { color: theme.ink, fontSize: 13, fontFamily: fonts.sansMedium },
  linePathEmpty: { color: theme.inkFaint },
  removeHit: { paddingHorizontal: 10, paddingVertical: 4 },
  remove: { color: theme.inkFaint, fontSize: 20, fontFamily: fonts.sans },
  lineBottom: { flexDirection: 'row', alignItems: 'center', marginTop: 4 },
  memo: {
    flex: 1, color: theme.inkSoft, fontSize: 12, fontFamily: fonts.sans, paddingVertical: 6,
    marginRight: 8,
  },
  sign: {
    width: 30, height: 30, borderRadius: 15, alignItems: 'center', justifyContent: 'center',
    backgroundColor: theme.surfaceSoft, marginRight: 8,
  },
  signText: { color: theme.ink, fontSize: 16, fontFamily: fonts.monoMedium },
  amount: {
    width: 120, textAlign: 'right', color: theme.ink, fontSize: 14,
    fontFamily: fonts.mono, fontVariant: ['tabular-nums'], paddingVertical: 6,
  },
  lineNote: { color: theme.inkFaint, fontSize: 11, marginTop: 2, fontFamily: fonts.sans },
  addLine: { paddingVertical: 14 },
  addLineText: { color: theme.ink, fontSize: 14, fontFamily: fonts.sansMedium },
  hint: {
    color: theme.inkFaint, fontSize: 12, lineHeight: 17, marginTop: 4, fontFamily: fonts.sans,
  },
  warn: {
    color: theme.copperDark, fontSize: 13, lineHeight: 18, marginTop: 12, fontFamily: fonts.sans,
  },
  save: {
    marginTop: 18, backgroundColor: theme.ink, borderRadius: 10,
    alignItems: 'center', paddingVertical: 15,
  },
  saveOff: { opacity: 0.35 },
  saveText: { color: theme.bg, fontSize: 15, fontFamily: fonts.sansMedium },
  del: {
    marginTop: 12, borderRadius: 10, borderWidth: 1, borderColor: theme.coral,
    alignItems: 'center', paddingVertical: 14,
  },
  delOff: { opacity: 0.35 },
  delText: { color: theme.coral, fontSize: 15, fontFamily: fonts.sansMedium },
});
