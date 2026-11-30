-- =====================================================================
-- Loy Krathong KDS 2026 · ROYAL CONTEST · เปลี่ยนการยืนยันสิทธิ์โหวต
--   จาก "รหัสนักเรียน"  →  "ชื่อ-นามสกุล ที่ผู้ดูแลเพิ่มไว้ในหลังบ้าน"
--
-- ลำดับการรัน (ไฟล์เดิมที่รันไปแล้วไม่ต้องรันซ้ำ):
--   1) royal_contest_schema.sql
--   2) royal_contest_admin_migration.sql
--   3) ... ไฟล์อื่น ๆ ที่เคยรันแล้ว (krathong_02_schema.sql, royal_contest_admin_tools.sql ฯลฯ)
--   4) ไฟล์นี้  (voter_roster_migration.sql)
--
-- วิธีใช้: Supabase Dashboard → SQL Editor → New query → วางทั้งไฟล์ → Run
--   * รันซ้ำได้ ไม่เป็นอันตราย (idempotent)
--   * ไม่ลบตาราง ไม่ลบแถว ไม่รีเซ็ตคะแนน — คะแนนและโหวตเดิมทุกแถวยังอยู่ครบ
--   * ไม่แตะ contestants / contest_settings / krathongs / students
--
-- สิ่งที่ไฟล์นี้ทำ
--   A) สร้างตาราง public.voters  (รายชื่อผู้มีสิทธิ์โหวต; เบราว์เซอร์อ่าน/เขียนตรงไม่ได้)
--   B) ปรับตาราง public.votes ให้เก็บโหวตแบบ "ผูกกับรายชื่อ" (voter_id) ได้ โดยโหวตเดิมที่ผูกกับ
--      student_code ยังอยู่เหมือนเดิม  และยังกันโหวตซ้ำที่ระดับฐานข้อมูลด้วย UNIQUE:
--        - (student_code, category)  สำหรับโหวตเดิม
--        - (voter_id,     category)  สำหรับโหวตใหม่  → 1 รายชื่อ = 1 โหวต ต่อ 1 เวที
--   C) ฟังก์ชันฝั่งผู้โหวต (เรียกได้โดยไม่ต้องล็อกอิน):
--        - get_my_votes_by_name(p_full_name)
--        - cast_vote_by_name(p_full_name, p_category, p_contestant_id)
--      ทั้งสองตัวไม่มีทางคืน "รายชื่อ" ให้ใคร — ตอบได้แค่ "มีสิทธิ์/ไม่มีสิทธิ์" ของชื่อที่ส่งมา
--   D) ฟังก์ชันฝั่งผู้ดูแล (ต้องล็อกอิน + ตรวจ is_contest_admin() ในฐานข้อมูล):
--        - admin_list_voters      ดู/ค้นหา/กรองรายชื่อ + สถานะการใช้สิทธิ์ + ตัวเลขสรุป
--        - admin_add_voters       เพิ่มรายชื่อ (ทีละคนหรือหลายคนพร้อมกัน)
--        - admin_delete_voter     ลบรายชื่อ (ถ้าเคยโหวตแล้ว = ระงับสิทธิ์แทน เพื่อไม่ให้คะแนนหาย)
--        - admin_set_voter_active ระงับ / คืนสิทธิ์
--   E) ปิดทางเข้าเดิม: ถอนสิทธิ์เรียก cast_vote(...) และ get_my_votes(...) แบบรหัสนักเรียนจาก anon/authenticated
--      (ตารางเดิมและข้อมูลเดิมยังอยู่ — ถ้าต้องการกลับไปใช้รหัสนักเรียน ดูหัวข้อ "ย้อนกลับ" ท้ายไฟล์)
--
-- กติกาการจับคู่ชื่อ
--   * ไม่สนตัวพิมพ์เล็ก/ใหญ่ (ภาษาอังกฤษ) และไม่สนช่องว่าง/ช่องว่างซ้ำ/ช่องว่างล่องหน
--     เช่น "สมชาย  ใจดี" = "สมชายใจดี"
--   * สระ/วรรณยุกต์/คำนำหน้า "ต้องตรงตามที่ผู้ดูแลเพิ่มไว้" (นาย/นางสาว/ด.ช. ฯลฯ ถือเป็นส่วนของชื่อ)
--     แนะนำให้เพิ่มชื่อ "ไม่ใส่คำนำหน้า" แล้วบอกนักเรียนให้พิมพ์ชื่อ-นามสกุลเท่านั้น
--   * ชื่อที่ซ้ำกัน (เมื่อตัดช่องว่าง/ตัวพิมพ์แล้ว) เพิ่มได้เพียงรายการเดียว — ถ้ามีนักเรียนชื่อ-นามสกุลเหมือนกันจริง ๆ
--     ให้ต่อท้ายชื่อด้วยเครื่องหมายแยก เช่น "สมชาย ใจดี (ม.4/1)" แล้วบอกนักเรียนคนนั้นให้พิมพ์ตามนั้น
-- =====================================================================

