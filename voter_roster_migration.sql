-- =====================================================================
-- Loy Krathong KDS 2026 · ROYAL CONTEST · ยืนยันสิทธิ์โหวตด้วย "ชื่อ-นามสกุล" (voter_roster_migration.sql) — ฉบับเรียบง่าย
--
-- ⚠ ไฟล์นี้ "ลบคะแนนโหวตทั้งหมด" ในตาราง public.votes เพื่อเริ่มนับใหม่ (ดูขั้นตอน 0 — คำสั่งเดียวคือ DELETE FROM public.votes)
--    ไม่ลบ/แก้ข้อมูลผู้เข้าประกวด (contestants), การตั้งค่า, กระทง, ผู้ดูแล หรือรูปภาพ และไม่มีคำสั่ง DROP TABLE / TRUNCATE
--
-- สิ่งที่ไฟล์นี้ทำ
--   1) ตารางรายชื่อผู้มีสิทธิ์โหวต public.voter_roster (ชื่อ-นามสกุลเท่านั้น ไม่มี student_code)
--   0) ลบคะแนนโหวตเดิมทั้งหมด (เริ่มนับใหม่ ไม่เก็บ/ไม่ย้ายคะแนนเดิม)
--   2) ตาราง votes ใช้ voter_id แทน student_code · PRIMARY KEY (voter_id, category) = หนึ่งชื่อ หนึ่งเวที หนึ่งโหวต
--   3) RPC: get_my_votes(p_full_name) และ cast_vote(p_full_name, p_category, p_contestant_id)
--      (ลบรุ่นรหัสนักเรียน/PIN ออก)
--   4) ปิดโหวตเวที NT: ใช้ตาราง contest_category_voting "ที่มีอยู่แล้ว" (ไม่ DROP ไม่สร้างทับ — ถ้าขาดคอลัมน์จะเพิ่ม/เปลี่ยนชื่อโดยเก็บข้อมูลเดิมไว้)
--      + trigger บล็อก INSERT ใน votes + cast_vote ตอบ category_closed
--      ★ ตรวจ/ปรับตารางนี้ทำ "ก่อน" คำสั่งลบคะแนน — ถ้าตรวจไม่ผ่านจะหยุดโดยยังไม่ลบอะไร
--   5) ฟังก์ชันผู้ดูแล: admin_import_voter_roster(text[]), admin_voter_roster_summary()
--
-- ลำดับการรัน: royal_contest_schema.sql → royal_contest_admin_migration.sql → krathong_02_schema.sql
--              → royal_contest_admin_tools.sql → ไฟล์นี้      (ที่รันไปแล้วไม่ต้องรันซ้ำ)
-- วิธีใช้: Supabase Dashboard → SQL Editor → วางทั้งไฟล์ → Run (ทั้งไฟล์เป็นธุรกรรมเดียว; รันซ้ำได้)
-- =====================================================================

do $guard$
begin
  if to_regclass('public.votes') is null or to_regclass('public.contestants') is null
     or to_regclass('public.contest_settings') is null then
    raise exception 'ไม่พบตาราง votes/contestants/contest_settings — กรุณารัน royal_contest_schema.sql ก่อน';
  end if;
  if to_regprocedure('public.is_contest_admin()') is null then
    raise exception 'ไม่พบ public.is_contest_admin() — กรุณารัน royal_contest_admin_migration.sql ก่อน';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'contestants'
         and column_name in ('is_published', 'deleted_at', 'voting_enabled')) < 3 then
    raise exception 'ตาราง contestants ยังไม่มีคอลัมน์ is_published/deleted_at/voting_enabled — กรุณารัน royal_contest_admin_migration.sql ก่อน';
  end if;
  -- ตรวจโครงสร้างเดิมของ votes / contestants ก่อนแก้ไขอะไร
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'votes'
         and column_name in ('category', 'contestant_id', 'created_at')) < 3 then
    raise exception 'โครงสร้างตาราง votes ไม่ตรงที่คาดไว้ (ต้องมี category, contestant_id, created_at) — หยุดการทำงาน';
  end if;
  if (select count(*) from information_schema.columns
       where table_schema = 'public' and table_name = 'contestants'
         and column_name in ('id', 'category', 'number', 'name')) < 4 then
    raise exception 'โครงสร้างตาราง contestants ไม่ตรงที่คาดไว้ — หยุดการทำงาน';
  end if;
  raise notice 'ตรวจโครงสร้างผ่าน · ผู้เข้าประกวด % คน (จะไม่ถูกแตะ) · คะแนนโหวตที่จะถูกลบทั้งหมด % แถว',
    (select count(*) from public.contestants), (select count(*) from public.votes);
