-- ============================================================
--  cloud.lab · заказы в Telegram (без серверов и Python)
--  Выполните весь файл целиком в Supabase → SQL Editor → Run.
--  Файл можно запускать повторно: он ничего не ломает.
-- ============================================================


-- ── ШАГ 1. Таблица настроек бота ────────────────────────────
-- Ничего не требует, работает всегда.
create table if not exists public.bot_settings (
  id text primary key,
  bot_token text,
  chat_id text,
  admin_ids jsonb not null default '[]'::jsonb,
  admin_base_url text not null default 'https://localdeathhh-dev.github.io/lab/admin.html',
  manager_username text,
  updated_at timestamptz not null default now()
);

alter table public.bot_settings
  add column if not exists admin_ids jsonb not null default '[]'::jsonb;
alter table public.bot_settings
  add column if not exists admin_base_url text not null default 'https://localdeathhh-dev.github.io/lab/admin.html';
alter table public.bot_settings
  add column if not exists manager_username text;

insert into public.bot_settings (id) values ('main')
on conflict (id) do nothing;

alter table public.bot_settings enable row level security;

drop policy if exists bot_settings_admin on public.bot_settings;
create policy bot_settings_admin
  on public.bot_settings for all
  to authenticated
  using (true) with check (true);

grant select, insert, update, delete on public.bot_settings to authenticated;


-- ── ШАГ 2. Расширение pg_net (нужно для отправки из базы) ───
-- Если его нет в проекте — включаем. Ошибка не роняет весь скрипт.
do $$
begin
  execute 'create extension if not exists pg_net';
  raise notice 'pg_net: готово';
exception when others then
  raise notice 'pg_net не включился: %. Включите вручную: Database → Extensions → pg_net.', sqlerrm;
end $$;


