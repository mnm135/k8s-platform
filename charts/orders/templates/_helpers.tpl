{{- define "orders.labels" -}}
app.kubernetes.io/name: orders
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ regexReplaceAll "[^A-Za-z0-9_.-]" (.Values.image.tag | toString) "-" | trunc 63 | trimAll "-_." | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "orders.image" -}}
{{ .Values.image.repository }}:{{ required "image.tag is required" .Values.image.tag }}
{{- end }}

{{- define "orders.selector" -}}
app.kubernetes.io/name: orders
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* Name of the CloudNativePG cluster; the operator (or External Secrets) creates the Secret "<name>-app". */}}
{{- define "orders.dbName" -}}
{{ .Release.Name }}-db
{{- end }}

{{/* JetStream stream of this release; defaults to the namespace, one stream per environment. */}}
{{- define "orders.natsStream" -}}
{{ .Values.nats.stream | default .Release.Namespace }}
{{- end }}

{{/* NATS account of this release; defaults to the namespace, one account per environment. */}}
{{- define "orders.natsAccount" -}}
{{ .Values.nats.account | default .Release.Namespace }}
{{- end }}

{{/* Mounted as a file, so that the app reads a rotated password without a restart. */}}
{{- define "orders.dbVolume" -}}
- name: database
  {{- if .root.Values.externalDatabase.enabled }}
  projected:
    sources:
      - secret:
          name: {{ include "orders.dbName" .root }}-{{ .user }}
      - configMap:
          name: {{ include "orders.dbName" .root }}-ca
  {{- else }}
  secret:
    secretName: {{ include "orders.dbName" .root }}-{{ .user }}
  {{- end }}
{{- end }}

{{- define "orders.podSecurityContext" -}}
runAsNonRoot: true
seccompProfile: { type: RuntimeDefault }
{{- end }}

{{- define "orders.securityContext" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities: { drop: [ALL] }
{{- end }}

{{- define "orders.validate" -}}
{{- /* A policy rule with an empty list of addresses would allow every address. */}}
{{- $np := .Values.networkPolicy }}
{{- if and $np.enabled .Values.externalDatabase.enabled (not $np.database.cidrs) }}{{ fail "networkPolicy.database.cidrs is required" }}{{ end }}
{{- if and $np.enabled (eq .Values.queue.driver "sqs") (not $np.sqs.cidrs) }}{{ fail "networkPolicy.sqs.cidrs is required" }}{{ end }}
{{- if not (has .Values.queue.driver (list "nats" "sqs")) }}{{ fail "queue.driver must be nats or sqs" }}{{ end }}
{{- if and .Values.events.bus (ne .Values.queue.driver "sqs") }}{{ fail "events.bus needs queue.driver sqs" }}{{ end }}
{{- end }}
