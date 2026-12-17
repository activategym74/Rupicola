-- Crear usuarios directamente desde la app (correo + contraseña), sin enviar
-- correos ni depender de la clave service_role en el servidor web.
-- Quien tenga el permiso users.manage en el negocio puede:
--   * crear un usuario con su contraseña inicial y vincularlo con un rol
--   * cambiarle la contraseña a un usuario de su negocio (si la olvida)

create or replace function user_create_with_password(
  p_business uuid, p_email text, p_password text, p_full_name text,
  p_role uuid, p_phone text default null
) returns uuid
language plpgsql security definer set search_path = public, extensions, auth as $$
declare
  v_email text := lower(trim(coalesce(p_email, '')));
  v_user uuid;
  v_member uuid;
  v_new boolean := false;
begin
  perform require_perm(p_business, 'users.manage');
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Correo inválido'; end if;
  if length(trim(coalesce(p_full_name, ''))) < 2 then raise exception 'Escriba el nombre completo'; end if;
  if not exists (select 1 from roles where id = p_role and business_id = p_business) then
    raise exception 'Rol inválido para este negocio';
  end if;

  select id into v_user from auth.users where lower(email) = v_email;
  if v_user is null then
    if length(coalesce(p_password, '')) < 6 then raise exception 'La contraseña debe tener al menos 6 caracteres'; end if;
    v_user := gen_random_uuid();
    v_new := true;
    insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
                            raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
                            confirmation_token, recovery_token, email_change_token_new, email_change)
    values ('00000000-0000-0000-0000-000000000000', v_user, 'authenticated', 'authenticated', v_email,
            crypt(p_password, gen_salt('bf')), now(),
            '{"provider":"email","providers":["email"]}', jsonb_build_object('full_name', trim(p_full_name)),
            now(), now(), '', '', '', '');
    insert into auth.identities (id, user_id, provider_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
    values (gen_random_uuid(), v_user, v_user::text,
            jsonb_build_object('sub', v_user::text, 'email', v_email, 'email_verified', true),
            'email', now(), now(), now());
  end if;
  -- Si el correo ya existía (usuario de otro negocio), se vincula sin tocar su contraseña

  if exists (select 1 from members where business_id = p_business and user_id = v_user) then
    raise exception 'Ese correo ya pertenece a este negocio';
  end if;
  insert into members (business_id, user_id, role_id, full_name, phone)
  values (p_business, v_user, p_role, trim(p_full_name), nullif(trim(coalesce(p_phone, '')), ''))
  returning id into v_member;

  insert into audit_log (business_id, user_id, member_id, entity, entity_id, action, new_data)
  values (p_business, auth.uid(), current_member_id(p_business), 'members', v_member::text, 'create_user',
          jsonb_build_object('email', v_email, 'role_id', p_role, 'nuevo_acceso', v_new));
  return v_member;
end $$;

create or replace function user_set_password(p_member uuid, p_password text)
returns void
language plpgsql security definer set search_path = public, extensions, auth as $$
declare m members%rowtype;
begin
  select * into m from members where id = p_member;
  if not found then raise exception 'Usuario no encontrado'; end if;
  perform require_perm(m.business_id, 'users.manage');
  -- No se puede cambiar la clave de alguien que también trabaja en un negocio que usted no administra
  if exists (select 1 from members x where x.user_id = m.user_id and x.active
             and not has_perm(x.business_id, 'users.manage')) then
    raise exception 'Este usuario pertenece a otro negocio que usted no administra' using errcode = '42501';
  end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'La contraseña debe tener al menos 6 caracteres'; end if;
  update auth.users set encrypted_password = crypt(p_password, gen_salt('bf')), updated_at = now()
  where id = m.user_id;
  insert into audit_log (business_id, user_id, member_id, entity, entity_id, action, new_data)
  values (m.business_id, auth.uid(), current_member_id(m.business_id), 'members', m.id::text, 'set_password', '{}'::jsonb);
end $$;

revoke execute on function user_create_with_password(uuid, text, text, text, uuid, text) from public, anon;
grant execute on function user_create_with_password(uuid, text, text, text, uuid, text) to authenticated;
revoke execute on function user_set_password(uuid, text) from public, anon;
grant execute on function user_set_password(uuid, text) to authenticated;