end
$guard$;

create schema if not exists contest_private;
revoke all on schema contest_private from public, anon, authenticated;

-- =====================================================================
-- ขั้นตอน A · ตรวจและปรับ public.contest_category_voting (ทำก่อนลบคะแนน)
--   • ไม่มีตาราง → สร้าง · มีอยู่แล้ว → ใช้ตารางเดิม ไม่ DROP ไม่สร้างทับ ไม่ลบแถวใด ๆ
--   • ขาดคอลัมน์ voting_open/category → เปลี่ยนชื่อคอลัมน์เดิมที่ชื่อสื่อความหมายเดียวกัน (ข้อมูลเดิมอยู่ครบ) หรือเพิ่มคอลัมน์ใหม่
--   • บังคับค่า: nn = เปิด, tk = เปิด, nt = ปิด (แถวของเวทีอื่นถ้ามี ไม่แตะ แต่แจ้งใน NOTICE)
--   • ผล: ดูข้อความ NOTICE ตอน Run (แสดงโครงสร้างที่พบและสิ่งที่ปรับ)
-- =====================================================================
do $cv$
declare
  v_kind  "char";
  v_cols  text;
  v_rows  bigint;
  v_n     integer;
  v_src   text;
  v_type  text;
  v_extra text;
  v_other text;
  v_pol   text;
