# prometheus

Prometheus (pinned) with node-exporter and cAdvisor, for service, host and container metrics.

- **Service metrics** arrive over OTLP at `http://prometheus:9090/api/v1/otlp`, for example from an
  OpenTelemetry Collector. `service.name` becomes the `job` label.
- **A new series starts at zero.** With `--enable-feature=created-timestamp-zero-ingestion`, Prometheus stores a `0`
  at each pushed counter's and histogram's start time, so the first increment of a process that just started counts
  in `increase()`. The feature also makes scrapes try the protobuf format first. The rules that count failures
  against a small threshold use `increase(…[window] anchored)`, which never extrapolates, so a new series' first
  failure reads as exactly 1.
- **Data directories:** with `PROMETHEUS_DATA_DIR` and `ALERTMANAGER_DATA_DIR` in `.env` empty, the metrics and
  Alertmanager's silences and notification state live in the `prometheus-data` and `alertmanager-data` volumes.
  Set either to a host directory, for example one on a volume of its own, to keep that data there. Each directory
  must exist and be owned by user 65534, which both run as.
- **Host metrics** from node-exporter and **container metrics** from cAdvisor are scraped every
  15 seconds over the service's own network. Nothing else can reach the two exporters.
- **The host's network metrics** count the host's own interfaces and connections, as its `/proc/1/net` does, not the
  exporter's container's. Containers' `veth` interfaces are left out, since cAdvisor reports each container's traffic.
  Connection tracking (`node_nf_conntrack_*`) and `node_network_receive_nohandler_total` aren't reported: the exporter
  can read only its own container's. A `/proc` entry that appears after node-exporter started, such as `/proc/mdstat`,
  is seen once it restarts.
- **Alerts:** the rules in `rules/alerts.yml` (with unit tests in `rules/alerts.test.yml`, run by
  `promtool test rules`) cover a silent service, a target that's down, error rate, latency, event
  loop, disk, memory, CPU, restarting containers, the telemetry pipeline, job queues, Kafka and OpenSearch. Alertmanager emails them over SMTP. The
  recipient and SMTP settings come from `.env` (see `.env.example`), and Alertmanager won't start with
  any of them empty.
- **What to check first:** every rule has a `description` annotation, saying what the alert means and which
  dashboard and signal to check first, and a `runbook_url` annotation holding the anchor of its section in a runbook
  document, for example `#servicesilent`. Alertmanager's email (`alertmanager-email.tmpl`) shows each alert's
  summary, description, labels and start or end time, and links to `ALERTMANAGER_RUNBOOK_BASE_URL` followed by the
  anchor. An annotation that is already an `http(s)` URL is linked as it is. Without the base URL there is no link;
  a base URL that isn't a plain `http(s)` URL stops Alertmanager at start. promtool compares every annotation, so a
  rule's test cases expect its description and anchor too.
- **The telemetry pipeline:** the OpenTelemetry Collector (`otel-collector:8888`), Jaeger (`jaeger:8888`)
  and Prometheus itself are scraped as jobs `otel-collector`, `jaeger` and `prometheus`.
  `TelemetryExportFailing` and `TelemetryRefused` alert after 10 minutes of dropped or refused data. In a
  stack without a Collector or Jaeger, remove its job from `prometheus.yml`, or `ScrapeTargetDown` fires
  for it.
- **One outage, one email:** while `ScrapeTargetDown` fires for job `otel-collector`, Alertmanager inhibits every
  `ServiceSilent`, since the services' metrics come through the Collector. Silent services share one email, which
  waits 2 minutes so the Collector's alert is in place first, and `ScrapeTargetDown` keeps firing 3 minutes after
  a target recovers so the services catch up while still inhibited.
- **Queues:** `QueueJobsFailing`, `QueueBacklogGrowing` and `QueueStuck` read the BullMQ metrics
  `@spalx/telemetry-pkg` reports (`bullmq_queue_jobs`, `bullmq_jobs_processed_total`), with no service named.
  `QueueBacklogGrowing` waits 45 minutes, so a queue that a scheduled job refills every hour doesn't fire it.
- **Logs:** `ErrorLogSpike` reads `log_records_total`, which an OpenTelemetry Collector counts from the services'
  log records by `log_severity`. It fires when a service logs over 20 ERROR and FATAL lines within 10 minutes, and
  over three times as many as in the same 10 minutes a day earlier. With nothing a day earlier, the floor alone
  decides. A stack without the count never fires it.