-- ── ШАГ 3. HTML-escape ──────────────────────────────────────
create or replace function public.tg_escape(value text)
returns text
language sql
immutable
as $$
  select replace(replace(replace(coalesce(value, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
$$;


-- ── ШАГ 4. Отправка заказа в Telegram ───────────────────────
-- После вставки заказа шлёт сообщение каждому ID из admin_ids.
-- Кнопки «Отдан» / «Отменить» открывают админку сразу на нужном заказе.
create or replace function public.notify_telegram_order()
returns trigger
language plpgsql
security definer
set search_path = public, net, extensions
as $$
declare
  v_token text;
  v_chat text;
  v_base text;
  v_admin_ids jsonb;
  v_text text;
  v_items jsonb;
  v_info jsonb;
  v_customer jsonb;
  v_item jsonb;
  v_line text;
  v_price numeric;
  v_qty numeric;
  v_subtotal numeric := 0;
  v_delivery numeric := 0;
  v_total numeric := 0;
  v_markup jsonb;
  v_manager text;
  v_client text;
  v_phone text;
  v_receipt text;
  v_rc_at timestamptz;
  v_rc_day date;
  v_today date;
  i int;
  n int;
begin
  if coalesce(new.notified, false) then
    return new;
  end if;

  select bot_token, chat_id, coalesce(admin_ids, '[]'::jsonb),
         coalesce(nullif(admin_base_url, ''), 'https://localdeathhh-dev.github.io/lab/admin.html')
    into v_token, v_chat, v_admin_ids, v_base
  from public.bot_settings where id = 'main';

  if coalesce(v_token, '') = '' then
    return new;
  end if;

  if jsonb_array_length(v_admin_ids) = 0 then
    if coalesce(v_chat, '') = '' then
      return new;
    end if;
    v_admin_ids := jsonb_build_array(v_chat);
  end if;

  v_markup := jsonb_build_object(
    'inline_keyboard', jsonb_build_array(
      jsonb_build_array(
        jsonb_build_object('text', '✅ Отдан', 'web_app',
          jsonb_build_object('url', v_base || '?o=' || new.id || '&a=done')),
        jsonb_build_object('text', '❌ Отменить', 'web_app',
          jsonb_build_object('url', v_base || '?o=' || new.id || '&a=cancel'))
      )
    )
  );

  v_customer := coalesce(new.payload->'customer', '{}'::jsonb);
  v_items := coalesce(new.payload->'items', '[]'::jsonb);

  select coalesce(nullif(new.payload->>'manager', ''), manager_username, '')
    into v_manager
  from public.bot_settings where id = 'main';
  v_manager := coalesce(v_manager, '');

  v_info := '[]'::jsonb;
  if coalesce(v_customer->>'name', new.customer_name, '') <> '' then
    v_info := v_info || to_jsonb('👤 ' || public.tg_escape(coalesce(v_customer->>'name', new.customer_name)));
  end if;
  v_phone := regexp_replace(coalesce(v_customer->>'phone', new.phone, ''), '[^0-9]', '', 'g');
  if v_phone = '' then
    v_phone := '—';
  else
    if left(v_phone, 1) = '8' then v_phone := '7' || substr(v_phone, 2); end if;
    if left(v_phone, 1) <> '7' then v_phone := '7' || v_phone; end if;
    v_phone := '+' || v_phone;
  end if;
  v_info := v_info || to_jsonb('📞 ' || public.tg_escape(v_phone));
  if coalesce(v_customer->>'telegram', new.telegram, '') <> '' then
    v_info := v_info || to_jsonb('✈️ ' || public.tg_escape(coalesce(v_customer->>'telegram', new.telegram)));
  end if;
  if coalesce(new.payload->>'comment', '') <> '' then
    v_info := v_info || to_jsonb('💬 ' || public.tg_escape(new.payload->>'comment'));
  end if;
  if v_manager <> '' then
    v_info := v_info || to_jsonb('🧑‍💼 @' || public.tg_escape(ltrim(v_manager, '@')));
  end if;
  if coalesce(new.payload->>'method', '') = 'pickup' then
    v_info := v_info || to_jsonb('📦 Самовывоз' || case when coalesce(new.payload->>'address', '') <> '' then ' — ' || public.tg_escape(new.payload->>'address') else '' end);
  else
    v_info := v_info || to_jsonb('🚚 Доставка' || case when coalesce(new.payload->>'district', '') <> '' then ' — ' || public.tg_escape(new.payload->>'district') else '' end
      || case when coalesce(new.payload->>'address', '') <> '' then ' — ' || public.tg_escape(new.payload->>'address') else '' end);
  end if;
  v_receipt := '';
  v_rc_at := null;
  begin
    v_rc_at := nullif(new.payload->>'receiptAt', '')::timestamptz;
  exception when others then
    v_rc_at := null;
  end;
  v_today := (now() at time zone 'Asia/Yekaterinburg')::date;
  if v_rc_at is not null then
    v_rc_day := (v_rc_at at time zone 'Asia/Yekaterinburg')::date;
    if v_rc_day = v_today then
      v_receipt := to_char(v_rc_at at time zone 'Asia/Yekaterinburg', 'HH24:MI');
    elsif v_rc_day = v_today + 1 then
      v_receipt := 'завтра, ' || to_char(v_rc_at at time zone 'Asia/Yekaterinburg', 'HH24:MI');
    else
      v_receipt := to_char(v_rc_at at time zone 'Asia/Yekaterinburg', 'DD.MM.YYYY, HH24:MI');
    end if;
  else
    v_receipt := regexp_replace(coalesce(new.payload->>'receiptTime', ''), '\s*\(Екатеринбург\)\s*', '', 'g');
  end if;
  if v_receipt <> '' then
    v_info := v_info || to_jsonb('⏰ ' || public.tg_escape(v_receipt));
  end if;

  v_text := '🛒 · <code>' || public.tg_escape(new.id) || '</code>' || E'\n\n' || '📁 · Информация' || E'\n';
  n := jsonb_array_length(v_info);
  for i in 0 .. n - 1 loop
    v_text := v_text || (case when i = n - 1 then '└ ' else '├ ' end) || (v_info->>i) || E'\n';
  end loop;

  v_text := v_text || E'\n🛒 · Содержимое заказа' || E'\n';
  n := jsonb_array_length(v_items);
  if n = 0 then
    v_text := v_text || '└ —' || E'\n';
  end if;
  for i in 0 .. n - 1 loop
    v_item := v_items->i;
    v_price := coalesce(nullif(v_item->>'price', '')::numeric, 0);
    v_qty := greatest(coalesce(nullif(v_item->>'qty', '')::numeric, 1), 1);
    v_subtotal := v_subtotal + v_price * v_qty;
    v_text := v_text || '├ ' || public.tg_escape(coalesce(v_item->>'title', 'Товар'))
      || ' - ' || to_char(round(v_price * v_qty), 'FM999G999G999G999') || '₽' || E'\n';
    if coalesce(v_item->>'variant', '') <> '' then
      v_text := v_text || (case when i = n - 1 then '╵' else '│' end) || '  └ '
        || public.tg_escape(v_item->>'variant') || ' - ' || trim(to_char(v_qty, 'FM999G999G999')) || 'шт.' || E'\n';
    end if;
  end loop;

  v_delivery := coalesce(nullif(new.payload->>'deliveryFee', '')::numeric, nullif(new.payload->>'delivery', '')::numeric, 0);
  v_total := coalesce(nullif(new.payload->>'total', '')::numeric, new.total::numeric, v_subtotal + v_delivery);
  if v_subtotal = 0 then
    v_subtotal := v_total - v_delivery;
  end if;

  v_text := v_text || E'\n💰 · Чек' || E'\n'
    || '├ Товары - ' || to_char(round(v_subtotal), 'FM999G999G999G999') || '₽' || E'\n';
  if v_delivery > 0 then
    v_text := v_text || '├ Доставка - ' || to_char(round(v_delivery), 'FM999G999G999G999') || '₽' || E'\n';
  end if;
  v_text := v_text || '└ Итого - ' || to_char(round(v_total), 'FM999G999G999G999') || '₽';

  for v_chat in select jsonb_array_elements_text(v_admin_ids) loop
    begin
      perform net.http_post(
        url := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
        headers := '{"Content-Type":"application/json"}'::jsonb,
        body := jsonb_build_object(
          'chat_id', v_chat,
          'text', v_text,
          'parse_mode', 'HTML',
          'disable_web_page_preview', true,
          'reply_markup', v_markup
        )
      );
    exception when others then
      raise warning 'notify_telegram_order (%): %', v_chat, sqlerrm;
    end;
  end loop;

  v_client := coalesce(nullif(new.payload->>'clientChatId', ''), nullif(new.payload->'tgUser'->>'id', ''));
  if coalesce(v_client, '') <> '' then
    begin
      perform net.http_post(
        url := 'https://api.telegram.org/bot' || v_token || '/sendMessage',
        headers := '{"Content-Type":"application/json"}'::jsonb,
        body := jsonb_build_object(
          'chat_id', v_client,
          'text',
            '✅ · Заказ <code>' || public.tg_escape(new.id) || '</code> принят' || E'\n\n'
            || 'Мы получили ваш заказ и уже начали обработку.' || E'\n\n'
            || case when v_manager <> ''
                 then 'Если в течение 15 минут никто не ответил — напишите менеджеру напрямую: @' || public.tg_escape(ltrim(v_manager, '@'))
                 else 'Менеджер свяжется с вами в течение 15 минут.' end,
          'parse_mode', 'HTML',
          'disable_web_page_preview', true
        )
      );
    exception when others then
      raise warning 'notify_telegram_customer (%): %', v_client, sqlerrm;
    end;
  end if;

  update public.orders set notified = true where id = new.id;
  return new;
end;
$$;

drop trigger if exists orders_notify_telegram on public.orders;
create trigger orders_notify_telegram
  after insert on public.orders
  for each row execute function public.notify_telegram_order();


-- ── ШАГ 5. Проверка (необязательно) ─────────────────────────
-- Покажет, что настроено. Запустите отдельно, если хотите проверить.
-- select id, admin_ids, admin_base_url,
--        (bot_token is not null) as token_set,
--        (chat_id is not null) as chat_set
--   from public.bot_settings;
