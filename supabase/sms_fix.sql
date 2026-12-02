-- Fix for the bank SMS inbox. Run once in the Supabase SQL editor, after sms_inbox.sql. Safe to run more than once.
--  * The bank ref of each SMS is now read exactly the way the app reads it (SMS_REF_RES in index.html), so the same
--    SMS is never stored twice and the app can always find (and remove) its To review copy.
--  * add_sms keeps what the live version already did: it trims the key and the SMS, accepts SMS up to 2000 characters,
--    answers 'ok' / 'wrong key' / 'not a bank sms' as text (iPhone Shortcuts doesn't stop on HTTP errors, and an error
--    would also undo the log line), and logs every call in sms_inbox_log (kept 14 days) to debug the automations.
--  * SMS already in the inbox get their bank ref filled in the same way.
--  * A reversal or refund carries the same bank ref as the payment it undoes: the inbox now keeps one SMS per bank ref
--    AND direction (money out / money in), so the reversal is no longer dropped while the payment waits in To review.
--    If you ever run sms_inbox.sql again, run this file again after it.

-- 1. The bank ref of an SMS. KEEP THIS THE SAME AS SMS_REF_RES IN index.html (same patterns, same order; the app's
--    \b is written \y here):
--    the SMS is put on one line and cut before the first "Not done by you", "Not U?", "Not you", "If not you",
--    "Avl Bal" / "Avl. Bal", "Bal Rs" / "Balance Rs", "Never Share", "http://" or "https://" (balance, warnings, links);
--    then the first of these that matches that text gives the ref:
--      1. UPI Ref / UPI Ref No / Ref No / RefNo / Ref, an optional : . or #, then 6 or more digits
--      2. by MB / by Mob Bk / by UPI / by IMPS / by NEFT, an optional "ref no", then 6 or more digits
--      3. a 12-digit number on its own (a UPI ref), but not one followed by @ (that is a UPI ID)
create or replace function public.sms_ref(p_sms text)
returns text
language sql
immutable
set search_path = ''
as $$
  select coalesce(
    (regexp_match(b.body, '(?:UPI\s*Ref(?:\s*No)?|Ref\s*No|RefNo|Ref)\s*[:.#]?\s*(\d{6,})', 'i'))[1],
    (regexp_match(b.body, '\yby\s+(?:MB|Mob\s*Bk|UPI|IMPS|NEFT)\s+(?:ref\s*no\s*)?(\d{6,})', 'i'))[1],
    (regexp_match(b.body, '\y(\d{12})\y(?!@)'))[1])
  from (select regexp_replace(btrim(regexp_replace(coalesce(p_sms, ''), '\s+', ' ', 'g')),
                 '\y(?:Not done by you|Not U\?|Not you|If not you|Avl\.? Bal|Bal(?:ance)? Rs|Never Share|https?://).*$', '', 'i') as body) b;
$$;
revoke all on function public.sms_ref(text) from public, anon, authenticated;

-- 1b. Which way the money went: 'D' (out), 'C' (in) or '' (can't tell). KEEP THIS THE SAME AS parseBankSms IN index.html:
--    in the same transaction part as step 1, the first of these words decides: sent, debited, paid, spent, withdrawn, dr
--    (out) or received, credited, deposited, cr (in), whole words, any case.
--    Not revoked like sms_ref: the unique index below runs it for every row added to the inbox.
create or replace function public.sms_dir(p_sms text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case when x.m is null then ''
              when lower(x.m[1]) in ('received', 'credited', 'deposited', 'cr') then 'C'
              else 'D' end
  from (select regexp_match(regexp_replace(btrim(regexp_replace(coalesce(p_sms, ''), '\s+', ' ', 'g')),
                 '\y(?:Not done by you|Not U\?|Not you|If not you|Avl\.? Bal|Bal(?:ance)? Rs|Never Share|https?://).*$', '', 'i'),
               '\y(sent|debited|paid|spent|withdrawn|dr|received|credited|deposited|cr)\y', 'i') as m) x;
$$;

-- 1c. One SMS per bank ref and direction (was: per bank ref). The new index is made before the old one goes.
create unique index if not exists sms_inbox_user_ref_dir_idx on public.sms_inbox (user_id, ref, public.sms_dir(sms)) where ref is not null;
drop index if exists public.sms_inbox_user_ref_idx;

-- 2. The only way in from the iPhone: add one SMS to the inbox of whoever owns the key. It can't read anything.
--    Same as the live version (trim, 2000 characters, text answers, a log line per call), except the ref (step 1).
--    The log has no user and no policy, so the app can't read it; only the dashboard can.
create table if not exists public.sms_inbox_log (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  result text, key_len integer, key_is_placeholder boolean, sms_len integer, sms_start text
);
alter table public.sms_inbox_log enable row level security;
create or replace function public.add_sms(p_key text, p_sms text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
  v_sms text := btrim(coalesce(p_sms, ''));
  v_key text := btrim(coalesce(p_key, ''));
  v_result text;
begin
  select user_id into v_user from public.inbox_keys
   where key_hash = encode(sha256(convert_to(v_key, 'UTF8')), 'hex');
  if v_user is null then v_result := 'wrong key';
  elsif length(v_sms) < 15 or length(v_sms) > 2000 then v_result := 'not a bank sms';
  else
    insert into public.sms_inbox(user_id, sms, ref) values (v_user, v_sms, public.sms_ref(v_sms))
    on conflict do nothing;                        -- the same SMS twice is kept once (a reversal is not the same SMS)
    v_result := 'ok';
  end if;
  insert into public.sms_inbox_log(result, key_len, key_is_placeholder, sms_len, sms_start)
  values (v_result, length(v_key), v_key ilike 'paste%', length(v_sms), left(v_sms, 40));
  delete from public.sms_inbox_log where at < now() - interval '14 days';
  return v_result;
end;
$$;
revoke all on function public.add_sms(text, text) from public;
grant execute on function public.add_sms(text, text) to anon, authenticated;

-- 3. SMS already in the inbox without a ref: fill it in the same way. Where two rows are the same SMS, only the
--    older one gets the ref (the unique index allows one per direction); the app removes both copies when you save or
--    remove it.
with c as (
  select id, user_id, public.sms_ref(sms) as r, public.sms_dir(sms) as d,
         row_number() over (partition by user_id, public.sms_ref(sms), public.sms_dir(sms) order by received_at, id) as n
    from public.sms_inbox
   where ref is null
)
update public.sms_inbox s
   set ref = c.r
  from c
 where s.id = c.id and c.r is not null and c.n = 1
   and not exists (select 1 from public.sms_inbox o where o.user_id = c.user_id and o.ref = c.r and public.sms_dir(o.sms) = c.d);
