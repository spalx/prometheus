#!/bin/sh
# Alertmanager can't read environment variables in its configuration, so the configuration is written here, from the
# environment, at every start. The SMTP password, the heartbeat token and the Telegram bot token and chat id go to files
# of their own, never into the YAML.
set -eu

for name in ALERTMANAGER_SMTP_SMARTHOST ALERTMANAGER_SMTP_FROM ALERTMANAGER_SMTP_USERNAME \
  ALERTMANAGER_SMTP_PASSWORD ALERTMANAGER_EMAIL_TO; do
  eval "value=\${$name:-}"
  if [ -z "$value" ]; then
    echo "alertmanager: $name is not set in the env file" >&2
    exit 1
  fi
done

HEARTBEAT_URL="${ALERTMANAGER_HEARTBEAT_URL:-}"
if [ -n "$HEARTBEAT_URL" ] && [ -z "${ALERTMANAGER_HEARTBEAT_TOKEN:-}" ]; then
  echo "alertmanager: ALERTMANAGER_HEARTBEAT_TOKEN is not set, but ALERTMANAGER_HEARTBEAT_URL is" >&2
  exit 1
fi

# The rules' runbook_url annotations are anchors in the runbook document at this URL. It is written into a template as it
# is, so it must be a plain http(s) URL.
RUNBOOK_BASE_URL="${ALERTMANAGER_RUNBOOK_BASE_URL:-}"
if [ -n "$RUNBOOK_BASE_URL" ]; then
  case "$RUNBOOK_BASE_URL" in
    http://?* | https://?*) ;;
    *)
      echo "alertmanager: ALERTMANAGER_RUNBOOK_BASE_URL must start with http:// or https://" >&2
      exit 1
      ;;
  esac
  case "$RUNBOOK_BASE_URL" in
    *[[:space:]\'\"\<\>{}\\]*)
      echo "alertmanager: ALERTMANAGER_RUNBOOK_BASE_URL must not hold whitespace, quotes, <, >, {, } or \\" >&2
      exit 1
      ;;
  esac
fi

TELEGRAM_BOT_TOKEN="${ALERTMANAGER_TELEGRAM_BOT_TOKEN:-}"
TELEGRAM_CHAT_ID="${ALERTMANAGER_TELEGRAM_CHAT_ID:-}"
if [ -n "$TELEGRAM_BOT_TOKEN" ] && [ -z "$TELEGRAM_CHAT_ID" ]; then
  echo "alertmanager: ALERTMANAGER_TELEGRAM_CHAT_ID is not set, but ALERTMANAGER_TELEGRAM_BOT_TOKEN is" >&2
  exit 1
fi
if [ -z "$TELEGRAM_BOT_TOKEN" ] && [ -n "$TELEGRAM_CHAT_ID" ]; then
  echo "alertmanager: ALERTMANAGER_TELEGRAM_BOT_TOKEN is not set, but ALERTMANAGER_TELEGRAM_CHAT_ID is" >&2
  exit 1
fi
if [ -n "$TELEGRAM_CHAT_ID" ] && ! printf '%s' "$TELEGRAM_CHAT_ID" | grep -Eqx -- '-?[0-9]+'; then
  echo "alertmanager: ALERTMANAGER_TELEGRAM_CHAT_ID must be a number, such as -1001234567890" >&2
  exit 1
fi

umask 077
printf '%s' "$ALERTMANAGER_SMTP_PASSWORD" > /tmp/smtp-password

# Without a base URL the email has no runbook line. The choice is made here: a template can't test another's output.
mkdir -p /tmp/templates
if [ -n "$RUNBOOK_BASE_URL" ]; then
  printf '{{ define "runbook.base_url" }}%s{{ end }}
{{ define "email.runbook.html" }}{{ template "email.runbook.linked.html" . }}{{ end }}
{{ define "email.runbook.text" }}{{ template "email.runbook.linked.text" . }}{{ end }}
' "$RUNBOOK_BASE_URL" > /tmp/templates/runbook.tmpl
else
  printf '%s\n' '{{ define "runbook.base_url" }}{{ end }}' '{{ define "email.runbook.html" }}{{ end }}' \
    '{{ define "email.runbook.text" }}{{ end }}' > /tmp/templates/runbook.tmpl
fi

# Critical alerts also go to the Telegram chat, when there is one, with the email of the same group. The message is
# plain text: Telegram's HTML mode refuses a summary holding < or &.
EMAIL_CONFIG="    email_configs:
      - to: '${ALERTMANAGER_EMAIL_TO}'
        send_resolved: true
        html: '{{ template \"email.alert.html\" . }}'
        text: '{{ template \"email.alert.text\" . }}'"
if [ -n "$TELEGRAM_BOT_TOKEN" ]; then
  printf '%s' "$TELEGRAM_BOT_TOKEN" > /tmp/telegram-bot-token
  printf '%s' "$TELEGRAM_CHAT_ID" > /tmp/telegram-chat-id
  CRITICAL_RECEIVER=email-and-chat
  CHAT_RECEIVER="  - name: email-and-chat
${EMAIL_CONFIG}
    telegram_configs:
      - bot_token_file: /tmp/telegram-bot-token
        chat_id_file: /tmp/telegram-chat-id
        parse_mode: ''
        send_resolved: true
        message: |-
          {{ template \"__subject\" . }}{{ range .Alerts.Firing }}
          - {{ or .Annotations.summary .Labels.alertname }}{{ end }}{{ if and .Alerts.Firing .Alerts.Resolved }}
          Resolved:{{ end }}{{ range .Alerts.Resolved }}
          - {{ or .Annotations.summary .Labels.alertname }}{{ end }}"
else
  CRITICAL_RECEIVER=email
  CHAT_RECEIVER=""
fi

# The Watchdog alert always fires. With a heartbeat URL it is sent there every minute; without one it is dropped. It is
# never emailed.
if [ -n "$HEARTBEAT_URL" ]; then
  printf '%s' "$ALERTMANAGER_HEARTBEAT_TOKEN" > /tmp/heartbeat-token
  WATCHDOG_RECEIVER=heartbeat
  HEARTBEAT_RECEIVER="  - name: heartbeat
    webhook_configs:
      - url: '${HEARTBEAT_URL}'
        send_resolved: false
        http_config:
          authorization:
            type: Bearer
            credentials_file: /tmp/heartbeat-token"
else
  WATCHDOG_RECEIVER=discard
  HEARTBEAT_RECEIVER=""
fi

cat > /tmp/alertmanager.yml <<YAML
global:
  smtp_smarthost: '${ALERTMANAGER_SMTP_SMARTHOST}'
  smtp_from: '${ALERTMANAGER_SMTP_FROM}'
  smtp_auth_username: '${ALERTMANAGER_SMTP_USERNAME}'
  smtp_auth_password_file: /tmp/smtp-password
  smtp_require_tls: ${ALERTMANAGER_SMTP_REQUIRE_TLS:-true}

templates:
  - /etc/alertmanager/email.tmpl
  - /tmp/templates/runbook.tmpl

route:
  receiver: email
  group_by: [product, alertname, job]
  group_wait: 30s
  group_interval: 5m
  repeat_interval: 4h
  routes:
    - matchers: ['alertname="Watchdog"']
      receiver: ${WATCHDOG_RECEIVER}
      group_wait: 0s
      # Checked every 30 s and resent once 50 s have passed: once a minute. With both at 1m, timing jitter skips
      # every other check and it goes out every 2 minutes; a repeat shorter than the group interval logs a warning.
      group_interval: 30s
      repeat_interval: 50s
    # One email (and chat message) for every silent service. The wait lets the Collector's own alert, which can fire a
    # minute later, be in place to inhibit them. Its child only picks the receiver, keeping this grouping and wait.
    - matchers: ['alertname="ServiceSilent"']
      receiver: email
      group_by: [product, alertname]
      group_wait: 2m
      routes:
        - matchers: ['severity="critical"']
          receiver: ${CRITICAL_RECEIVER}
    - matchers: ['severity="critical"']
      receiver: ${CRITICAL_RECEIVER}

# Every service's metrics pass through the Collector, so while it is down their silence is its outage, not theirs.
# This holds for every product the stack receives, so this inhibit matches across products.
inhibit_rules:
  - source_matchers: ['alertname="ScrapeTargetDown"', 'job="otel-collector"']
    target_matchers: ['alertname="ServiceSilent"']
  # A scraped host that is down also stops sending node metrics; its scrape alert already says so.
  - source_matchers: ['alertname="ScrapeTargetDown"']
    target_matchers: ['alertname="HostSilent"']
    equal: [product, instance]

receivers:
  - name: email
${EMAIL_CONFIG}
  - name: discard
${HEARTBEAT_RECEIVER}
${CHAT_RECEIVER}
YAML

# One Alertmanager, no peers: an empty cluster address turns clustering off, whose gossip queue otherwise fills with
# nothing to send it to and logs "dropping messages" every 15 minutes.
exec /bin/alertmanager --config.file=/tmp/alertmanager.yml --storage.path=/alertmanager --cluster.listen-address= "$@"