begin
  select c.relkind into v_kind
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
   where n.nspname = 'public' and c.relname = 'contest_category_voting'
     and c.relkind in ('r', 'p', 'v', 'm', 'f');

  if v_kind is null then
    create table public.contest_category_voting (
      category    text        primary key check (category in ('nn', 'nt', 'tk')),
      voting_open boolean     not null default true,
      updated_at  timestamptz not null default now()
    );
    raise notice 'contest_category_voting: ยังไม่มีตาราง จึงสร้างใหม่';

  elsif v_kind not in ('r', 'p') then
    raise exception 'public.contest_category_voting ไม่ใช่ตารางธรรมดา (relkind = %) — หยุดการทำงาน ยังไม่ได้ลบอะไร รันไฟล์ voter_roster_00_inspect_readonly.sql ข้อ 1 แล้วส่งผลมา', v_kind;

  else
    select string_agg(column_name::text || ' ' || data_type::text, ', ' order by ordinal_position) into v_cols
      from information_schema.columns
     where table_schema = 'public' and table_name = 'contest_category_voting';
    execute 'select count(*) from public.contest_category_voting' into v_rows;
    raise notice 'contest_category_voting: พบตารางเดิม · คอลัมน์ = [%] · แถวเดิม % แถว (จะไม่ถูกลบ)', v_cols, v_rows;

    -- ---- คอลัมน์ category ----
    select count(*) into v_n from information_schema.columns
     where table_schema = 'public' and table_name = 'contest_category_voting' and column_name = 'category';
    if v_n = 0 then
      select count(*), min(column_name::text) into v_n, v_src
        from information_schema.columns
       where table_schema = 'public' and table_name = 'contest_category_voting'
         and data_type in ('text', 'character varying', 'character')
         and lower(column_name::text) in ('category', 'cat', 'category_id', 'category_key', 'category_code',
                                          'contest_category', 'stage', 'stage_code');
      if v_n = 1 then
        execute format('alter table public.contest_category_voting rename column %I to category', v_src);
        raise notice 'เปลี่ยนชื่อคอลัมน์ % → category (ข้อมูลเดิมอยู่ครบ)', v_src;
      elsif v_n > 1 then
        raise exception 'ไม่แน่ใจว่าคอลัมน์ไหนคือ category (พบหลายคอลัมน์ที่เข้าข่าย) คอลัมน์ที่มี = [%] — หยุดการทำงาน ยังไม่ได้ลบอะไร ส่งผลไฟล์ตรวจข้อ 2 และ 4 มา', v_cols;
      elsif v_rows = 0 then
        alter table public.contest_category_voting add column category text;
        raise notice 'ตารางว่างและไม่มีคอลัมน์ category จึงเพิ่มคอลัมน์ category';
      else
        raise exception 'ตารางมีข้อมูลแต่ไม่มีคอลัมน์ที่ระบุเวที (category) คอลัมน์ที่มี = [%] — หยุดการทำงาน ยังไม่ได้ลบอะไร ส่งผลไฟล์ตรวจข้อ 2 และ 4 มา', v_cols;
      end if;
    end if;
    select data_type into v_type from information_schema.columns
     where table_schema = 'public' and table_name = 'contest_category_voting' and column_name = 'category';
    if v_type not in ('text', 'character varying', 'character') then
      raise exception 'คอลัมน์ category เป็นชนิด % (ต้องเป็นข้อความ) — หยุดการทำงาน ยังไม่ได้ลบอะไร', v_type;
    end if;

    -- ---- คอลัมน์ voting_open ----
    select count(*) into v_n from information_schema.columns
     where table_schema = 'public' and table_name = 'contest_category_voting' and column_name = 'voting_open';
    if v_n = 0 then
      select count(*), min(column_name::text) into v_n, v_src
        from information_schema.columns
       where table_schema = 'public' and table_name = 'contest_category_voting' and data_type = 'boolean'
         and lower(column_name::text) in ('voting_open', 'is_open', 'open', 'is_voting_open', 'vote_open',
                                          'voting_enabled', 'enabled', 'is_enabled', 'is_active', 'active');
      if v_n = 1 then
        execute format('alter table public.contest_category_voting rename column %I to voting_open', v_src);
        raise notice 'เปลี่ยนชื่อคอลัมน์ % → voting_open (ข้อมูลเดิมอยู่ครบ)', v_src;
      else
        alter table public.contest_category_voting add column voting_open boolean not null default true;
        raise notice 'เพิ่มคอลัมน์ voting_open (ค่าเริ่มต้น true; คอลัมน์เดิมไม่ถูกแตะ)';
      end if;
    else
      select data_type into v_type from information_schema.columns
       where table_schema = 'public' and table_name = 'contest_category_voting' and column_name = 'voting_open';
      if v_type <> 'boolean' then
        if v_type in ('smallint', 'integer', 'bigint', 'numeric') then
          alter table public.contest_category_voting alter column voting_open drop default;
          alter table public.contest_category_voting alter column voting_open type boolean using (voting_open::numeric <> 0);
        elsif v_type in ('text', 'character varying', 'character') then
          alter table public.contest_category_voting alter column voting_open drop default;
          alter table public.contest_category_voting alter column voting_open type boolean
            using (lower(btrim(voting_open::text)) in ('t', 'true', '1', 'y', 'yes', 'on', 'open'));
        else
          raise exception 'คอลัมน์ voting_open เป็นชนิด % ซึ่งแปลงเป็น boolean อัตโนมัติไม่ได้ — หยุดการทำงาน ยังไม่ได้ลบอะไร', v_type;
        end if;
        alter table public.contest_category_voting alter column voting_open set default true;
        raise notice 'แปลงชนิดคอลัมน์ voting_open จาก % เป็น boolean (ค่าเดิมถูกแปลงตามความหมาย)', v_type;
      end if;
    end if;

    -- ---- updated_at (เพิ่มเฉพาะเมื่อยังไม่มี) ----
    alter table public.contest_category_voting add column if not exists updated_at timestamptz not null default now();

    -- ---- คอลัมน์อื่นที่บังคับกรอกและไม่มีค่า default จะทำให้ INSERT ล้ม: แจ้งก่อนลบอะไร ----
    select string_agg(a.attname::text, ', ') into v_extra
      from pg_attribute a
     where a.attrelid = 'public.contest_category_voting'::regclass and a.attnum > 0 and not a.attisdropped
       and a.attnotnull and not a.atthasdef and a.attidentity = '' and a.attgenerated = ''
       and a.attname::text not in ('category', 'voting_open', 'updated_at');
    if v_extra is not null then
      raise exception 'ตารางเดิมมีคอลัมน์ที่บังคับกรอก (NOT NULL) แต่ไม่มีค่า default: [%] — หยุดการทำงาน ยังไม่ได้ลบอะไร ส่งผลไฟล์ตรวจข้อ 2 และ 4 มา', v_extra;
    end if;
  end if;

  -- ---- บังคับค่า: nn/tk เปิด · nt ปิด (UPDATE แถวเดิมก่อน แล้วค่อยเพิ่มเฉพาะแถวที่ยังไม่มี) ----
  begin
    update public.contest_category_voting
       set voting_open = true, updated_at = now()
     where lower(btrim(category::text)) in ('nn', 'tk') and voting_open is distinct from true;
    update public.contest_category_voting
       set voting_open = false, updated_at = now()
     where lower(btrim(category::text)) = 'nt' and voting_open is distinct from false;
    insert into public.contest_category_voting (category, voting_open)
    select k.c, k.o
      from (values ('nn', true), ('tk', true), ('nt', false)) as k(c, o)
     where not exists (select 1 from public.contest_category_voting g where lower(btrim(g.category::text)) = k.c);
  exception
    when check_violation or not_null_violation or foreign_key_violation or unique_violation then
      raise exception 'เขียนค่า nn/tk/nt ลง contest_category_voting ไม่ได้เพราะข้อจำกัดเดิมของตาราง: % — หยุดการทำงาน ยังไม่ได้ลบอะไร รันไฟล์ตรวจข้อ 3 แล้วส่งผลมา', sqlerrm;
  end;

  -- ---- กันแถวเวทีซ้ำ: สร้าง unique index บน category ถ้ายังไม่มี (ถ้ามีแถวซ้ำอยู่จะข้าม ไม่ลบแถวใด) ----
  if not exists (select 1
                   from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = i.indkey[0]
                  where i.indrelid = 'public.contest_category_voting'::regclass
                    and i.indisunique and i.indnatts = 1 and i.indpred is null and a.attname = 'category') then
    begin
      create unique index if not exists contest_category_voting_category_uidx on public.contest_category_voting (category);
    exception when unique_violation then
      raise notice 'มีแถว category ซ้ำกันอยู่ จึงไม่สร้าง unique index (ไม่ลบแถวใด) — ตรวจด้วย select category, count(*) from public.contest_category_voting group by 1';
    end;
  end if;

  -- ---- RLS เปิด + ตัดสิทธิ์เขียนตรงจากเบราว์เซอร์ (สิทธิ์อ่าน/policy เดิมไม่ถูกแตะ) ----
  alter table public.contest_category_voting enable row level security;
  revoke insert, update, delete, truncate, references, trigger on table public.contest_category_voting from anon, authenticated;

  select string_agg(policyname::text || ' [' || cmd::text || ' → ' || array_to_string(roles, ',') || ']', '; ') into v_pol
    from pg_policies where schemaname = 'public' and tablename = 'contest_category_voting';
  if v_pol is not null then
    raise notice 'พบ RLS policy เดิมบน contest_category_voting (ไม่แตะ): %', v_pol;
  end if;

  select string_agg(category::text || '=' || coalesce(voting_open::text, 'null'), ', ') into v_other
    from public.contest_category_voting where lower(btrim(category::text)) not in ('nn', 'nt', 'tk');
  if v_other is not null then
    raise notice 'พบแถวเวทีอื่นนอก nn/nt/tk (ไม่แตะ): %', v_other;
  end if;

  raise notice 'contest_category_voting หลังปรับ: %',
    (select string_agg(category::text || '=' || coalesce(voting_open::text, 'null'), ', ' order by category::text)
       from public.contest_category_voting where lower(btrim(category::text)) in ('nn', 'nt', 'tk'));
