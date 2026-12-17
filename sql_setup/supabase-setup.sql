-- Gift Swap / Gavebytte: Supabase setup
-- Paste all of this into Supabase → SQL Editor → New query → Run.

-- 1) Tables -------------------------------------------------------------
create table if not exists public.gifts (
  id           uuid primary key default gen_random_uuid(),
  owner        text not null check (char_length(trim(owner)) between 1 and 40),
  description  text not null check (char_length(description) between 1 and 300),
  photo_url    text,
  status       text not null default 'available' check (status in ('available','swapped','removed')),
  swapped_with text,
  created_at   timestamptz not null default now()
);

create table if not exists public.offers (
  id              uuid primary key default gen_random_uuid(),
  gift_id         uuid not null references public.gifts(id) on delete cascade,
  from_name       text not null check (char_length(trim(from_name)) between 1 and 40),
  message         text check (char_length(message) <= 300),
  photo_url       text,
  offered_gift_id uuid references public.gifts(id) on delete set null,
  status          text not null default 'pending' check (status in ('pending','accepted','declined','withdrawn')),
  created_at      timestamptz not null default now()
);

create index if not exists offers_gift_idx on public.offers(gift_id);

-- 2) Row-level security (honour system: anyone with the link can read/add) --
-- Newer Supabase projects don't expose new tables automatically, so grant table access
-- explicitly; the policies below still decide which rows and changes are allowed.
grant usage on schema public to anon, authenticated;
grant select, insert, update on public.gifts  to anon, authenticated;
grant select, insert, update on public.offers to anon, authenticated;

alter table public.gifts  enable row level security;
alter table public.offers enable row level security;

drop policy if exists "gifts read"   on public.gifts;
drop policy if exists "gifts insert" on public.gifts;
drop policy if exists "gifts remove" on public.gifts;
create policy "gifts read"   on public.gifts for select to anon, authenticated using (true);
create policy "gifts insert" on public.gifts for insert to anon, authenticated with check (status = 'available' and swapped_with is null);
-- Visitors may only "remove" an available gift; marking as swapped happens in accept_offer() below.
create policy "gifts remove" on public.gifts for update to anon, authenticated using (status = 'available') with check (status = 'removed');

drop policy if exists "offers read"   on public.offers;
drop policy if exists "offers insert" on public.offers;
drop policy if exists "offers close"  on public.offers;
create policy "offers read"   on public.offers for select to anon, authenticated using (true);
create policy "offers insert" on public.offers for insert to anon, authenticated with check (status = 'pending');
-- Visitors may only decline or withdraw a pending offer; accepting happens in accept_offer().
create policy "offers close"  on public.offers for update to anon, authenticated using (status = 'pending') with check (status in ('declined','withdrawn'));

-- 3) Accepting an offer (one atomic step) --------------------------------
create or replace function public.accept_offer(p_offer uuid, p_owner text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  o  public.offers;
  g  public.gifts;
  og public.gifts;
begin
  select * into o from public.offers where id = p_offer for update;
  if not found or o.status <> 'pending' then raise exception 'offer_not_pending'; end if;

  select * into g from public.gifts where id = o.gift_id for update;
  if g.status <> 'available' then raise exception 'gift_not_available'; end if;
  if lower(trim(g.owner)) <> lower(trim(p_owner)) then raise exception 'not_owner'; end if;

  if o.offered_gift_id is not null then
    select * into og from public.gifts where id = o.offered_gift_id for update;
    if not found or og.status <> 'available' then raise exception 'offered_gift_not_available'; end if;
    update public.gifts set status = 'swapped', swapped_with = g.owner where id = og.id;
  end if;

  update public.gifts  set status = 'swapped', swapped_with = o.from_name where id = g.id;
  update public.offers set status = 'accepted' where id = o.id;

  -- Close every other pending offer that involves either gift.
  update public.offers
     set status = 'declined'
   where status = 'pending'
     and id <> o.id
     and (gift_id in (g.id, o.offered_gift_id) or offered_gift_id in (g.id, o.offered_gift_id));
end;
$$;

revoke all on function public.accept_offer(uuid, text) from public;
grant execute on function public.accept_offer(uuid, text) to anon, authenticated;

-- 4) Photo storage --------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('photos', 'photos', true, 3145728, array['image/jpeg'])
on conflict (id) do nothing;

drop policy if exists "photos upload" on storage.objects;
create policy "photos upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'photos');