- **Internal calls:** `InternalCallsFailing` reads `transport_calls_total{action, outcome}`, which
  `@spalx/http-transport-adapter` 1.4.0 and later report for every call a handler receives. The transport answers
  200 even when the handler fails, so `HighErrorRate` can't see these. A stack without the counter never fires it.
- **Backups:** `DatabaseBackupOverdue` fires when `db_backup_last_success_timestamp_seconds`, the Unix time of a
  backup job's last completed backup, is more than 26 hours old. It reads the newest sample from the last 30 days, so
  a job that reports once per backup is enough, and it names no job. A job that has never reported can't alert. A
  stack without such a metric never fires it.
- **Kafka:** a Kafka exporter (`kafka-exporter:9308`) is scraped as job `kafka`. `KafkaConsumerLagGrowing`
  and `KafkaUnavailable` alert on lag that keeps growing and on no broker reached. In a stack without
  Kafka, remove the job from `prometheus.yml`, or `ScrapeTargetDown` fires for it.
- **OpenSearch:** an Elasticsearch exporter beside OpenSearch (`opensearch-exporter:9114`) is scraped as job
  `opensearch`. `OpenSearchClusterRed` and `OpenSearchUnreachable` alert on a red cluster and on one the exporter
  can't reach (the exporter keeps answering, so `ScrapeTargetDown` doesn't). `OpenSearchDiskNearFloodStage` and
  `OpenSearchDiskFloodStage` compare the data disk with the cluster's own high and flood-stage watermarks, or
  OpenSearch's defaults (90% and 95%) for a watermark set in bytes. `OpenSearchHousekeepingFailing` fires when
  `opensearch_housekeeping_last_success_timestamp_seconds`, which the OpenSearch service's housekeeping pushes over
  OTLP after each successful pass, was seen in the last 30 days but not in the last day; a stack that never pushes
  it never fires. In a stack without OpenSearch, remove the job from `prometheus.yml`, or `ScrapeTargetDown` fires
  for it.
- **A stack's own scrape jobs** go in `/etc/prometheus/scrape.d/*.yml`, which `scrape_config_files` reads: mount
  a directory there. Without one, no extra job runs.
- **A stack's own alert rules,** such as those on its business metrics, go in `/etc/prometheus/rules.d/*.yml`, which
  `rule_files` reads besides `rules/alerts.yml`: mount a directory there. Without one, only the rules here load. Keep
  their promtool tests outside that directory, or Prometheus loads them as rules. `PostgresDown`, `PostgresConnectionsNearLimit` and
  `PostgresDatabaseGrowingFast` read a job `postgres` of Postgres exporters labelled with `service`.
- **Heartbeat:** an always-firing `Watchdog` alert is never emailed. With `ALERTMANAGER_HEARTBEAT_URL` and
  `ALERTMANAGER_HEARTBEAT_TOKEN` set, Alertmanager posts it to that URL every minute with the token as a bearer
  token, so an outside check can alert when the posts stop. Without the URL it is dropped.
- **Telegram:** with `ALERTMANAGER_TELEGRAM_BOT_TOKEN` and `ALERTMANAGER_TELEGRAM_CHAT_ID` set, every `critical`
  alert and its resolution are also posted to that chat, as plain text, with the email of the same group (same
  grouping, waits, repeats and inhibition). Warnings are emailed only. Set both or neither; the chat id is a number
  (negative for a group or channel). If Telegram fails, the email still goes.
- **Retention:** 30 days or 10 GB, whichever comes first, on the `prometheus-data` volume.
- **No published port and no UI.** Query it from inside the container:

  ```bash
  docker compose exec prometheus wget -qO- 'http://127.0.0.1:9090/api/v1/query?query=up'
  ```

- **Privileges:** cAdvisor runs privileged and mounts `/var/run`, which reaches the Docker API, so
  keep it off every shared network. Both exporters mount host paths read-only.
- **Health:** Prometheus is healthy once `/-/ready` answers. The exporters are healthy while they
  serve metrics, and Prometheus starts only after both.

Join the `prometheus` container to the network that sends it OTLP, then start it:

```bash
docker compose up -d
```
