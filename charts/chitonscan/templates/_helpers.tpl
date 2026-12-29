{{/* The name every object starts with. */}}
{{- define "chitonscan.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 40 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 40 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "chitonscan.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | quote }}
{{- end -}}

{{/* The labels that select a role's pods. Call with (dict "root" . "role" "worker"). */}}
{{- define "chitonscan.selector" -}}
app.kubernetes.io/name: {{ .root.Chart.Name }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .role }}
{{- end -}}

{{/* An image reference. Call with (dict "root" . "image" .Values.images.chitond). */}}
{{- define "chitonscan.image" -}}
{{- $tag := .image.tag | default .root.Chart.AppVersion -}}
{{- if .image.digest -}}
{{- printf "%s:%s@%s" .image.repository $tag .image.digest -}}
{{- else -}}
{{- printf "%s:%s" .image.repository $tag -}}
{{- end -}}
{{- end -}}

{{/* ClamAV's image: required, and pinned by a tag or a digest. */}}
{{- define "chitonscan.clamav" -}}
{{- $i := .Values.images.clamav -}}
{{- if not $i.repository -}}{{- fail "images.clamav.repository is required" -}}{{- end -}}
{{- if and (not $i.tag) (not $i.digest) -}}{{- fail "images.clamav needs a tag or a digest" -}}{{- end -}}
{{- if $i.digest -}}
{{- printf "%s%s@%s" $i.repository (ternary (printf ":%s" $i.tag) "" (ne $i.tag "")) $i.digest -}}
{{- else -}}
{{- printf "%s:%s" $i.repository $i.tag -}}
{{- end -}}
{{- end -}}

{{/* The name of a Service, and of the operator's TLS Secret of a role. */}}
{{- define "chitonscan.svc" -}}{{ printf "%s-%s" (include "chitonscan.fullname" .root) .role }}{{- end -}}
{{- define "chitonscan.tlsSecret" -}}{{ index .root.Values.secrets.tls (include "chitonscan.secretsRole" .) }}{{- end -}}
{{/* Whose database, Valkey and TLS Secrets a role reads: the copy worker has none of its own, and reads the worker's. */}}
{{- define "chitonscan.secretsRole" -}}{{ ternary "worker" .role (eq .role "copy") }}{{- end -}}


{{/* Where the mirror is reached from the workers. */}}
{{- define "chitonscan.mirrorURL" -}}
{{- if .Values.mirror.url -}}
{{- .Values.mirror.url -}}
{{- else -}}
{{- printf "https://%s-mirror.%s.svc:8443" (include "chitonscan.fullname" .) .Release.Namespace -}}
{{- end -}}
{{- end -}}

{{/* Pod and container security, the same for every container. */}}
{{- define "chitonscan.podSecurity" -}}
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
fsGroup: 65532
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{- define "chitonscan.containerSecurity" -}}
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
runAsNonRoot: true
runAsUser: 65532
runAsGroup: 65532
capabilities:
  drop: [ALL]
seccompProfile:
  type: RuntimeDefault
{{- end -}}

{{/* The worker's memory, from its slots: about 500 MiB for each (the system design's Configuration page), at least 1 GiB. */}}
{{- define "chitonscan.workerMemory" -}}
{{- $slots := int .Values.config.worker.slots -}}
{{- printf "%dMi" (max 1024 (mul $slots 512)) -}}
{{- end -}}

{{/* The inspector's memory: 608 MiB (the decoders, the embedded search and the readers) and about 20 MiB for each
content model process a walk may have, for each slot. At the defaults it is the 768 MiB of the Resources table. */}}
{{- define "chitonscan.inspectorMemory" -}}
{{- $procs := mul (int .Values.config.worker.slots) (int .Values.config.worker.walk_checks) -}}
{{- printf "%dMi" (add 608 (mul $procs 20)) -}}
{{- end -}}

{{/* The inspector's scratch: for each slot, the RAR command's limit, 8 GiB, and the largest artefact, 4 GiB. */}}
{{- define "chitonscan.scratchSize" -}}
{{- .Values.worker.scratchSize | default (printf "%dGi" (mul (int .Values.config.worker.slots) 12)) -}}
{{- end -}}

