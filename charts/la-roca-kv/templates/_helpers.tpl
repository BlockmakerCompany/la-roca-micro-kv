{{- define "la-roca-kv.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "la-roca-kv.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "la-roca-kv.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
app.kubernetes.io/name: {{ include "la-roca-kv.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "la-roca-kv.selectorLabels" -}}
app.kubernetes.io/name: {{ include "la-roca-kv.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "la-roca-kv.gridEnabled" -}}
{{- if and .Values.concrete.enabled .Values.concrete.grid.enabled -}}true{{- else -}}false{{- end -}}
{{- end -}}

{{- define "la-roca-kv.shardMask" -}}
{{- if .Values.concrete.grid.shardMasks -}}
{{- join "|" .Values.concrete.grid.shardMasks -}}
{{- else -}}
auto
{{- end -}}
{{- end -}}