end
$cv$;

-- =====================================================================
-- ขั้นตอน 0 ★★★ (ทำหลังตรวจผ่านทั้งหมดแล้ว) คำสั่งนี้ลบคะแนนโหวต "ทั้งหมด" ในตาราง public.votes (เริ่มนับใหม่) — เป็นคำสั่งเดียวที่ลบข้อมูลของงาน (นอกจากนี้มีเพียงการล้างบันทึกตัวนับกรอกชื่อผิดที่เก่ากว่า 1 ชั่วโมง ซึ่งเป็นข้อมูลภายในระบบ)
-- =====================================================================
delete from public.votes;

-- ---------------------------------------------------------------------
-- 1) ทำชื่อให้เป็นรูปแบบเทียบกัน: ตัดอักขระความกว้างศูนย์, NBSP→ช่องว่าง, ยุบช่องว่างซ้ำ, ตัวพิมพ์เล็ก, NFC,
--    ตัดคำนำหน้า (นาย นาง นางสาว น.ส. ด.ช. ด.ญ. เด็กชาย เด็กหญิง Mr/Mrs/Ms/Miss) เฉพาะที่มีช่องว่างหรือจุดต่อท้าย
-- ---------------------------------------------------------------------
create or replace function contest_private.normalize_name(p text)
returns text
language sql
immutable
set search_path = pg_catalog
as $fn$
  select btrim(
           regexp_replace(
             regexp_replace(
               lower(normalize(
                 regexp_replace(
                   regexp_replace(coalesce(p, ''), '[\u200b-\u200d\u2060\ufeff]', '', 'g'),
                   '[\u00a0\u3000]', ' ', 'g'),
                 NFC)),
               '^\s*(นางสาว|นาย|นาง|น\.ส|นส|ด\.ช|ด\.ญ|เด็กชาย|เด็กหญิง|mrs|mr|ms|miss)(\.|\s+)\s*', ''),
             '\s+', ' ', 'g'));
