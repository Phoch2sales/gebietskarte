-- P² Wechselmeister: öffentliche Bestellung serverseitig pausieren (Entwurf, erst nach Florians Freigabe ausführen).
-- Wirkung: Nicht angemeldete Besucher können keine Aufträge/Vollmachten mehr anlegen.
-- Angemeldete Admins/Vertreter (Tarifrechner im MultiTool) sind nicht betroffen.
-- Rückgängig: grant execute on function public.wm_create_order(jsonb) to anon;
revoke execute on function public.wm_create_order(jsonb) from public, anon;
grant execute on function public.wm_create_order(jsonb) to authenticated;