-- ---------------------------------------------------------------------
-- 0) ตรวจของที่ต้องมีอยู่ก่อน ถ้าไม่ครบให้หยุดทันที (ยังไม่เปลี่ยนแปลงอะไรเลย)
-- ---------------------------------------------------------------------
do $guard$
begin
  if to_regclass('public.votes') is null
     or to_regclass('public.contestants') is null
     or to_regclass('public.contest_settings') is null then
    raise exception 'ไม่พบตาราง votes / contestants / contest_settings — กรุณารัน royal_contest_schema.sql ก่อน';
  end if;
  if to_regprocedure('public.is_contest_admin()') is null then
    raise exception 'ไม่พบ public.is_contest_admin() — กรุณารัน royal_contest_admin_migration.sql ก่อน';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'contestants'
         and column_name in ('is_published', 'deleted_at', 'voting_enabled')) < 3 then
    raise exception 'ตาราง contestants ยังไม่มีคอลัมน์ is_published/deleted_at/voting_enabled — กรุณารัน royal_contest_admin_migration.sql ก่อน';
  end if;
end
$guard$;

create schema if not exists contest_private;
revoke all on schema contest_private from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- A) ตารางรายชื่อผู้มีสิทธิ์โหวต
-- ---------------------------------------------------------------------

-- ฟังก์ชันภายใน: แปลงชื่อเป็น "กุญแจเทียบชื่อ" (ตัวพิมพ์เล็ก + ตัดช่องว่างทุกชนิดออก)
-- ใช้ทั้งตอนเพิ่มรายชื่อและตอนตรวจชื่อ เพื่อให้ผลตรงกันเสมอ
create or replace function contest_private.voter_name_key(p text)
returns text
language sql
stable
as $fn$
  select lower(regexp_replace(
           normalize(coalesce(p, ''), NFC),
           '[[:space:]\u00A0\u200B\u200C\u200D\u2060\uFEFF]+', '', 'g'));
$fn$;
revoke all on function contest_private.voter_name_key(text) from public, anon, authenticated;

create table if not exists public.voters (
  id         uuid        primary key default gen_random_uuid(),
  full_name  text        not null
             check (char_length(full_name) between 2 and 120 and full_name = btrim(full_name)),
  name_key   text        not null,                         -- ชื่อแบบตัดช่องว่าง/ตัวพิมพ์ ใช้เทียบและกันชื่อซ้ำ
  is_active  boolean     not null default true,            -- false = ถูกระงับสิทธิ์ (เก็บโหวตเดิมไว้ แต่โหวตเพิ่มไม่ได้)
  created_at timestamptz not null default now(),
  constraint voters_name_key_uniq unique (name_key),
  constraint voters_name_key_len  check (char_length(name_key) >= 2)
);

-- ปิดการเข้าถึงตารางโดยตรง: เปิด RLS + ไม่มี policy + ถอนสิทธิ์ (เบราว์เซอร์ใช้ได้แค่ RPC ด้านล่าง)
alter table public.voters enable row level security;
revoke all on table public.voters from anon, authenticated;

-- ---------------------------------------------------------------------
-- B) ปรับตาราง votes ให้ผูกกับ voters ได้ — โดยไม่ลบ/แก้แถวเดิม
--    ลำดับสำคัญ: สร้างตัวกันซ้ำตัวใหม่ "ก่อน" แล้วค่อยเอา PRIMARY KEY เดิมออก
--    จึงไม่มีช่วงเวลาไหนที่ฐานข้อมูลไม่มีตัวกันโหวตซ้ำ
-- ---------------------------------------------------------------------
do $mig$
declare
  v_pk text;