$fn$;
revoke all on function contest_private.normalize_name(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 2) รายชื่อผู้มีสิทธิ์โหวต (name_key คำนวณโดย trigger และต้องไม่ซ้ำกัน)
-- ---------------------------------------------------------------------
create table if not exists public.voter_roster (
  id         bigint generated always as identity primary key,
  full_name  text        not null,
  name_key   text        not null,
  is_active  boolean     not null default true,
  created_at timestamptz not null default now(),
  constraint voter_roster_full_name_len_chk check (char_length(full_name) between 3 and 120),
  constraint voter_roster_name_two_part_chk check (name_key ~ '^[^ ]+ [^ ]+')      -- ต้องมี ชื่อ + นามสกุล
);
-- ถ้าเคยรันไฟล์ฉบับก่อนหน้า (มี student_code) ให้ถอดออก
alter table public.voter_roster drop column if exists student_code;
create unique index if not exists voter_roster_name_key_uidx on public.voter_roster (name_key);

create or replace function contest_private.voter_roster_before_write()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $fn$
begin
  new.full_name := btrim(regexp_replace(normalize(coalesce(new.full_name, ''), NFC), '[\s\u00a0\u3000]+', ' ', 'g'));
  new.name_key  := contest_private.normalize_name(new.full_name);
  return new;
end;
$fn$;
revoke all on function contest_private.voter_roster_before_write() from public, anon, authenticated;

drop trigger if exists voter_roster_before_write on public.voter_roster;
create trigger voter_roster_before_write
  before insert or update of full_name on public.voter_roster
  for each row execute function contest_private.voter_roster_before_write();

alter table public.voter_roster enable row level security;
revoke all on table public.voter_roster from anon, authenticated;

-- ตัวนับการกรอกชื่อไม่พบ (กันไล่เดาชื่อ) — อยู่ใน schema ที่เบราว์เซอร์เข้าไม่ได้
create table if not exists contest_private.name_attempts (
  id           bigint generated always as identity primary key,
  ip           text        not null,
  attempted_at timestamptz not null default now()
);
create index if not exists name_attempts_ip_time_idx on contest_private.name_attempts (ip, attempted_at);
revoke all on table contest_private.name_attempts from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 3) ตาราง votes: ใช้ voter_id · PRIMARY KEY (voter_id, category) กันโหวตซ้ำที่ระดับฐานข้อมูล
--    (ตาราง votes ถูกล้างแล้วในขั้นตอน 0 จึงเพิ่มคอลัมน์ NOT NULL และ PRIMARY KEY ได้)
-- ---------------------------------------------------------------------
do $do$
declare
  v_pk text;
begin
  select c.conname into v_pk from pg_constraint c where c.conrelid = 'public.votes'::regclass and c.contype = 'p';
  if v_pk is not null then
    execute format('alter table public.votes drop constraint %I', v_pk);
  end if;
end
$do$;

drop index if exists public.votes_student_category_uidx;
drop index if exists public.votes_voter_category_uidx;
alter table public.votes drop column if exists student_code;      -- ถอด student_code ออกจากระบบโหวต

alter table public.votes
  add column if not exists voter_id bigint references public.voter_roster (id) on delete restrict;
alter table public.votes alter column voter_id set not null;
alter table public.votes add primary key (voter_id, category);

