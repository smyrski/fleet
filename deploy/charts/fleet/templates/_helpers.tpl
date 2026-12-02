{{/* Names and labels. */}}
{{- define "fleet.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "fleet.fullname" -}}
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

{{- define "fleet.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
app.kubernetes.io/name: {{ include "fleet.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: fleet
{{- end -}}

{{/* Selector labels of one component: (dict "root" $ "component" "web"). */}}
{{- define "fleet.selectorLabels" -}}
app.kubernetes.io/name: {{ include "fleet.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{- define "fleet.componentLabels" -}}
{{ include "fleet.labels" .root }}
app.kubernetes.io/component: {{ .component }}
{{- end -}}

{{/* The platform image: by digest when set, else by tag (default appVersion). */}}
{{- define "fleet.image" -}}
{{- $image := .Values.image -}}
{{- if $image.digest -}}
{{- printf "%s@%s" $image.repository $image.digest -}}
{{- else -}}
{{- printf "%s:%s" $image.repository (default .Chart.AppVersion $image.tag) -}}
{{- end -}}
{{- end -}}

{{/* The platform service account (from serviceAccounts) a component runs as. */}}
{{- define "fleet.serviceAccountName" -}}
{{- $key := ternary "gateway" .component (eq .component "web") -}}
{{- (index .root.Values.serviceAccounts $key).name -}}
{{- end -}}

{{- define "fleet.platformValuesPath" -}}/etc/fleet/platform/values.yaml{{- end -}}
{{- define "fleet.temporalTlsDir" -}}/etc/fleet/temporal-tls{{- end -}}

{{- define "fleet.gatewayUrl" -}}
{{- if .Values.gatewayUrl -}}
{{- .Values.gatewayUrl -}}
{{- else -}}
{{- printf "http://%s-web.%s.svc.cluster.local:%v" (include "fleet.fullname" .) .Release.Namespace .Values.components.web.service.port -}}
{{- end -}}
{{- end -}}

{{/*
Variables that only ever come from a Secret. Naming one in `env` fails the render, so a
secret cannot end up in a ConfigMap by mistake. Every `secrets.env` key is refused too.
*/}}
{{- define "fleet.secretVariables" -}}
{{- list "DATABASE_URL" "SECRET_KEY_BASE" "VAULT_TOKEN" "ANTHROPIC_API_KEY" "OPENAI_API_KEY" "SLACK_BOT_TOKEN" "SLACK_SIGNING_SECRET" "FLEET_WEBHOOK_SECRETS" "FLEET_DATABASE_TRIGGER_SECRET" "FLEET_QUEUE_TRIGGER_SECRET" "FLEET_APPA_AUTHORITY_SECRET" "FLEET_UI_PASSWORD" "FLEET_UI_PROXY_SECRET" "LOKI_TOKEN" "NOTION_TOKEN" "FLEET_SIEM_TOKEN" "FLEET_CHARGEBACK_TOKEN" "AWS_ACCESS_KEY_ID" "AWS_SECRET_ACCESS_KEY" "AWS_SESSION_TOKEN" "TEMPORAL_API_KEY" "OTEL_EXPORTER_OTLP_HEADERS" | toJson -}}
{{- end -}}

{{/* Fails the render on a values combination the platform refuses at runtime. */}}
{{- define "fleet.validate" -}}
{{- $platformNs := .Values.serviceAccounts.namespace -}}
{{- if ne .Release.Namespace $platformNs -}}
{{- fail (printf "install into serviceAccounts.namespace (%q), not %q: the IRSA trust policies name system:serviceaccount:%s:<account> (deploy/platform/README.md)" $platformNs .Release.Namespace $platformNs) -}}
{{- end -}}
{{- if eq .Values.sandbox.namespace $platformNs -}}
{{- fail (printf "sandbox.namespace (%q) must differ from serviceAccounts.namespace: a sandbox pod there could run as a platform service account (design §10)" .Values.sandbox.namespace) -}}
{{- end -}}
{{- $secret := fromJsonArray (include "fleet.secretVariables" .) -}}
{{- range $name, $_ := .Values.secrets.env -}}
{{- $secret = append $secret $name -}}
{{- end -}}
{{- range $scope, $vars := .Values.env -}}
{{- range $name, $value := $vars -}}
{{- if and (has $name $secret) (not (kindIs "invalid" $value)) -}}
{{- fail (printf "env.%s.%s is a secret: reference an existing Secret through secrets.env.%s instead" $scope $name $name) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- range $name, $value := .Values.migrations.env -}}
{{- if has $name $secret -}}
{{- fail (printf "migrations.env.%s is a secret: reference an existing Secret through secrets.env.%s instead" $name $name) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The non-secret environment of one component as a dict, before it is written to the
component's ConfigMap: what the chart sets, then env.shared, then env.<component>.
*/}}
{{- define "fleet.componentEnv" -}}
{{- $root := .root -}}
{{- $v := $root.Values -}}
{{- $env := dict "RAILS_ENV" $v.railsEnv "TEMPORAL_ADDRESS" $v.temporal.address "TEMPORAL_NAMESPACE" $v.temporal.namespace -}}
{{- if $v.otel.endpoint -}}
{{- $_ := set $env "OTEL_EXPORTER_OTLP_ENDPOINT" $v.otel.endpoint -}}
{{- end -}}
{{- if $v.temporal.tls.enabled -}}
{{- $dir := include "fleet.temporalTlsDir" $root -}}
{{- $_ := set $env "TEMPORAL_TLS_CERT" (printf "%s/%s" $dir $v.temporal.tls.certKey) -}}
{{- $_ := set $env "TEMPORAL_TLS_KEY" (printf "%s/%s" $dir $v.temporal.tls.keyKey) -}}
{{- $_ := set $env "TEMPORAL_TLS_CA" (printf "%s/%s" $dir $v.temporal.tls.caKey) -}}
{{- if $v.temporal.tls.serverName -}}
{{- $_ := set $env "TEMPORAL_TLS_SERVER_NAME" $v.temporal.tls.serverName -}}
{{- end -}}
{{- end -}}
{{- if eq .component "web" -}}
{{- $_ := set $env "PORT" (toString $v.components.web.port) -}}
{{- $_ := set $env "FLEET_PLATFORM_VALUES" (include "fleet.platformValuesPath" $root) -}}
{{- else -}}
{{- $_ := set $env "FLEET_BOOT_FILE" (printf "%s/config/environment.rb" $v.appRoot) -}}
{{- $_ := set $env "FLEET_HEALTH_PORT" (toString (index $v.components .component).healthPort) -}}
{{- end -}}
{{- if eq .component "control" -}}
{{- $_ := set $env "FLEET_PLATFORM_VALUES" (include "fleet.platformValuesPath" $root) -}}
{{- $_ := set $env "FLEET_GATEWAY_URL" (include "fleet.gatewayUrl" $root) -}}
{{- $_ := set $env "KUBECACHEDIR" "/tmp/kube-cache" -}}
{{- end -}}
{{- range $scope := list "shared" .component -}}
{{- range $name, $value := (index $v.env $scope | default dict) -}}
{{- if kindIs "invalid" $value -}}
{{- $_ := unset $env $name -}}
{{- else -}}
{{- $_ := set $env $name (toString $value) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- toJson $env -}}
{{- end -}}

{{/* secretKeyRef env entries for one component (web, brain, control, migrations). */}}
{{- define "fleet.secretEnv" -}}
{{- $root := .root -}}
{{- $component := .component -}}
{{- range $name, $ref := $root.Values.secrets.env }}
{{- if and $ref (has $component ($ref.components | default list)) }}
- name: {{ $name }}
  valueFrom:
    secretKeyRef:
      name: {{ $ref.secretName | default $root.Values.secrets.existingSecret }}
      key: {{ $ref.key | default $name }}
      optional: {{ ternary $ref.optional true (hasKey $ref "optional") }}
{{- end }}
{{- end }}
{{- end -}}

{{/* Pod-level settings shared by the Deployments and the migration Job. */}}
{{- define "fleet.podSecurity" -}}
securityContext:
  {{- toYaml .Values.podSecurityContext | nindent 2 }}
{{- with .Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
enableServiceLinks: false
{{- end -}}

{{/* Topology spread for one component: its own constraints, else the chart default. */}}
{{- define "fleet.topologySpread" -}}
{{- $c := index .root.Values.components .component -}}
{{- if $c.topologySpreadConstraints }}
topologySpreadConstraints:
  {{- toYaml $c.topologySpreadConstraints | nindent 2 }}
{{- else if .root.Values.topologySpread.enabled }}
topologySpreadConstraints:
{{- range .root.Values.topologySpread.topologyKeys }}
  - maxSkew: {{ $.root.Values.topologySpread.maxSkew }}
    topologyKey: {{ . }}
    whenUnsatisfiable: ScheduleAnyway
    labelSelector:
      matchLabels:
        {{- include "fleet.selectorLabels" $ | nindent 8 }}
{{- end }}
{{- end }}
{{- end -}}