begin
  alter table public.votes add column if not exists voter_id uuid;

  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.votes'::regclass and conname = 'votes_voter_id_fkey') then
    alter table public.votes
      add constraint votes_voter_id_fkey
      foreign key (voter_id) references public.voters (id) on delete restrict;
  end if;

  -- กันโหวตซ้ำของโหวตเดิม (รหัสนักเรียน + เวที) — เทียบเท่า PRIMARY KEY เดิม
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.votes'::regclass and conname = 'votes_student_category_key') then
    alter table public.votes add constraint votes_student_category_key unique (student_code, category);
  end if;

  -- กันโหวตซ้ำของโหวตใหม่ (รายชื่อ + เวที) — 1 รายชื่อ 1 โหวตต่อ 1 เวที
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.votes'::regclass and conname = 'votes_voter_category_key') then
    alter table public.votes add constraint votes_voter_category_key unique (voter_id, category);
  end if;

  -- เอา PRIMARY KEY เดิม (student_code, category) ออก เพราะโหวตใหม่ไม่มี student_code
  select c.conname into v_pk
    from pg_constraint c
   where c.conrelid = 'public.votes'::regclass and c.contype = 'p';
  if v_pk is not null then
    execute format('alter table public.votes drop constraint %I', v_pk);
  end if;
  alter table public.votes alter column student_code drop not null;

  -- โหวตแต่ละแถวต้องผูกกับ "อย่างใดอย่างหนึ่งเท่านั้น": รหัสนักเรียน (เดิม) หรือรายชื่อ (ใหม่)
  if not exists (select 1 from pg_constraint
                  where conrelid = 'public.votes'::regclass and conname = 'votes_one_voter_chk') then
    alter table public.votes
      add constraint votes_one_voter_chk check (num_nonnulls(student_code, voter_id) = 1);
  end if;
end
$mig$;

-- ---------------------------------------------------------------------
-- C) ฟังก์ชันฝั่งผู้โหวต (anon เรียกได้)
-- ---------------------------------------------------------------------

-- C.1 ตรวจชื่อ + ดูว่าเวทีไหนโหวตไปแล้ว
--     ไม่พบชื่อ / ถูกระงับ → 'not_eligible' (ไม่บอกว่าเป็นกรณีไหน)
create or replace function public.get_my_votes_by_name(p_full_name text)
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_key text := contest_private.voter_name_key(left(coalesce(p_full_name, ''), 300));
  r     public.voters%rowtype;
begin
  if char_length(v_key) < 2 then
    return json_build_object('ok', false, 'error', 'not_eligible');
  end if;

  select * into r from public.voters where name_key = v_key and is_active;
  if not found then
    return json_build_object('ok', false, 'error', 'not_eligible');
  end if;

  return json_build_object(
    'ok', true,
    'name', r.full_name,
    'votes', coalesce((select json_object_agg(v.category, v.contestant_id)
                         from public.votes v where v.voter_id = r.id), '{}'::json));
end;
$fn$;

-- C.2 โหวต — กติกาเดียวกับ cast_vote เดิมทุกข้อ (เปิด/ปิดโหวต, ผู้เข้าประกวดต้องเผยแพร่/ไม่ถูกลบ/เปิดรับโหวต)
--     แต่ยืนยันสิทธิ์ด้วยชื่อ และกันซ้ำด้วย UNIQUE (voter_id, category)
create or replace function public.cast_vote_by_name(
  p_full_name     text,
  p_category      text,
  p_contestant_id integer)
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_key     text := contest_private.voter_name_key(left(coalesce(p_full_name, ''), 300));
  v_open    boolean;
  r         public.voters%rowtype;
  v_enabled boolean;
  v_n       integer;
  v_mine    json;