-- ---------------------------------------------------------------------
-- 4) ปิดโหวตเวที NT (ฐานข้อมูลบล็อกการ INSERT ใน votes) — ตาราง contest_category_voting ถูกตรวจ/ปรับไว้แล้วที่ขั้นตอน A
--    จะเปิดกลับภายหลัง: update public.contest_category_voting set voting_open = true where lower(btrim(category)) = 'nt';
-- ---------------------------------------------------------------------
create or replace function contest_private.votes_category_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $fn$
begin
  if exists (select 1 from public.contest_category_voting g
              where lower(btrim(g.category::text)) = lower(btrim(new.category::text)) and g.voting_open is not true) then
    raise exception 'category_closed';
  end if;
  return new;
end;
$fn$;
revoke all on function contest_private.votes_category_guard() from public, anon, authenticated;

drop trigger if exists votes_category_guard on public.votes;
create trigger votes_category_guard
  before insert on public.votes
  for each row execute function contest_private.votes_category_guard();

-- ---------------------------------------------------------------------
-- 5) ตรวจชื่อ-นามสกุลกับรายชื่อ (ภายใน) — คืน {ok:true, voter_id, full_name} หรือ {ok:false, error}
--    จำกัดการกรอกชื่อไม่พบ: เกิน 40 ครั้ง / 5 นาที ต่อ IP (แก้ค่าได้ด้านล่าง)
-- ---------------------------------------------------------------------
create or replace function contest_private.verify_voter(p_name text)
returns json
language plpgsql
security definer
set search_path = public, contest_private
as $fn$
declare
  c_max_fail constant integer  := 40;
  c_window   constant interval := interval '5 minutes';
  v_key  text;
  v_hdr  json;
  v_ip   text;
  v_fail integer;
  r      public.voter_roster%rowtype;
begin
  v_key := contest_private.normalize_name(left(coalesce(p_name, ''), 300));
  if char_length(v_key) < 3 or char_length(v_key) > 120 or v_key !~ '^[^ ]+ [^ ]+' then
    return json_build_object('ok', false, 'error', 'invalid_name');
  end if;

  begin
    v_hdr := current_setting('request.headers', true)::json;
    v_ip  := coalesce(nullif(btrim(v_hdr->>'cf-connecting-ip'), ''),
                      nullif(btrim(v_hdr->>'x-real-ip'), ''),
                      nullif(btrim(split_part(coalesce(v_hdr->>'x-forwarded-for', ''), ',', 1)), ''));
  exception when others then
    v_ip := null;
  end;
  v_ip := coalesce(v_ip, 'unknown');

  select count(*) into v_fail from contest_private.name_attempts
   where ip = v_ip and attempted_at > now() - c_window;
  if v_fail >= c_max_fail then
    return json_build_object('ok', false, 'error', 'too_many_attempts');
  end if;

  -- FOR UPDATE: คำขอของชื่อเดียวกันที่เข้ามาพร้อมกันจะถูกจัดคิวทีละคำขอ
  select * into r from public.voter_roster where name_key = v_key for update;
  if not found or not r.is_active then
    insert into contest_private.name_attempts (ip) values (v_ip);
    delete from contest_private.name_attempts where attempted_at < now() - interval '1 hour';
    return json_build_object('ok', false, 'error', 'name_not_found');
  end if;

  return json_build_object('ok', true, 'voter_id', r.id, 'full_name', r.full_name);
end;
$fn$;
revoke all on function contest_private.verify_voter(text) from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 6) RPC ที่เบราว์เซอร์เรียกได้
-- ---------------------------------------------------------------------
drop function if exists public.cast_vote(text, text, text, integer);
drop function if exists public.get_my_votes(text, text);

create or replace function public.get_contest_config()
returns json
language sql
stable
security definer
set search_path = public
as $fn$
  select json_build_object(
           'voting_open',     s.voting_open,
           'require_pin',     false,
           'verify_by',       'name',
           'open_categories', coalesce((select json_agg(lower(btrim(g.category::text)) order by lower(btrim(g.category::text)))
                                          from public.contest_category_voting g
                                         where g.voting_open is true), '[]'::json))
    from public.contest_settings s
   where s.id;
$fn$;

create or replace function public.get_my_votes(p_full_name text)
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v    json;
  v_id bigint;
begin
  v := contest_private.verify_voter(p_full_name);
  if (v->>'ok')::boolean is not true then
    return v;
  end if;
  v_id := (v->>'voter_id')::bigint;
  return json_build_object(
    'ok', true,
    'name', v->>'full_name',
    'votes', coalesce((select json_object_agg(vt.category, vt.contestant_id)
                         from public.votes vt where vt.voter_id = v_id), '{}'::json));
end;
$fn$;

