-- Ten minutes of made-up telemetry, the shapes the collector writes: a failing request with its log line, two
-- Kubernetes events, a Flux error, a gauge, a counter and the count of dropped texts. Local tables: no wait for a
-- Distributed table to pass rows on.
INSERT INTO signoz_traces.signoz_index_v3
  (ts_bucket_start, resource_fingerprint, timestamp, trace_id, span_id, parent_span_id, name, kind, kind_string,
   duration_nano, status_code, status_code_string, has_error, response_status_code, attributes_string,
   attributes_number, resources_string)
SELECT intDiv(toUnixTimestamp(t), 1800) * 1800, 'seed', toDateTime64(t, 9), 'a1b2c3d4e5f60718293a4b5c6d7e8f90',
       span, parent, name, 2, 'Server', ms * 1000000, if(bad, 2, 0), if(bad, 'Error', 'Unset'), bad, code,
       if(bad, map('http.route', '/fail', 'error.type', '500'), map('http.route', '/')),
       map('http.response.status_code', toFloat64(code)),
       map('service.name', 'hello', 'k8s.namespace.name', 'hello', 'k8s.pod.name', 'hello-1')
FROM (SELECT now() - 300 AS t, * FROM values(
  'span String, parent String, name String, ms UInt64, bad UInt8, code String',
  ('00000000000000a1', '', 'GET /', 900, 0, '200'),
  ('00000000000000a2', '00000000000000a1', 'GET /fail', 250, 1, '500')));

INSERT INTO signoz_logs.logs_v2
  (ts_bucket_start, resource_fingerprint, timestamp, observed_timestamp, id, trace_id, span_id, severity_text,
   severity_number, body, attributes_string, resources_string)
SELECT intDiv(toUnixTimestamp(t), 1800) * 1800, 'seed', toUnixTimestamp(t) * 1000000000,
       toUnixTimestamp(t) * 1000000000, toString(generateUUIDv4()), trace, '', level, n, text, attrs, res
FROM (SELECT now() - 290 AS t, * FROM values(
  'trace String, level String, n UInt8, text String, attrs Map(String, String), res Map(String, String)',
  ('a1b2c3d4e5f60718293a4b5c6d7e8f90', 'ERROR', 17, 'request', map('http.route', '/fail', 'error.type', '500'),
   map('service.name', 'hello', 'k8s.namespace.name', 'hello', 'k8s.container.name', 'hello')),
  ('', 'Warning', 13, 'Back-off restarting failed container demo', map('k8s.event.reason', 'BackOff', 'k8s.namespace.name', 'demo'),
   map('kit.source', 'k8s-events', 'k8s.object.kind', 'Pod', 'k8s.object.name', 'demo-1')),
  ('', 'Warning', 13, 'Health check failed after 30s', map('k8s.event.reason', 'HealthCheckFailed', 'k8s.namespace.name', 'flux-system'),
   map('kit.source', 'k8s-events', 'k8s.object.kind', 'Kustomization', 'k8s.object.name', 'postgres')),
  ('', '', 0, '{"level":"error","ts":"x","msg":"Reconciler error","controllerKind":"Kustomization","name":"garage","namespace":"flux-system"}', map(),
   map('k8s.namespace.name', 'flux-system', 'k8s.container.name', 'manager',
       'k8s.deployment.name', 'kustomize-controller'))));

INSERT INTO signoz_metrics.time_series_v4
  (env, temporality, metric_name, type, is_monotonic, fingerprint, unix_milli, labels)
SELECT 'default', temporality, metric, kind, mono, fp, intDiv(toUnixTimestamp(now() - hours * 3600), 3600) * 3600000,
       labels
FROM values('metric String, kind String, temporality String, mono Bool, fp UInt64, labels String',
  ('k8s.pod.memory.usage', 'Gauge', 'Unspecified', false, 1, '{"k8s.namespace.name":"hello","k8s.pod.name":"hello-1"}'),
  ('demo.requests', 'Sum', 'Cumulative', true, 2, '{"k8s.namespace.name":"hello"}'),
  ('kit.telemetry.dropped', 'Sum', 'Delta', true, 3, '{"k8s.namespace.name":"demo","k8s.container.name":"demo"}')) AS series
CROSS JOIN (SELECT arrayJoin([0, 1]) AS hours) AS two;

INSERT INTO signoz_metrics.samples_v4 (env, temporality, metric_name, fingerprint, unix_milli, value)
SELECT 'default', temporality, metric, fp, (toUnixTimestamp(now()) - 60 * n) * 1000,
       multiIf(fp = 1, 1000 + 10 * (9 - n), fp = 2, 100 * (9 - n), 1)
FROM values('metric String, temporality String, fp UInt64', ('k8s.pod.memory.usage', 'Unspecified', 1),
            ('demo.requests', 'Cumulative', 2), ('kit.telemetry.dropped', 'Delta', 3)) AS series
CROSS JOIN (SELECT number AS n FROM numbers(10)) AS minutes;