begin
  select voting_open into v_open from public.contest_settings where id;
  if not coalesce(v_open, false) then
    return json_build_object('ok', false, 'error', 'voting_closed');
  end if;

  if char_length(v_key) < 2 then
    return json_build_object('ok', false, 'error', 'not_eligible');
  end if;

  -- FOR SHARE: ถ้าผู้ดูแลกำลังลบ/ระงับรายชื่อนี้ในจังหวะเดียวกัน คำขอจะเรียงคิวกัน ไม่มีช่องว่างให้โหวตเล็ดลอด
  select * into r from public.voters where name_key = v_key and is_active for share;
  if not found then
    return json_build_object('ok', false, 'error', 'not_eligible');
  end if;

  select c.voting_enabled into v_enabled
    from public.contestants c
   where c.id = p_contestant_id and c.category = p_category
     and c.is_published and c.deleted_at is null
     for share;
  if not found then
    return json_build_object('ok', false, 'error', 'invalid_contestant');
  end if;
  if not v_enabled then
    return json_build_object('ok', false, 'error', 'contestant_closed');
  end if;

  -- เส้นแบ่งความถูกต้อง: UNIQUE (voter_id, category) — แทรกซ้ำไม่ได้ แม้มีคำขอพร้อมกันกี่ตัว
  -- จะมีเพียงตัวเดียวที่แทรกสำเร็จ
  insert into public.votes (voter_id, category, contestant_id)
  values (r.id, p_category, p_contestant_id)
  on conflict (voter_id, category) do nothing;
  get diagnostics v_n = row_count;

  select coalesce(json_object_agg(v.category, v.contestant_id), '{}'::json)
    into v_mine
    from public.votes v
   where v.voter_id = r.id;

  if v_n = 0 then
    return json_build_object('ok', false, 'error', 'already_voted', 'votes', v_mine);
  end if;
  return json_build_object('ok', true, 'votes', v_mine);
end;
$fn$;

-- ---------------------------------------------------------------------
-- D) ฟังก์ชันฝั่งผู้ดูแล (ทุกตัวตรวจ is_contest_admin() ในฐานข้อมูลก่อนทำงาน)
-- ---------------------------------------------------------------------

-- D.1 รายชื่อ (ค้นหา + กรอง + แบ่งหน้า) พร้อมตัวเลขสรุปและสถานะการโหวตรายเวที
--     p_status: 'all' ทั้งหมด | 'unused' ยังไม่ได้โหวตเลย | 'used' โหวตแล้ว (อย่างน้อย 1 เวที) | 'suspended' ถูกระงับ
create or replace function public.admin_list_voters(
  p_search text    default null,
  p_status text    default 'all',
  p_limit  integer default 30,
  p_offset integer default 0)
returns json
language plpgsql
stable
security definer
set search_path = public
as $fn$
declare
  v_limit  integer := least(greatest(coalesce(p_limit, 30), 1), 200);
  v_offset integer := greatest(coalesce(p_offset, 0), 0);
  v_q      text    := contest_private.voter_name_key(left(coalesce(p_search, ''), 200));
  v_like   text;
  v_status text    := coalesce(p_status, 'all');