create or replace function public.cast_vote(
  p_full_name     text,
  p_category      text,
  p_contestant_id integer)
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_open     boolean;
  v_ver      json;
  v_id       bigint;
  v_enabled  boolean;
  v_n        integer;
  v_mine     json;
begin
  select voting_open into v_open from public.contest_settings where id;
  if not coalesce(v_open, false) then
    return json_build_object('ok', false, 'error', 'voting_closed');
  end if;

  v_ver := contest_private.verify_voter(p_full_name);
  if (v_ver->>'ok')::boolean is not true then
    return v_ver;
  end if;
  v_id := (v_ver->>'voter_id')::bigint;

  -- เวทีที่ปิดโหวต (NT) — ฐานข้อมูลบล็อกซ้ำอีกชั้นด้วย trigger votes_category_guard
  if exists (select 1 from public.contest_category_voting g
              where lower(btrim(g.category::text)) = lower(btrim(p_category)) and g.voting_open is not true) then
    return json_build_object('ok', false, 'error', 'category_closed');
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

  -- เส้นแบ่งความถูกต้อง: PRIMARY KEY (voter_id, category) — แทรกซ้ำไม่ได้แม้มีคำขอพร้อมกัน
  insert into public.votes (voter_id, category, contestant_id)
  values (v_id, p_category, p_contestant_id)
  on conflict (voter_id, category) do nothing;
  get diagnostics v_n = row_count;

  select coalesce(json_object_agg(vt.category, vt.contestant_id), '{}'::json)
    into v_mine from public.votes vt where vt.voter_id = v_id;

  if v_n = 0 then
    return json_build_object('ok', false, 'error', 'already_voted', 'votes', v_mine);
  end if;
  return json_build_object('ok', true, 'votes', v_mine);
end;
$fn$;

-- ---------------------------------------------------------------------
-- 7) ฟังก์ชันผู้ดูแล (ตรวจ is_contest_admin() ในฐานข้อมูลทุกครั้ง)
-- ---------------------------------------------------------------------
create or replace function public.admin_voter_roster_summary()
returns json
language plpgsql
stable
security definer
set search_path = public
as $fn$
begin
  if not public.is_contest_admin() then
    return json_build_object('ok', false, 'error', 'forbidden');
  end if;
  return json_build_object(
    'ok', true,
    'total',    (select count(*) from public.voter_roster),
    'active',   (select count(*) from public.voter_roster where is_active),
    'inactive', (select count(*) from public.voter_roster where not is_active),
    'voted',    (select count(distinct voter_id) from public.votes));
end;
$fn$;

-- นำเข้ารายชื่อ: เพิ่มเฉพาะชื่อใหม่ ไม่แตะชื่อเดิม ไม่แตะ votes ไม่เปิดระบบโหวต
drop function if exists public.admin_import_voter_roster(jsonb);
create or replace function public.admin_import_voter_roster(p_names text[])
returns json
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_ws           constant text    := E' \t\r\n';
  v_max          constant integer := 2000;
  v_received     integer;
  v_valid_unique integer;
  v_invalid      text[];
  v_inserted     integer;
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

  with norm as (
         select s.nm, contest_private.normalize_name(s.nm) as k
           from (select btrim(x, v_ws) as nm from unnest(p_names) as x) s
          where s.nm is not null and s.nm <> ''),
       cls as (
         select nm, k,
                (char_length(nm) between 3 and 120 and char_length(k) between 3 and 120 and k ~ '^[^ ]+ [^ ]+') as ok
           from norm)
  select count(*)::int,
         coalesce(array_agg(distinct left(nm, 40)) filter (where not ok), '{}'::text[]),
         (count(distinct k) filter (where ok))::int
    into v_received, v_invalid, v_valid_unique
    from cls;

  with norm as (
         select s.nm, contest_private.normalize_name(s.nm) as k
           from (select btrim(x, v_ws) as nm from unnest(p_names) as x) s
          where s.nm is not null and s.nm <> ''),
       cls as (
         select nm, k,
                (char_length(nm) between 3 and 120 and char_length(k) between 3 and 120 and k ~ '^[^ ]+ [^ ]+') as ok
           from norm),
       ins as (
         insert into public.voter_roster (full_name)
         select distinct on (c.k) c.nm from cls c where c.ok order by c.k, c.nm
         on conflict do nothing
         returning 1)
  select count(*)::int into v_inserted from ins;

  return json_build_object(
    'ok', true,
    'received',       v_received,
    'valid_unique',   v_valid_unique,
    'inserted',       v_inserted,
    'already_exist',  v_valid_unique - v_inserted,
    'invalid_count',  coalesce(array_length(v_invalid, 1), 0),
    'invalid_sample', to_json(coalesce(v_invalid[1:10], '{}'::text[])));
