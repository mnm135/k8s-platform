{{- define "orders.labels" -}}
app.kubernetes.io/name: orders
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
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
{{- $driver := .Values.queue.driver }}
{{- if not (has $driver (list "nats" "sqs")) }}
  {{- fail "queue.driver must be nats or sqs" }}
{{- end }}
{{- if and .Values.eventBus (ne $driver "sqs") }}
  {{- fail "eventBus needs queue.driver sqs" }}
{{- end }}
{{- /* A policy rule with an empty list of addresses would allow every address. */}}
{{- if and .Values.externalDatabase.enabled (not .Values.networkPolicy.databaseCIDRs) }}
  {{- fail "networkPolicy.databaseCIDRs is required" }}
{{- end }}
{{- end }}
