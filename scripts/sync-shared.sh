#!/bin/sh
# Kopiert die gemeinsamen Bausteine in jede Powertown-Funktion (Supabase stellt jede Funktion einzeln bereit).
cd "$(dirname "$0")/../supabase/functions" || exit 1
for f in powertown-intake powertown-confirm powertown-upload powertown-cron; do
  cp _shared/mail.ts _shared/pt.ts "$f/"
done
echo "gemeinsame Bausteine kopiert"
