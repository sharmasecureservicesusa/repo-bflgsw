{{/* Expand the name of the chart. */}}
{{- define "plexkubedev.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
Truncated to 63 characters (DNS label limit for most resources).
*/}}
{{- define "plexkubedev.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/* Chart name and version as used by the chart label. */}}
{{- define "plexkubedev.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Common labels. */}}
{{- define "plexkubedev.labels" -}}
helm.sh/chart: {{ include "plexkubedev.chart" . }}
{{ include "plexkubedev.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/* Selector labels. */}}
{{- define "plexkubedev.selectorLabels" -}}
app.kubernetes.io/name: {{ include "plexkubedev.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Service account name: when created, the release fullname (or an explicit
name); when not created, fall back to "default" or an explicit name.
*/}}
{{- define "plexkubedev.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "plexkubedev.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Name of the Kubernetes Secret holding the Mega S4 credentials. Either an
existing secret supplied via s4.existingSecret or a chart-managed secret.
*/}}
{{- define "plexkubedev.s4SecretName" -}}
{{- default (printf "%s-s4" (include "plexkubedev.fullname" .)) .Values.s4.existingSecret }}
{{- end }}

{{/*
Name of the Kubernetes Secret holding the Teldrive credentials/config
(POSTGRES_PASSWORD, TELEDRIVE_DATABASE_URL, TELDRIVE_TELEGRAM_APP_ID,
TELDRIVE_TELEGRAM_APP_HASH, TELDRIVE_SECURITY_SIGNING_KEY,
TELDRIVE_SECURITY_DATA_KEY, TELEDRIVE_API_KEY).
*/}}
{{- define "plexkubedev.teldriveSecretName" -}}
{{- default (printf "%s-teldrive" (include "plexkubedev.fullname" .)) .Values.teldrive.existingSecret }}
{{- end }}

{{/* Claim name for the Teldrive PostgreSQL PVC (or an existing claim). */}}
{{- define "plexkubedev.teldriveDbClaimName" -}}
{{- default (printf "%s-teldrive-db" (include "plexkubedev.fullname" .)) .Values.teldrive.postgres.existingClaim }}
{{- end }}

{{/* Claim name for the SSD cache PVC (or an existing claim). */}}
{{- define "plexkubedev.cacheClaimName" -}}
{{- default (printf "%s-cache" (include "plexkubedev.fullname" .)) .Values.persistence.cache.existingClaim }}
{{- end }}

{{/* Claim name for the Plex config PVC (or an existing claim). */}}
{{- define "plexkubedev.configClaimName" -}}
{{- default (printf "%s-config" (include "plexkubedev.fullname" .)) .Values.persistence.config.existingClaim }}
{{- end }}

{{/* ConfigMap holding the wait-for-media script mounted into the plex container. */}}
{{- define "plexkubedev.scriptsName" -}}
{{- printf "%s-scripts" (include "plexkubedev.fullname" .) }}
{{- end }}

{{/*
Plex container resources: base resources with the GPU vendor resource
(nvidia.com/gpu or gpu.intel.com/i915) merged into requests AND limits when
gpu.enabled=true. Renders "{}" when there are no resources at all.
*/}}
{{- define "plexkubedev.gpuResources" -}}
{{- $resources := deepCopy (.Values.plex.resources | default dict) -}}
{{- if .Values.gpu.enabled -}}
{{- $key := "" -}}
{{- if eq .Values.gpu.vendor "nvidia" -}}
{{- $key = "nvidia.com/gpu" -}}
{{- else if eq .Values.gpu.vendor "intel" -}}
{{- $key = "gpu.intel.com/i915" -}}
{{- end -}}
{{- if $key -}}
{{- $count := int .Values.gpu.count -}}
{{- $requests := $resources.requests | default dict -}}
{{- $_ := set $requests $key $count -}}
{{- $_ := set $resources "requests" $requests -}}
{{- $limits := $resources.limits | default dict -}}
{{- $_ := set $limits $key $count -}}
{{- $_ := set $resources "limits" $limits -}}
{{- end -}}
{{- end -}}
{{- toYaml $resources -}}
{{- end }}
