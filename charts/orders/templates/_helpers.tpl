{{- define "orders.labels" -}}
app.kubernetes.io/name: orders
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "orders.selector" -}}
app.kubernetes.io/name: orders
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* Name of the CloudNativePG cluster; the operator creates the Secret "<name>-app". */}}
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
