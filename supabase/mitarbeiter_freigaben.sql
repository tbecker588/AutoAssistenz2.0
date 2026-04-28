create table if not exists public.mitarbeiter_freigaben (
    email text primary key,
    rolle text not null check (rolle in ('chef', 'verkaeufer')),
    freigabe_code text not null,
    ist_aktiv boolean not null default true,
    erstellt_am timestamptz not null default now(),
    aktualisiert_am timestamptz not null default now()
);

create or replace function public.set_mitarbeiter_freigaben_updated_at()
returns trigger
language plpgsql
as $$
begin
    new.aktualisiert_am = now();
    return new;
end;
$$;

drop trigger if exists mitarbeiter_freigaben_set_updated_at on public.mitarbeiter_freigaben;
create trigger mitarbeiter_freigaben_set_updated_at
before update on public.mitarbeiter_freigaben
for each row
execute function public.set_mitarbeiter_freigaben_updated_at();

alter table public.mitarbeiter_freigaben enable row level security;

drop policy if exists "authenticated users can manage mitarbeiter freigaben" on public.mitarbeiter_freigaben;
create policy "authenticated users can manage mitarbeiter freigaben"
on public.mitarbeiter_freigaben
for all
to authenticated
using (true)
with check (true);

create or replace function public.validiere_mitarbeiter_freigabe(email_input text, code_input text)
returns table(email text, rolle text, freigabe_code text, ist_aktiv boolean)
language sql
security definer
set search_path = public
as $$
    select mf.email, mf.rolle, mf.freigabe_code, mf.ist_aktiv
    from public.mitarbeiter_freigaben mf
    where lower(mf.email) = lower(email_input)
      and upper(mf.freigabe_code) = upper(code_input)
      and mf.ist_aktiv = true
    limit 1;
$$;

grant execute on function public.validiere_mitarbeiter_freigabe(text, text) to anon;
grant execute on function public.validiere_mitarbeiter_freigabe(text, text) to authenticated;