{{/* Refuse a RAR command that is not in the mounted volume. */}}
{{- define "chitonscan.checkRar" -}}
{{- $cmd := .Values.config.archive.rar_command -}}
{{- if $cmd -}}
{{- if not .Values.rar.volume -}}{{- fail "config.archive.rar_command needs rar.volume, the volume it is in" -}}{{- end -}}
{{- if not (hasPrefix (printf "%s/" (trimSuffix "/" .Values.rar.mountPath)) $cmd) -}}
{{- fail (printf "config.archive.rar_command must be under rar.mountPath, %s" .Values.rar.mountPath) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/* The deployment file. Call with (dict "root" . ). */}}
{{- define "chitonscan.deploymentFile" -}}
{{- $r := .root -}}
{{- $own := dict
  "database" (dict "url_file" "/etc/chitond/secrets/database/url")
  "encryption" (dict "key_file" "/etc/chitond/secrets/encryption/keys")
  "valkey" (dict "password_file" "/etc/chitond/secrets/valkey/password")
  "s3" (dict "credentials_file" "/etc/chitond/secrets/s3/credentials")
  "tls" (dict "cert_file" "/etc/chitond/tls/tls.crt" "key_file" "/etc/chitond/tls/tls.key" "ca_file" "/etc/chitond/tls/ca.crt")
  "admin" (dict "password_file" "/etc/chitond/secrets/admin/password")
  "web" (dict
    "ingress_status_url" (printf "https://%s.%s.svc:9090/status" (include "chitonscan.svc" (dict "root" $r "role" "ingress")) $r.Release.Namespace)
    "worker_status_url" (printf "https://%s.%s.svc:9090/status" (include "chitonscan.svc" (dict "root" $r "role" "worker")) $r.Release.Namespace)) -}}
{{- if $r.Values.secrets.storage -}}
{{- $_ := set $own "storage" (dict "credentials_dir" "/etc/chitond/storage") -}}
{{- end -}}
{{- if $r.Values.config.oidc.issuer -}}
{{- $_ := set $own "oidc" (dict "client_secret_file" "/etc/chitond/secrets/oidc/client-secret") -}}
{{- end -}}
{{- $file := mustMergeOverwrite (deepCopy $r.Values.config) $own -}}
{{- /* Left out when empty: a chitond from before they existed refuses keys it does not know. */ -}}
{{- range list "admin_groups" "account_admin_groups" -}}
{{- if not (index $file.oidc .) -}}{{- $_ := unset $file.oidc . -}}{{- end -}}
{{- end -}}
{{- toYaml $file -}}
{{- end -}}

{{/* The volumes of a pod that runs a chitond role, and the mounts of its chitond container. Call with
(dict "root" . "role" "web"). */}}
{{- define "chitonscan.roleVolumes" -}}
- name: config
  configMap:
    name: {{ include "chitonscan.fullname" .root }}-config
- name: tls
  secret:
    secretName: {{ include "chitonscan.tlsSecret" . }}
- name: database
  secret:
    secretName: {{ index .root.Values.secrets.database (include "chitonscan.secretsRole" .) }}
    items: [{key: url, path: url}]
- name: encryption
  secret:
    secretName: {{ .root.Values.secrets.encryption }}
    items: [{key: keys, path: keys}]
- name: valkey
  secret:
    secretName: {{ index .root.Values.secrets.valkey (include "chitonscan.secretsRole" .) }}
    items: [{key: password, path: password}]
- name: s3
  secret:
    secretName: {{ .root.Values.secrets.s3 }}
    items: [{key: credentials, path: credentials}]
{{- if and .root.Values.secrets.storage (ne .role "web") }}
- name: storage
  projected:
    sources:
      {{- range .root.Values.secrets.storage }}
      - secret: {name: {{ . | quote }}}
      {{- end }}
{{- end }}
{{- if .root.Values.config.oidc.issuer }}
{{- if eq .role "web" }}
- name: oidc
  secret:
    secretName: {{ .root.Values.secrets.oidc }}
    items: [{key: client-secret, path: client-secret}]
{{- end }}
{{- end }}
{{- if eq .role "web" }}
- name: admin
  secret:
    secretName: {{ .root.Release.Name }}-initial-admin
    optional: true
    items: [{key: password, path: password}]
{{- end }}
{{- with .root.Values.extraVolumes }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{- define "chitonscan.roleMounts" -}}
- {name: config, mountPath: /etc/chitond/config, readOnly: true}
- {name: tls, mountPath: /etc/chitond/tls, readOnly: true}
- {name: database, mountPath: /etc/chitond/secrets/database, readOnly: true}
- {name: encryption, mountPath: /etc/chitond/secrets/encryption, readOnly: true}
- {name: valkey, mountPath: /etc/chitond/secrets/valkey, readOnly: true}
- {name: s3, mountPath: /etc/chitond/secrets/s3, readOnly: true}
{{- if and .root.Values.secrets.storage (ne .role "web") }}
- {name: storage, mountPath: /etc/chitond/storage, readOnly: true}
{{- end }}
{{- if .root.Values.config.oidc.issuer }}
{{- if eq .role "web" }}
- {name: oidc, mountPath: /etc/chitond/secrets/oidc, readOnly: true}
{{- end }}
{{- end }}
{{- if eq .role "web" }}
- {name: admin, mountPath: /etc/chitond/secrets/admin, readOnly: true}
{{- end }}
- {name: tmp, mountPath: /tmp}
{{- with .root.Values.extraVolumeMounts }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/* Refuse a mirror of the chart's own without its TLS Secret. */}}
{{- define "chitonscan.checkTLS" -}}
{{- if and (not .Values.mirror.url) (not .Values.secrets.tls.mirror) -}}{{- fail "secrets.tls.mirror is required unless mirror.url is set" -}}{{- end -}}
{{- end -}}
