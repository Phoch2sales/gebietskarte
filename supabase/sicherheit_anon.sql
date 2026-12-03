-- P² Sales MultiTool: Funktionen, die nur angemeldete Nutzer brauchen, für Anonyme sperren (Stand 03.12.2026).
-- Darf mehrfach ausgeführt werden. Ändert keine Daten.
-- Rücksetzung: grant execute on function public.<name>(...) to anon;
--
-- Bewusst offen für Anonyme bleiben (Kunden-Links ohne Anmeldung):
--   powertown_confirm_doi, wm_approval_view/confirm/revoke, wm_confirm, wm_revoke_mandate, wm_offers, wm_mandate_version,
--   is_admin / is_active (liefern für Anonyme false). Trigger-Funktionen lassen sich nicht direkt aufrufen.
revoke execute on function public.wm_share_pct(uuid)      from public, anon;
revoke execute on function public.wm_agent_provisions()   from public, anon;
revoke execute on function public.wm_my_orders()          from public, anon;
grant  execute on function public.wm_share_pct(uuid)      to authenticated, service_role;
grant  execute on function public.wm_agent_provisions()   to authenticated, service_role;
grant  execute on function public.wm_my_orders()          to authenticated, service_role;
