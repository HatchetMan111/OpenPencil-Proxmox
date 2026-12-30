#!/bin/sh
# OpenPencil-Operator-Befehl im Container ausführen (liest nur DATABASE_URL):
#   openpencil-admin approve you@example.com   # Konto freigeben (enrollment = approval)
#   openpencil-admin grant you@example.com     # nach dem ersten Login zum Deployment-Admin machen
#   openpencil-admin request you@example.com   # Zugriffsanfrage ohne Mail anlegen
set -eu
cd /opt/openpencil
exec docker compose run --rm --no-deps -T openpencil node server.mjs admin "$@"
