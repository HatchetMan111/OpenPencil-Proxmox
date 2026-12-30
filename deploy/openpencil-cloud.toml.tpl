# OpenPencil Cloud – Konfiguration (Vorlage des Proxmox-Installers).
# Platzhalter (%%…%%) füllt der Installer: PUBLIC_URL, S3_ENDPOINT, ENROLLMENT,
# EMAIL_FROM, SMTP_HOST, SMTP_PORT, SMTP_SECURE.
# Basis: packages/cloud/deploy/self-hosted/openpencil-cloud.toml aus
# https://github.com/open-pencil/open-pencil (Apache-2.0, Copyright 2026 Danila Poyarkov
# and OpenPencil contributors). Alle Einstellungen dokumentiert:
# packages/cloud/deploy/openpencil-cloud.example.toml und
# https://openpencil.dev/cloud/self-hosting/
schema_version = 2

[deployment]
mode = "self-hosted"
public_url = "%%PUBLIC_URL%%"
indexing = "deny"
local_editor = true

[database]

[authentication.enrollment]
mode = "%%ENROLLMENT%%"
notification_emails = []

[authentication.email_password]
enabled = true
sign_up = true
minimum_password_length = 8
maximum_password_length = 128
verification_link_lifetime_minutes = 60
password_reset_link_lifetime_minutes = 60
compromised_password_check = false

[authentication.mfa]
required_for_admins = false
totp = true
recovery_codes = true
trusted_device_lifetime_days = 14

[authentication.passkeys]
enabled = true
rp_name = "OpenPencil Cloud"

[authentication.trusted_proxies]
headers = []
addresses = []

[object_storage]
endpoint = "%%S3_ENDPOINT%%"
region = "us-east-1"
bucket = "openpencil"
force_path_style = true
checksum_verification = "metadata"
maximum_upload_bytes = 1073741824

[collaboration]
maximum_message_bytes = 1048576
maximum_connections_per_room = 1000

[documents]
retention_days = 30
purge_grace_days = 7

[email]
transport = "smtp"
from = "%%EMAIL_FROM%%"

[email.smtp]
host = "%%SMTP_HOST%%"
port = %%SMTP_PORT%%
secure = %%SMTP_SECURE%%

[workers.email]
batch_size = 50
interval_ms = 5000
lease_ms = 300000
maximum_attempts = 5

[workers.cleanup]
enabled = true
batch_size = 100
interval_ms = 60000
lease_ms = 300000

[entitlements]
source = "static"

[entitlements.documents]
maximum_file_bytes = 1073741824
revision_history = true

[entitlements.storage]
maximum_bytes = 1099511627776

[entitlements.sharing]
links = true
guest_view = true
guest_edit = false
guest_presence = true

[entitlements.collaboration]
enabled = true
maximum_participants = 100