begin
  if not public.is_contest_admin() then
    return json_build_object('ok', false, 'error', 'forbidden');
  end if;
  if v_status not in ('all', 'unused', 'used', 'suspended') then
    v_status := 'all';
  end if;
  if v_q <> '' then
    v_like := '%' || replace(replace(replace(v_q, '\', '\\'), '%', '\%'), '_', '\_') || '%';
  end if;

  return (
    with base as (
      select v.id, v.full_name, v.is_active, v.created_at,
             coalesce((select array_agg(x.category order by x.category)
                         from public.votes x where x.voter_id = v.id), '{}'::text[]) as cats
        from public.voters v
       where v_like is null or v.name_key like v_like escape '\'
    ),
    filtered as (
      select * from base
       where case v_status
               when 'unused'    then cardinality(cats) = 0 and is_active
               when 'used'      then cardinality(cats) > 0
               when 'suspended' then not is_active
               else true end
    )
    select json_build_object(
      'ok', true,
      'total',     (select count(*) from public.voters),
      'active',    (select count(*) from public.voters where is_active),
      'suspended', (select count(*) from public.voters where not is_active),
      'used',      (select count(distinct v.voter_id) from public.votes v where v.voter_id is not null),
      'matched',   (select count(*) from filtered),
      'items',     coalesce((select json_agg(json_build_object(
                               'id', f.id, 'full_name', f.full_name, 'is_active', f.is_active,
                               'created_at', f.created_at, 'voted', to_json(f.cats))
                             order by f.full_name, f.id)
                       from (select * from filtered order by full_name, id
                              limit v_limit offset v_offset) f), '[]'::json));
  );
end;
$fn$;

-- D.2 เพิ่มรายชื่อ (ทีละคน = ส่งอาร์เรย์ 1 ค่า / หลายคน = ส่งหลายค่า)
--     * เพิ่มเฉพาะชื่อใหม่ — ชื่อที่มีอยู่แล้ว (ตามกติกาจับคู่ชื่อ) ไม่ถูกแตะ ไม่ทำให้สิทธิ์ที่ใช้แล้วกลับมา
--     * คืนเฉพาะตัวเลข (+ ตัวอย่างชื่อที่รูปแบบผิดไม่เกิน 10 ค่า) ไม่คืนรายชื่อทั้งหมด
create or replace function public.admin_add_voters(p_names text[])
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_ws       constant text    := E' \t\r\n';
  v_max      constant integer := 2000;
  v_received integer;
  v_valid_n  integer;
  v_inserted integer;
  v_invalid  text[];
begin
  if not public.is_contest_admin() then
    return json_build_object('ok', false, 'error', 'forbidden');
  end if;
  if p_names is null or coalesce(array_length(p_names, 1), 0) = 0 then
    return json_build_object('ok', false, 'error', 'empty');
  end if;
  if array_length(p_names, 1) > v_max then
    return json_build_object('ok', false, 'error', 'too_many', 'max', v_max);
  end if;

  with parsed as (
    select s.n as full_name,
           k.key as name_key,
           (char_length(s.n) between 2 and 120
            and s.n !~ '[[:cntrl:]]'
            and char_length(k.key) >= 2) as ok
      from (select btrim(regexp_replace(
                      regexp_replace(btrim(left(x, 400), v_ws), '[\u200B\u2060\uFEFF]', '', 'g'),
                      '[[:space:]]+', ' ', 'g')) as n
              from unnest(p_names) as x) s
     cross join lateral (select contest_private.voter_name_key(s.n) as key) k
     where s.n is not null and s.n <> ''
  ),
  ins as (
    insert into public.voters (full_name, name_key)
    select distinct on (name_key) full_name, name_key
      from parsed
     where ok
     order by name_key, full_name
    on conflict (name_key) do nothing
    returning 1
  )
  select (select count(*) from parsed),
         (select count(distinct name_key) from parsed where ok),
         (select count(*) from ins),
         (select coalesce(array_agg(distinct left(full_name, 40)) filter (where not ok), '{}'::text[])
            from parsed)
    into v_received, v_valid_n, v_inserted, v_invalid;

  return json_build_object(
    'ok', true,
    'received',       v_received,                       -- ชื่อที่ไม่ว่างทั้งหมดที่ส่งมา
    'valid_unique',   v_valid_n,                        -- ชื่อถูกรูปแบบ (ไม่ซ้ำกันเอง)
    'inserted',       v_inserted,                       -- เพิ่มใหม่จริง
    'already_exist',  v_valid_n - v_inserted,           -- มีในระบบอยู่แล้ว (ไม่แก้ไข)
    'invalid_count',  coalesce(array_length(v_invalid, 1), 0),
    'invalid_sample', to_json(coalesce(v_invalid[1:10], '{}'::text[])));
end;
$fn$;

-- D.3 ลบรายชื่อ
--     * ยังไม่เคยโหวต → ลบออกจริง
--     * เคยโหวตแล้ว   → "ระงับสิทธิ์" แทน (is_active = false): โหวตเดิมและคะแนนอยู่ครบ แต่โหวตเพิ่มไม่ได้
--                       และชื่อนี้ยังอยู่ในตาราง จึงเพิ่มซ้ำเพื่อโหวตอีกรอบไม่ได้
create or replace function public.admin_delete_voter(p_id uuid)
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  r public.voters%rowtype;
  n integer;
begin
  if not public.is_contest_admin() then
    return json_build_object('ok', false, 'error', 'forbidden');
  end if;
  select * into r from public.voters where id = p_id for update;
  if not found then
    return json_build_object('ok', false, 'error', 'not_found');
  end if;
  select count(*)::int into n from public.votes where voter_id = p_id;
  if n > 0 then
    update public.voters set is_active = false where id = p_id;
    return json_build_object('ok', true, 'action', 'suspended', 'votes', n);
  end if;
  delete from public.voters where id = p_id;
  return json_build_object('ok', true, 'action', 'deleted', 'votes', 0);
end;
$fn$;

-- D.4 ระงับ / คืนสิทธิ์
create or replace function public.admin_set_voter_active(p_id uuid, p_active boolean)
returns json
language plpgsql
security definer
set search_path = public
as $fn$
begin
  if not public.is_contest_admin() then
    return json_build_object('ok', false, 'error', 'forbidden');
  end if;
  if p_active is null then
    return json_build_object('ok', false, 'error', 'invalid_flag');
  end if;
  update public.voters set is_active = p_active where id = p_id;
  if not found then
    return json_build_object('ok', false, 'error', 'not_found');
  end if;
  return json_build_object('ok', true, 'is_active', p_active);
end;
$fn$;

-- ---------------------------------------------------------------------
-- E) สิทธิ์การเรียกใช้
-- ---------------------------------------------------------------------
revoke all on function public.get_my_votes_by_name(text)                      from public, anon, authenticated;
revoke all on function public.cast_vote_by_name(text, text, integer)          from public, anon, authenticated;
grant execute on function public.get_my_votes_by_name(text)                   to anon, authenticated;
grant execute on function public.cast_vote_by_name(text, text, integer)       to anon, authenticated;

revoke all on function public.admin_list_voters(text, text, integer, integer) from public, anon, authenticated;
revoke all on function public.admin_add_voters(text[])                        from public, anon, authenticated;
revoke all on function public.admin_delete_voter(uuid)                        from public, anon, authenticated;
revoke all on function public.admin_set_voter_active(uuid, boolean)           from public, anon, authenticated;
grant execute on function public.admin_list_voters(text, text, integer, integer) to authenticated;
grant execute on function public.admin_add_voters(text[])                        to authenticated;
grant execute on function public.admin_delete_voter(uuid)                        to authenticated;
grant execute on function public.admin_set_voter_active(uuid, boolean)           to authenticated;

-- ปิดทางโหวตแบบรหัสนักเรียนเดิม (ฟังก์ชันและข้อมูลยังอยู่ แค่เบราว์เซอร์เรียกไม่ได้แล้ว)
-- วนปิดทุกเวอร์ชัน (overload) ของ cast_vote / get_my_votes ในสคีมา public
do $close$
declare
  f record;
begin
  for f in
    select p.oid::regprocedure as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('cast_vote', 'get_my_votes')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
  end loop;
end
$close$;

-- =====================================================================
-- หลังรันเสร็จ — ตรวจผลเบื้องต้น (ไม่แก้ข้อมูล)
-- =====================================================================
--   -- จำนวนโหวตเดิมต้องเท่าเดิมทุกประการ (เทียบกับก่อนรัน):
--   select count(*) as total_votes, count(student_code) as old_style_votes, count(voter_id) as new_style_votes from public.votes;
--   -- คะแนนรวมต่อผู้เข้าประกวด (ต้องตรงกับก่อนรัน):
--   select c.category, c.number, c.name, count(v.*) as votes
--     from public.contestants c left join public.votes v on v.contestant_id = c.id
--    group by c.category, c.number, c.name order by c.category, c.number;
--
-- =====================================================================
-- (ทางเลือก) เพิ่มรายชื่อด้วย SQL โดยตรง — ปกติใช้หน้า /admin/ ได้เลย ไม่ต้องใช้ข้อนี้
-- =====================================================================
--   insert into public.voters (full_name, name_key)
--   select n, contest_private.voter_name_key(n) from unnest(array['สมชาย ใจดี','สมหญิง รักเรียน']) as n
--   on conflict (name_key) do nothing;
--
-- =====================================================================
-- ย้อนกลับ (เฉพาะกรณีต้องการกลับไปใช้รหัสนักเรียน — ไม่ลบข้อมูลใด ๆ)
-- =====================================================================
--   grant execute on function public.cast_vote(text, text, text, integer) to anon, authenticated;
--   grant execute on function public.get_my_votes(text, text)             to anon, authenticated;
--   (แล้วนำ index.html และ admin/index.html เวอร์ชันเดิมกลับมาใช้)
--   โหวตที่ทำไปแล้วแบบใช้ชื่อ (voter_id) จะยังอยู่ในตาราง votes และยังนับคะแนนตามปกติ
-- =====================================================================
