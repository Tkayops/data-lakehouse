#!/bin/sh
# Alertmanager for the HDW stack: every Prometheus alert goes by email, grouped per alert, with a "resolved" email.
# The mail server, sender and recipient come from .env (HDW_ALERT_*). On the laptop the default is Mailpit, a local
# mail catcher (http://localhost:8025); real-data mode (compose.realdata.yml) requires real values.
set -eu
umask 077
conf=/tmp/alertmanager.yml
{
  echo "global:"
  echo "  smtp_smarthost: '${HDW_ALERT_SMTP:?HDW_ALERT_SMTP (host:port) is required}'"
  echo "  smtp_from: '${HDW_ALERT_EMAIL_FROM:?HDW_ALERT_EMAIL_FROM is required}'"
  echo "  smtp_require_tls: ${HDW_ALERT_SMTP_REQUIRE_TLS:-true}"
  if [ -n "${HDW_ALERT_SMTP_USER:-}" ]; then
    printf '%s' "${HDW_ALERT_SMTP_PASSWORD:-}" > /tmp/smtp_password   # read from a file, never printed
    echo "  smtp_auth_username: '${HDW_ALERT_SMTP_USER}'"
    echo "  smtp_auth_password_file: /tmp/smtp_password"
  fi
  cat <<YAML
route:
  receiver: on-call
  group_by: [alertname]
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
receivers:
  - name: on-call
    email_configs:
      - to: '${HDW_ALERT_EMAIL_TO:?HDW_ALERT_EMAIL_TO is required}'
        send_resolved: true
        headers:
          Subject: '[HDW {{ .Status | toUpper }}] {{ .CommonLabels.alertname }}'
YAML
} > "$conf"
exec /bin/alertmanager --config.file="$conf" --storage.path=/alertmanager --web.listen-address=:9093
