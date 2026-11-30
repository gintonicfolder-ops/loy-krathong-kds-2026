-- =====================================================================
-- Loy Krathong KDS 2026 · ROYAL CONTEST · ยกเลิกเวที "นางนพมาศจำแลง" (รหัสเวที nt)
--
-- ลำดับการรัน: ต้องรัน voter_roster_migration.sql ก่อน แล้วจึงรันไฟล์นี้
-- วิธีใช้: Supabase Dashboard → SQL Editor → วางทั้งไฟล์ → Run   (รันซ้ำได้ ไม่เป็นอันตราย)
--
-- หลักการ: "ปิดใช้งาน/ซ่อน" เท่านั้น — ไม่ลบแถวใดเลย
--   * โหวตและคะแนนของเวที nt ทุกแถวยังอยู่ในตาราง votes ครบ
--   * ผู้เข้าประกวดเวที nt ยังอยู่ในตาราง contestants (แค่ตั้งเป็น "ไม่เผยแพร่ + ปิดรับโหวต")
--   * ไม่แตะเวที nn / tk และไม่แตะ contest_settings (สวิตช์เปิด/ปิดโหวตรวม)
--
-- สิ่งที่ไฟล์นี้ทำ
--   1) สร้างตาราง public.contest_stages (สถานะเปิด/ปิดรายเวที) แล้วตั้ง nt = ปิด
--   2) ตั้งผู้เข้าประกวดเวที nt เป็น is_published = false, voting_enabled = false
--      (จดรายชื่อที่เคยเผยแพร่ไว้ใน contest_stages.prev_published_ids เพื่อกู้คืนได้)
--      → หน้าเว็บ (get_contestants) และหน้าคะแนน (get_results) จะไม่เห็นเวทีนี้อีก
--   3) cast_vote_by_name: ปฏิเสธการโหวตเวทีที่ปิด (error = stage_closed) ที่ระดับฐานข้อมูล
--      แม้มีคนเรียกฟังก์ชันตรง ๆ หรือมีผู้เข้าประกวดถูกเผยแพร่กลับมาโดยพลาดก็โหวตไม่ได้
--   4) get_my_votes_by_name / admin_list_voters: ไม่นับโหวตของเวทีที่ปิด ในสถานะ "โหวตแล้ว n เวที" และตัวเลขสรุป
--      (โหวตเดิมยังอยู่ในตาราง แค่ไม่ถูกนับในหน้าสถานะ)
-- =====================================================================

do $guard$
begin
  if to_regclass('public.votes') is null or to_regclass('public.contestants') is null
     or to_regclass('public.voters') is null then
    raise exception 'ไม่พบตาราง votes / contestants / voters — กรุณารัน voter_roster_migration.sql ก่อน';
  end if;
  if to_regprocedure('public.cast_vote_by_name(text,text,integer)') is null
     or to_regprocedure('public.get_my_votes_by_name(text)') is null
     or to_regprocedure('public.admin_list_voters(text,text,integer,integer)') is null then
    raise exception 'ไม่พบฟังก์ชันของระบบโหวตด้วยชื่อ — กรุณารัน voter_roster_migration.sql ก่อน';
  end if;
end
$guard$;

-- 1) สถานะรายเวที (เบราว์เซอร์อ่าน/เขียนตรงไม่ได้)
create table if not exists public.contest_stages (
  category           text        primary key check (category in ('nn', 'nt', 'tk')),
  is_active          boolean     not null default true,
  disabled_at        timestamptz,
  prev_published_ids integer[]
);
alter table public.contest_stages enable row level security;
revoke all on table public.contest_stages from anon, authenticated;

insert into public.contest_stages (category) values ('nn'), ('nt'), ('tk')
on conflict (category) do nothing;

-- 2) ปิดเวที nt (ทำเฉพาะครั้งแรกที่ยังเปิดอยู่ — รันซ้ำจะไม่ทับรายการที่จดไว้)
do $off$
declare
  v_ids integer[];
begin
  if exists (select 1 from public.contest_stages where category = 'nt' and is_active) then
    select coalesce(array_agg(id order by id), '{}'::integer[]) into v_ids
      from public.contestants
     where category = 'nt' and is_published and deleted_at is null;

    update public.contest_stages
       set is_active = false, disabled_at = now(), prev_published_ids = v_ids
     where category = 'nt';

    update public.contestants
       set is_published = false, voting_enabled = false, updated_at = now()
     where category = 'nt';
  end if;
end
$off$;

-- 3-4) ฟังก์ชันที่ปรับให้รู้จักเวทีที่ปิด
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
                         from public.votes v where v.voter_id = r.id
                          and not exists (select 1 from public.contest_stages s2 where s2.category = v.category and not s2.is_active)), '{}'::json));
end;
$fn$;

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

  -- เวทีที่ถูกยกเลิก (contest_stages.is_active = false) ไม่รับโหวตเด็ดขาด ไม่ว่าผู้เข้าประกวดจะถูกเผยแพร่อีกครั้งหรือไม่
  if exists (select 1 from public.contest_stages s where s.category = p_category and not s.is_active) then
    return json_build_object('ok', false, 'error', 'stage_closed');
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
   where v.voter_id = r.id
     and not exists (select 1 from public.contest_stages s2 where s2.category = v.category and not s2.is_active);

  if v_n = 0 then
    return json_build_object('ok', false, 'error', 'already_voted', 'votes', v_mine);
  end if;
  return json_build_object('ok', true, 'votes', v_mine);
end;
$fn$;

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
                         from public.votes x where x.voter_id = v.id
                            and not exists (select 1 from public.contest_stages s2 where s2.category = x.category and not s2.is_active)), '{}'::text[]) as cats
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
      'used',      (select count(distinct v.voter_id) from public.votes v where v.voter_id is not null
                          and not exists (select 1 from public.contest_stages s2 where s2.category = v.category and not s2.is_active)),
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

-- =====================================================================
-- ตรวจผลหลังรัน (ไม่แก้ข้อมูล)
-- =====================================================================
--   -- โหวต/ผู้เข้าประกวดของ nt ต้องยังอยู่ครบ (จำนวนต้องเท่าก่อนรัน):
--   select category, count(*) from public.votes group by category order by 1;
--   select category, count(*) filter (where is_published) as published, count(*) as total from public.contestants group by category order by 1;
--   select * from public.contest_stages order by category;
--
-- =====================================================================
-- เปิดเวที nt กลับมา (ถ้าเปลี่ยนใจ — รันใน SQL Editor เท่านั้น)
-- =====================================================================
--   update public.contestants c
--      set is_published = true, voting_enabled = true, updated_at = now()
--     from public.contest_stages s
--    where s.category = 'nt' and c.id = any (s.prev_published_ids) and c.deleted_at is null;
--   update public.contest_stages set is_active = true, disabled_at = null, prev_published_ids = null where category = 'nt';
--   (แล้วนำ index.html / admin/index.html เวอร์ชันก่อนยกเลิกเวทีกลับมาใช้ เพื่อให้เวทีกลับมาแสดง)
-- =====================================================================
