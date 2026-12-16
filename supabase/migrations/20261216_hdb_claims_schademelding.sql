-- 16-12-2026 Schademelding via Dewi (knop "¿Algún problema con tu pedido?" in de verzendbevestiging)
-- Klant opent homedecobali.ai/?m=claim&order=..&t=.. (sleutel uit hdb_order_status_links).
-- n8n HDB · CUSTSERV · Dewi Schademelding (webhook dewi-claim) roept deze RPC's aan met de service-key.

create table if not exists public.hdb_claims (
  id bigserial primary key,
  claim_no text not null unique,
  order_name text not null,
  order_id text,
  lang text not null default 'es',
  customer_email text,
  customer_name text,
  items jsonb not null default '[]'::jsonb,          -- gekozen producten [{product_id,title,handle,image}]
  problem_type text not null default 'damage',       -- damage | other
  description text not null default '',
  transcript jsonb not null default '[]'::jsonb,     -- [{who:'dewi'|'klant', text}]
  photo_paths text[] not null default '{}',          -- storage hdb-claims/<pad>
  status text not null default 'nieuw',              -- nieuw | in_behandeling | afgehandeld
  support_mail_ok boolean,
  customer_mail_ok boolean,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists hdb_claims_order_idx on public.hdb_claims(order_name);
create index if not exists hdb_claims_created_idx on public.hdb_claims(created_at desc);
alter table public.hdb_claims enable row level security;

-- privé-bucket voor de foto's (bewijs voor de claim bij MRW)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('hdb-claims', 'hdb-claims', false, 6291456, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

create or replace function public.hdb__claim_link(p_order_name text, p_token text)
returns hdb_order_status_links language plpgsql security definer set search_path to 'public' as $$
declare n text := hdb__norm_order_name(p_order_name); l hdb_order_status_links;
begin
  if n is null or coalesce(p_token,'') !~ '^[0-9a-f]{36}$' then return null; end if;
  select * into l from hdb_order_status_links where order_name = n and token = p_token and expires_at > now();
  return l;
end $$;

create or replace function public.hdb__mask_email(e text) returns text language sql immutable as $$
  select case when coalesce(e,'') !~ '@' then null
    else left(split_part(e,'@',1),1) || repeat('•', greatest(2, least(6, length(split_part(e,'@',1))-1))) || '@' || split_part(e,'@',2) end
$$;

-- context voor het Dewi-venster: voornaam, taal, producten van de order (geen volledig e-mailadres)
create or replace function public.hdb_claim_context(p_order_name text, p_token text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare l hdb_order_status_links; i hdb_review_invites;
begin
  l := hdb__claim_link(p_order_name, p_token);
  if l.order_name is null then return jsonb_build_object('valid', false); end if;
  select * into i from hdb_review_invites where order_name = l.order_name;
  update hdb_order_status_links set last_used_at = now(), use_count = use_count + 1 where order_name = l.order_name;
  return jsonb_build_object('valid', true, 'order_name', l.order_name, 'order_id', l.order_id,
    'lang', coalesce(i.lang, l.lang, 'es'),
    'first_name', nullif(split_part(coalesce(i.customer_name,''),' ',1),''),
    'email_masked', hdb__mask_email(i.customer_email),
    'items', coalesce(i.items, '[]'::jsonb),
    'claims', (select count(*) from hdb_claims c where c.order_name = l.order_name));
end $$;

-- melding vastleggen; geeft het volledige e-mailadres alleen terug aan n8n (service-key)
create or replace function public.hdb_claim_create(p jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare l hdb_order_status_links; i hdb_review_invites; v_n int; v_no text; v_items jsonb; v_sel jsonb; r hdb_claims;
begin
  l := hdb__claim_link(p->>'order', p->>'t');
  if l.order_name is null then return jsonb_build_object('ok', false, 'error', 'token'); end if;
  if (select count(*) from hdb_claims where order_name = l.order_name and created_at > now() - interval '24 hours') >= 5 then
    return jsonb_build_object('ok', false, 'error', 'limit');
  end if;
  select * into i from hdb_review_invites where order_name = l.order_name;
  v_items := coalesce(i.items, '[]'::jsonb);
  -- alleen producten die echt in de order zitten
  select coalesce(jsonb_agg(x), '[]'::jsonb) into v_sel from jsonb_array_elements(v_items) x
   where x->>'product_id' in (select jsonb_array_elements_text(coalesce(p->'product_ids','[]'::jsonb)));
  if jsonb_array_length(v_sel) = 0 and jsonb_array_length(v_items) = 1 then v_sel := v_items; end if;
  select count(*) + 1 into v_n from hdb_claims where order_name = l.order_name;
  v_no := 'INC-' || coalesce(substring(l.order_name from 'HDB(\d{2})'), to_char(now(),'YY')) || '-'
          || coalesce(substring(l.order_name from '(\d+)$'), '0') || '-' || v_n;
  insert into hdb_claims(claim_no, order_name, order_id, lang, customer_email, customer_name, items, problem_type, description, transcript)
  values (v_no, l.order_name, l.order_id,
          case when p->>'lang' in ('es','pt','en') then p->>'lang' else coalesce(i.lang, l.lang, 'es') end,
          i.customer_email, i.customer_name, v_sel,
          case when p->>'problem_type' = 'other' then 'other' else 'damage' end,
          left(coalesce(p->>'description',''), 4000),
          coalesce(p->'transcript','[]'::jsonb))
  returning * into r;
  return jsonb_build_object('ok', true, 'claim_no', r.claim_no, 'id', r.id, 'order_name', r.order_name, 'order_id', r.order_id,
    'lang', r.lang, 'email', r.customer_email, 'email_masked', hdb__mask_email(r.customer_email), 'name', r.customer_name,
    'first_name', nullif(split_part(coalesce(r.customer_name,''),' ',1),''), 'items', r.items, 'problem_type', r.problem_type,
    'description', r.description, 'transcript', r.transcript, 'created_at', r.created_at);
end $$;

create or replace function public.hdb_claim_finish(p_claim_no text, p_paths text[], p_support_ok boolean, p_customer_ok boolean)
returns jsonb language sql security definer set search_path to 'public' as $$
  update hdb_claims set photo_paths = coalesce(p_paths,'{}'), support_mail_ok = p_support_ok, customer_mail_ok = p_customer_ok, updated_at = now()
   where claim_no = p_claim_no returning jsonb_build_object('ok', true, 'claim_no', claim_no);
$$;

revoke all on function public.hdb__claim_link(text,text), public.hdb_claim_context(text,text), public.hdb_claim_create(jsonb),
  public.hdb_claim_finish(text,text[],boolean,boolean) from public, anon, authenticated;
grant execute on function public.hdb__claim_link(text,text), public.hdb_claim_context(text,text), public.hdb_claim_create(jsonb),
  public.hdb_claim_finish(text,text[],boolean,boolean) to service_role;
