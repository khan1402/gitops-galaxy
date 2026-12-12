{{/*
_helpers.tpl - reusable template snippets for the gitops-galaxy chart.

Files starting with "_" render nothing themselves; the other templates call
these snippets with {{ include "gitops-galaxy.<name>" ... }}. Keeping names and
labels in one place means every object of a release is named and labelled
the same way.
*/}}

{{/*
gitops-galaxy.name - the chart name, or nameOverride. Max 63 characters
(the Kubernetes limit for names and label values).
*/}}
{{- define "gitops-galaxy.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
gitops-galaxy.fullname - the name prefix of every object.
  fullnameOverride set                -> fullnameOverride
  release name contains the chart name -> release name ("gitops-galaxy")
  otherwise                           -> <release>-<chart name>
*/}}
{{- define "gitops-galaxy.fullname" -}}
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

{{/*
gitops-galaxy.chart - "<chart>-<version>", for the helm.sh/chart label.
*/}}
{{- define "gitops-galaxy.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
gitops-galaxy.componentName - object name of one component.
Call: include "gitops-galaxy.componentName" (dict "root" $ "component" "backend")
Result: gitops-galaxy-backend
*/}}
{{- define "gitops-galaxy.componentName" -}}
{{- printf "%s-%s" (include "gitops-galaxy.fullname" .root) .component | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
gitops-galaxy.imageTag - the image tag of one component; the chart's
appVersion when the tag value is empty.
Call: include "gitops-galaxy.imageTag" (dict "root" $ "component" "backend")
*/}}
{{- define "gitops-galaxy.imageTag" -}}
{{- $values := index .root.Values .component }}
{{- default .root.Chart.AppVersion $values.image.tag }}
{{- end }}

{{/*
gitops-galaxy.image - full image reference "repository:tag" of one component.
*/}}
{{- define "gitops-galaxy.image" -}}
{{- $values := index .root.Values .component }}
{{- printf "%s:%s" $values.image.repository (include "gitops-galaxy.imageTag" .) }}
{{- end }}

{{/*
gitops-galaxy.selectorLabels - the labels a Service / Deployment uses to find
the pods of ONE component of ONE release. These must never change after the
first install (a Deployment's selector is immutable), so no version in here.
*/}}
{{- define "gitops-galaxy.selectorLabels" -}}
app.kubernetes.io/name: {{ include "gitops-galaxy.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/*
gitops-galaxy.labels - the standard labels on every object of a component:
selector labels + chart, version, manager and project. The version is the
component's image tag, so "kubectl get pods -L app.kubernetes.io/version"
shows which version each pod runs.
*/}}
{{- define "gitops-galaxy.labels" -}}
helm.sh/chart: {{ include "gitops-galaxy.chart" .root }}
{{ include "gitops-galaxy.selectorLabels" . }}
app.kubernetes.io/version: {{ include "gitops-galaxy.imageTag" . | quote }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: gitops-galaxy
{{- end }}

{{/*
gitops-galaxy.helperLabels - labels for objects that belong to no component
(the hook Job, the test pod). "component" names their role.
*/}}
{{- define "gitops-galaxy.helperLabels" -}}
helm.sh/chart: {{ include "gitops-galaxy.chart" .root }}
app.kubernetes.io/name: {{ include "gitops-galaxy.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
app.kubernetes.io/managed-by: {{ .root.Release.Service }}
app.kubernetes.io/part-of: gitops-galaxy
{{- end }}

{{/*
gitops-galaxy.backendURL - URL the frontend uses to call the backend: the
backend Service by its short name (both are in the same namespace).
*/}}
{{- define "gitops-galaxy.backendURL" -}}
{{- printf "http://%s:%v" (include "gitops-galaxy.componentName" (dict "root" . "component" "backend")) .Values.backend.service.port }}
{{- end }}

{{/*
gitops-galaxy.env - the container's "env:" list: APP_ENVIRONMENT plus the
component's extra variables (values: <component>.env). Values are quoted so a
number or "true" stays a string, as Kubernetes requires.
*/}}
{{- define "gitops-galaxy.env" -}}
{{- $values := index .root.Values .component }}
- name: APP_ENVIRONMENT
  value: {{ .root.Values.environment | quote }}
{{- range $name, $value := $values.env }}
- name: {{ $name }}
  value: {{ $value | quote }}
{{- end }}
{{- end }}