end;
$fn$;

-- เปิด/ปิดรับโหวตทั้งระบบ (หน้าแอดมินเรียกใช้) — สร้างเฉพาะเมื่อยังไม่มี
do $do$
begin
  if to_regprocedure('public.admin_set_voting_open(boolean)') is null then
    execute $f$
      create function public.admin_set_voting_open(p_open boolean)
      returns json
      language plpgsql
      security definer
      set search_path = public
      as $inner$
      declare
        v_n integer;
      begin
        if not public.is_contest_admin() then
          return json_build_object('ok', false, 'error', 'forbidden');
        end if;
        if p_open is null then
          return json_build_object('ok', false, 'error', 'invalid_flag');
        end if;
        update public.contest_settings set voting_open = p_open where id;
        get diagnostics v_n = row_count;
        if v_n = 0 then
          return json_build_object('ok', false, 'error', 'not_found');
        end if;
        return json_build_object('ok', true, 'voting_open', p_open);
      end;
      $inner$
    $f$;
    execute 'revoke all on function public.admin_set_voting_open(boolean) from public, anon';
    execute 'grant execute on function public.admin_set_voting_open(boolean) to authenticated';
  end if;
end
$do$;

-- ฟังก์ชันนำเข้า/สรุปรหัสนักเรียนรุ่นเก่า ไม่ใช้แล้ว (สรุปเดิมอ้างคอลัมน์ votes.student_code ที่ถอดออก)
drop function if exists public.admin_students_summary();
drop function if exists public.admin_import_students(text[]);

-- ---------------------------------------------------------------------
-- 8) สิทธิ์การเรียกใช้
-- ---------------------------------------------------------------------
revoke all on function public.get_contest_config()                from public;
revoke all on function public.get_my_votes(text)                  from public;
revoke all on function public.cast_vote(text, text, integer)      from public;
grant execute on function public.get_contest_config()             to anon, authenticated;
grant execute on function public.get_my_votes(text)               to anon, authenticated;
grant execute on function public.cast_vote(text, text, integer)   to anon, authenticated;

revoke all on function public.admin_voter_roster_summary()        from public, anon, authenticated;
revoke all on function public.admin_import_voter_roster(text[])   from public, anon, authenticated;
grant execute on function public.admin_voter_roster_summary()     to authenticated;
grant execute on function public.admin_import_voter_roster(text[]) to authenticated;

-- =====================================================================
-- คำสั่งสำหรับผู้ดูแล (SQL Editor)
--   นำเข้ารายชื่อ:  insert into public.voter_roster (full_name) values ('สมชาย ใจดี'), ('สมหญิง รักเรียน') on conflict do nothing;
--                   หรือ Table Editor → voter_roster → Import data from CSV (คอลัมน์ full_name) หรือหน้า /admin/
--   ปิดสิทธิ์รายชื่อ: update public.voter_roster set is_active = false where name_key = contest_private.normalize_name('สมชาย ใจดี');
--   เปิด/ปิดรับโหวต: update public.contest_settings set voting_open = true;   (false = ปิด)
--   ชื่อ-นามสกุลที่ normalize แล้วซ้ำกัน เข้ารายชื่อได้เพียงคนเดียว
--
-- ตรวจผลหลังติดตั้ง (อ่านอย่างเดียว):
--   select * from public.contest_category_voting order by category;       -- nn = true, tk = true, nt = false
--   select conname, contype, pg_get_constraintdef(oid) from pg_constraint where conrelid = 'public.votes'::regclass;  -- ต้องมี PRIMARY KEY (voter_id, category)
--   select p.proname, pg_get_function_identity_arguments(p.oid) args, has_function_privilege('anon', p.oid, 'execute') anon_exec
--     from pg_proc p join pg_namespace n on n.oid = p.pronamespace
--    where n.nspname = 'public' and p.proname in ('cast_vote','get_my_votes','admin_import_voter_roster','admin_voter_roster_summary');
--     -- cast_vote/get_my_votes: anon_exec = true · admin_*: false
-- =====================================================================
