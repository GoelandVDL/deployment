{{- define "goeland.labels" -}}
app.kubernetes.io/name: goeland
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/part-of: goeland-poc
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "goeland.selector" -}}
app.kubernetes.io/name: goeland
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
