{{/* Chart name, truncated to fit a DNS label. */}}
{{- define "infrared.name" -}}
{{- /* infrared, whatever the chart is called (infrared-core since 0.1.0-alpha.166, ADR 0038): names and selectors never move. */}}
{{- default "infrared" .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Full name prefix. A release named `infrared` gives `infrared`, so the UI
Service is `svc/infrared` and the others are `infrared-api`, `infrared-mcp`,
`infrared-operator`.
*/}}
{{- define "infrared.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default "infrared" .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "infrared.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/* Labels on every resource. */}}
{{- define "infrared.labels" -}}
helm.sh/chart: {{ include "infrared.chart" . }}
app.kubernetes.io/name: {{ include "infrared.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: infrared
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/* Component labels. Call with (dict "root" $ "component" "api"). */}}
{{- define "infrared.componentLabels" -}}
{{ include "infrared.labels" .root }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* Selector labels. Call with (dict "root" $ "component" "api"). */}}
{{- define "infrared.selectorLabels" -}}
app.kubernetes.io/name: {{ include "infrared.name" .root }}
app.kubernetes.io/instance: {{ .root.Release.Name }}
app.kubernetes.io/component: {{ .component }}
{{- end }}

{{/* Resource name for a component: <fullname>-<component>. */}}
{{- define "infrared.componentName" -}}
{{- printf "%s-%s" (include "infrared.fullname" .root) .component | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Image reference. Call with (dict "root" $ "image" .Values.api.image).
Renders registry/repository:tag, or registry/repository:tag@digest when a
digest is set (a pin).
*/}}
{{- define "infrared.image" -}}
{{- $registry := include "infrared.registry" .root }}
{{- $tag := default .root.Chart.AppVersion .image.tag }}
{{- $ref := printf "%s:%s" .image.repository $tag }}
{{- if $registry }}{{ $ref = printf "%s/%s" $registry $ref }}{{ end }}
{{- if .image.digest }}{{ $ref = printf "%s@%s" $ref .image.digest }}{{ end }}
{{- $ref }}
{{- end }}

{{/*
The code audit role's image while runner.codeAudit is on (infrared-docs-internal
ADR 0127): codeAudit.image, by digest. A render with the role on and no digest
fails, so an install never runs the role on an image nobody pinned.
*/}}
{{- define "infrared.codeAuditImage" -}}
{{- if not .Values.codeAudit.image.digest }}
{{- fail "runner.codeAudit is on, and codeAudit.image.digest is empty: the code audit role runs only on an image pinned by digest, which the platform release pins (infrared-core.codeAudit.image.digest)" }}
{{- end }}
{{- include "infrared.image" (dict "root" . "image" .Values.codeAudit.image) }}
{{- end }}

{{/*
The images an AgentRole may name in spec.image, as a JSON list: runner.roleImages,
then the code audit's image while runner.codeAudit is on (ADR 0127). The operator
reads the list as INFRARED_ROLE_IMAGES, and the admission policy holds the same.
*/}}
{{- define "infrared.roleImages" -}}
{{- $images := list }}
{{- range .Values.runner.roleImages }}{{ $images = append $images . }}{{ end }}
{{- if .Values.runner.codeAudit }}
{{- $audit := include "infrared.codeAuditImage" . }}
{{- if not (has $audit $images) }}{{ $images = append $images $audit }}{{ end }}
{{- end }}
{{- toJson $images }}
{{- end }}

{{/* The first image pull secret name: registry-token with the registry token, else imagePullSecrets[0]'s, or empty. */}}
{{- define "infrared.firstPullSecret" -}}
{{- if include "infrared.registryTokenKind" . }}registry-token
{{- else }}{{ with .Values.imagePullSecrets }}{{ (first .).name }}{{ end }}
{{- end }}
{{- end }}

{{/*
The default image registry for the control plane's cloud (ADR 0033): darkshift's
Artifact Registry in Google Cloud (darkshift-preprod, us-central1, repository
infrared) for cloud "gcp" or "" (since 0.1.0-alpha.146), and darkshift's ECR in
the preprod account for "aws". Every chart version pins its own builds by a
digest that is the same in both, so a cluster on either upgrades its images with
the chart version alone.
*/}}
{{- define "infrared.defaultRegistry" -}}
{{- if eq .Values.cloud "aws" }}977456087177.dkr.ecr.us-east-1.amazonaws.com
{{- else }}us-central1-docker.pkg.dev/darkshift-preprod/infrared
{{- end }}
{{- end }}

{{/* The registry every component image is in: image.registry, or the cloud's default. */}}
{{- define "infrared.registry" -}}
{{- default (include "infrared.defaultRegistry" .) (trimSuffix "/" .Values.image.registry) }}
{{- end }}

{{/*
The OCI repository of this chart (INFRARED_CHART_REPO): gitops.chartRepository,
or the cloud's: Artifact Registry's charts for "gcp" or "", ECR's for "aws".
*/}}
{{- define "infrared.chartRepository" -}}
{{- if .Values.gitops.chartRepository }}{{ .Values.gitops.chartRepository }}
{{- else if eq .Values.cloud "aws" }}977456087177.dkr.ecr.us-east-1.amazonaws.com/charts
{{- else }}us-central1-docker.pkg.dev/darkshift-preprod/infrared/charts
{{- end }}
{{- end }}

{{/*
The registry to hand to the operator (INFRARED_IMAGE_REGISTRY), or empty for the
default registry. Images from any other registry are pinned in the values, and
those pins have to reach the gitops repo's `infrared` Application, or Argo CD
renders the chart's defaults once it adopts the release. The Application then
carries the same registry, so the operator keeps receiving it. With the code
index on, the default registry is handed too: the gitops template names the code
index's image by it (<registry>/infrared-codeindex), and has no default of its own.

The default compared with is Google's, the chart's default with no `cloud`:
the gitops template does not carry `cloud` into the `infrared` Application, so
an install on AWS hands its ECR registry on, and Argo CD keeps it after adoption.
*/}}
{{- define "infrared.handedRegistry" -}}
{{- $registry := include "infrared.registry" . }}
{{- if or .Values.codeIndex.enabled (ne $registry (include "infrared.defaultRegistry" (dict "Values" (dict "cloud" "")))) }}{{ $registry }}{{ end }}
{{- end }}

{{/*
The pins this install sets itself, as JSON (INFRARED_IMAGES): {"<component>":
{"tag", "digest"}} for operator, api, ui, mcp, runner and agent, each only where
it differs from the chart version's own default (files/image-defaults.yaml, a
copy of values.yaml's that make verify holds equal). A pin handed here is
written into the gitops repo's `infrared` Application and so kept through
adoption and every upgrade after; a default one is left out, so a chart upgrade
moves the image (drift row 53: handing every pin made the old images stick).
The tag is the one the chart renders (the appVersion when empty). agent.image
without a tag or a digest is no image of its own (every container runs
runner.image), not the appVersion: it is never handed, and a set one differs
from an unset default. With codeIndex.enabled, the code index's pin always, as
code-index, since the gitops template runs it only while that pin is there;
marked "default": true when it is the chart's own, which the template leaves
out of the Application.
*/}}
{{/*
The chart version the control plane is installed with (INFRARED_CHART_VERSION):
an umbrella chart's, global.deployedChart.version, when an umbrella wraps this
chart (infrared-docs-internal ADR 0038), else this chart's own. The gitops repo's
infrared Application pins it, and upgrades compare against it.
*/}}
{{- define "infrared.deployedChartVersion" -}}
{{- $v := dig "deployedChart" "version" "" (.Values.global | default dict) }}
{{- if and $v (ne $v "0.0.0") }}{{ $v }}{{ else }}{{ .Chart.Version }}{{ end }}
{{- end }}

{{/* Infrared's version as people read it: v<umbrella version> under an umbrella, else the chart's appVersion. */}}
{{- define "infrared.deployedAppVersion" -}}
{{- if include "infrared.underUmbrella" . }}v{{ include "infrared.deployedChartVersion" . }}{{ else }}{{ .Chart.AppVersion }}{{ end }}
{{- end }}

{{/* Whether an umbrella chart wraps this one (global.deployedChart.version set). */}}
{{- define "infrared.underUmbrella" -}}
{{- if ne (include "infrared.deployedChartVersion" .) .Chart.Version }}true{{ end }}
{{- end }}

{{- define "infrared.imagePins" -}}
{{- $defaults := .Files.Get "files/image-defaults.yaml" | fromYaml }}
{{- $pins := dict }}
{{- /* Under an umbrella its values are the pins every render shares: none is handed on as an override. */}}
{{- $umbrella := include "infrared.underUmbrella" . }}
{{- range $c := list "operator" "api" "ui" "mcp" "runner" "agent" }}
{{- if $umbrella }}{{ continue }}{{ end }}
{{- $img := (index $.Values $c).image }}
{{- $tag := default $.Chart.AppVersion $img.tag }}
{{- $digest := default "" $img.digest }}
{{- $d := default dict (index $defaults $c) }}
{{- $differs := or (ne $tag (default $.Chart.AppVersion $d.tag)) (ne $digest (default "" $d.digest)) }}
{{- if eq $c "agent" }}{{ $differs = and (or $img.tag $img.digest) (or $differs (not (or $d.tag $d.digest))) }}{{ end }}
{{- if $differs }}
{{- $_ := set $pins $c (dict "tag" $tag "digest" $digest) }}
{{- end }}
{{- end }}
{{- if .Values.codeIndex.enabled }}
{{- $ci := .Values.codeIndex.image }}
{{- $d := default dict (index $defaults "code-index") }}
{{- $pin := dict "tag" (default "" $ci.tag) "digest" (default "" $ci.digest) }}
{{- if or $umbrella (and (eq (default "" $ci.tag) (default "" $d.tag)) (eq (default "" $ci.digest) (default "" $d.digest))) }}
{{- $_ := set $pin "default" true }}
{{- end }}
{{- $_ := set $pins "code-index" $pin }}
{{- end }}
{{- if $pins }}{{ toJson $pins }}{{ end }}
{{- end }}

{{/*
What codeIndex.enabled needs, checked at every render: a pin. Its registry is
always handed to the operator with the pins while it is on (infrared.handedRegistry):
the gitops template names the code index's image by it.
*/}}
{{- define "infrared.codeIndexCheck" -}}
{{- if .Values.codeIndex.enabled }}
{{- if not (or .Values.codeIndex.image.tag .Values.codeIndex.image.digest) }}
{{- fail "codeIndex.enabled needs codeIndex.image.tag or codeIndex.image.digest: a build of darkshiftio/infrared-codeindex" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The backup bucket as JSON (INFRARED_BACKUP): {"bucket", "endpoint", "region"},
and "prefix" when it is set, or empty when none of the three is set. The
operator seeds the Installation's spec.backup.destination from it, and the
restore's modes read it. values.schema.json asks for all three or none, and a
prefix only with them; the operator refuses anything else at start.
*/}}
{{- define "infrared.backup" -}}
{{- $b := .Values.backup }}
{{- if or $b.bucket $b.endpoint $b.region }}
{{- $out := dict "bucket" $b.bucket "endpoint" $b.endpoint "region" $b.region }}
{{- with $b.prefix }}{{ $_ := set $out "prefix" . }}{{ end }}
{{- toJson $out }}
{{- end }}
{{- end }}

{{/*
The backup bucket's provider, as the operator derives it from the endpoint's
host: linode for *.linodeobjects.com, gcs for storage.googleapis.com (Google
Cloud Storage, reached by the identity of whatever runs: the Jobs'
ServiceAccounts, granted the bucket's role outside Infrared, and no key), s3
for any other host, and empty with no bucket. The chart mounts the bucket's key
only for a provider that takes one, and refuses a key given with gcs.
*/}}
{{- define "infrared.backupProvider" -}}
{{- $b := .Values.backup }}
{{- if or $b.bucket $b.endpoint $b.region }}
{{- $host := regexReplaceAll "^https?://([^/:?#]+).*$" (lower $b.endpoint) "${1}" }}
{{- if hasSuffix ".linodeobjects.com" $host }}linode{{ else if eq $host "storage.googleapis.com" }}gcs{{ else }}s3{{ end }}
{{- end }}
{{- end }}

{{/*
The gitops template's components the install leaves out, as JSON
(INFRARED_DISABLED_COMPONENTS): components.disabled, and with the stores and a
registry, where the template can run Agent Substrate, substrate-test-actors,
Substrate's test actors, unless substrate.testActors is true. Empty when there
are none, so nothing is handed on.
*/}}
{{- define "infrared.disabledComponents" -}}
{{- $out := .Values.components.disabled | default list }}
{{- if and .Values.stores.enabled .Values.registry.address (not .Values.substrate.testActors) (not (has "substrate-test-actors" $out)) }}
{{- $out = append $out "substrate-test-actors" }}
{{- end }}
{{- if $out }}{{ toJson $out }}{{ end }}
{{- end }}

{{/*
Where the operator, the API and the cluster reach the Gitea this chart runs
(INFRARED_GITEA_URL): its Service, gitea-http, in the release namespace, without
a trailing slash. Gitea's ROOT_URL (gitea.gitea.config.server.ROOT_URL) is the
same with one; `make verify` checks that they agree.
*/}}
{{- define "infrared.giteaURL" -}}
{{- printf "http://%s-http.%s.svc.cluster.local:%d" .Values.gitea.fullnameOverride .Release.Namespace (int .Values.gitea.service.http.port) }}
{{- end }}

{{/*
The port of the API's events listener, named events (gitea.events.enabled):
the container's, the Service's, the NetworkPolicy's, the operator's URL and
Gitea's allow entry all take it from here. It takes any context, so Gitea's
additionalConfigFromEnvs can include it.
*/}}
{{- define "infrared.apiEventsPort" -}}
18091
{{- end }}

{{/*
Whether Gitea's events reach the API (gitea.events.enabled): "true" or empty.
It fails a render that asks for them without the Gitea this chart runs.
*/}}
{{- define "infrared.giteaEvents" -}}
{{- if .Values.gitea.events.enabled }}
{{- if not .Values.gitea.enabled }}
{{- fail "gitea.events.enabled needs gitea.enabled: the events come from the Gitea this chart runs" }}
{{- end }}
{{- true }}
{{- end }}
{{- end }}

{{/*
Where the operator tells Gitea to deliver (INFRARED_GITEA_EVENTS_URL): the
API's Service on its events port, without a trailing slash.
*/}}
{{- define "infrared.giteaEventsURL" -}}
{{- printf "http://%s.%s.svc.cluster.local:%s" (include "infrared.componentName" (dict "root" . "component" "api")) .Release.Namespace (include "infrared.apiEventsPort" .) }}
{{- end }}

{{/* Name of the MCP token Secret. */}}
{{- define "infrared.mcpAccessSecret" -}}
{{- default (printf "%s-mcp-access" (include "infrared.fullname" .)) .Values.mcp.access.existingSecret }}
{{- end }}

{{- define "infrared.mcpTokenSecret" -}}
{{- default (printf "%s-mcp-token" (include "infrared.fullname" .)) .Values.mcp.existingSecret }}
{{- end }}

{{/* In-cluster URLs. */}}
{{- define "infrared.apiURL" -}}
{{- printf "http://%s:%d" (include "infrared.componentName" (dict "root" . "component" "api")) (int .Values.api.service.port) }}
{{- end }}
{{- define "infrared.mcpURL" -}}
{{- printf "http://%s:%d" (include "infrared.componentName" (dict "root" . "component" "mcp")) (int .Values.mcp.service.port) }}
{{- end }}

{{/*
The edge's proof (api.clientAddressProof.enabled, workspace TODO 473, F4): the
Secret <fullname>-edge-proof, whose key credential the edge stamps on every
request for the API. The API and the operator make it; no template renders it.
*/}}
{{- define "infrared.edgeProofSecret" -}}
{{- printf "%s-edge-proof" (include "infrared.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- define "infrared.edgeProofOn" -}}
{{- if dig "clientAddressProof" "enabled" false .Values.api }}true{{ end }}
{{- end }}

{{/*
How often one visitor may ask at a Gateway edge (edge.visitorLimit,
INFRARED_EDGE_VISITOR_LIMIT): empty without a mode, else the JSON the operator
reads, with the header that names a visitor, which the render fails without.
*/}}
{{- define "infrared.visitorLimit" -}}
{{- $limit := .Values.edge.visitorLimit }}
{{- if $limit.mode }}
{{- if not .Values.api.clientAddressHeader }}
{{- fail "edge.visitorLimit needs api.clientAddressHeader: the header that names a visitor, which the proxy in front of the edge sets on every request, such as CF-Connecting-IP behind Cloudflare" }}
{{- end }}
{{- dict "mode" $limit.mode "header" .Values.api.clientAddressHeader "infrared" (int $limit.infrared) "zones" (int $limit.zones) "spare" (default (list) $limit.spare) | toJson }}
{{- end }}
{{- end }}

{{/*
The private edge (installation.privateEdge, INFRARED_PRIVATE_EDGE;
infrared-docs-internal ADR 0100 D2): "true" when on, else empty. A Gateway edge
kept inside the cluster has no tunnel, no public name and no Cloudflare
credential, so the render fails on anything that would give it one, or that the
operator would not hand on with it, each saying why in one line. A credential
counts as set as infrared-platform-tokens reads it: a token trimmed of
whitespace, the tunnel's credentials file of one trailing newline.
*/}}
{{- define "infrared.privateEdge" -}}
{{- if .Values.installation.privateEdge }}
{{- $t := .Values.platformTokens }}
{{- if ne .Values.installation.edge "gateway" }}
{{- fail "installation.privateEdge needs installation.edge gateway: the private edge is a Gateway edge kept inside the cluster, and the operator hands it to the gitops template on no other edge" }}
{{- end }}
{{- if .Values.installation.tunnel }}
{{- fail "installation.privateEdge takes no installation.tunnel: a private edge has no Cloudflare Tunnel and no public name, so nothing outside the cluster reaches it (infrared-docs-internal ADR 0100 D2)" }}
{{- end }}
{{- if dig "customHostnames" false (.Values.installation.previews | default dict) }}
{{- fail "installation.privateEdge takes no installation.previews.customHostnames: a custom hostname reaches the edge through Cloudflare's proxy, which nothing does on a private edge" }}
{{- end }}
{{- if trim (default "" $t.cloudflareApiToken) }}
{{- fail "installation.privateEdge takes no platformTokens.cloudflareApiToken: a private edge makes no DNS record and no origin certificate, and its install holds no Cloudflare credential (infrared-docs-internal ADR 0100 D2)" }}
{{- end }}
{{- if trim (default "" $t.cloudflareDomainApiToken) }}
{{- fail "installation.privateEdge takes no platformTokens.cloudflareDomainApiToken: a private edge makes no DNS record and no certificate for the previews' domain, and its install holds no Cloudflare credential (infrared-docs-internal ADR 0100 D2)" }}
{{- end }}
{{- if trimSuffix "\n" (default "" $t.cloudflareTunnelCredentials) }}
{{- fail "installation.privateEdge takes no platformTokens.cloudflareTunnelCredentials: a private edge runs no cloudflared, and its install holds no Cloudflare credential (infrared-docs-internal ADR 0100 D2)" }}
{{- end }}
{{- "true" }}
{{- end }}
{{- end }}

{{/*
The metrics' door (observability.metricsAuth; infrared-docs-internal
docs/home-defense.md, step 5). metricsClients is "true" from the stage clients
on, when the API and the operator read and write through the door at
metricsAuth.url, each with its own ServiceAccount token of metricsAuth.audience,
projected at metricsTokenFile; metricsURL is where they read then, and
observability.metricsURL before.
*/}}
{{- define "infrared.metricsClients" -}}
{{- if has .Values.observability.metricsAuth.stage (list "clients" "enforced") }}true{{ end }}
{{- end }}
{{- define "infrared.metricsURL" -}}
{{- if include "infrared.metricsClients" . }}{{ .Values.observability.metricsAuth.url }}{{ else }}{{ .Values.observability.metricsURL }}{{ end }}
{{- end }}
{{- define "infrared.metricsTokenDir" -}}
/var/run/secrets/infrared.darkshift.io/metrics
{{- end }}
{{- define "infrared.metricsTokenFile" -}}
{{- printf "%s/token" (include "infrared.metricsTokenDir" .) }}
{{- end }}
{{/* The token's volume, which the kubelet rewrites before it expires. */}}
{{- define "infrared.metricsTokenVolume" -}}
{{- $token := dict "audience" .Values.observability.metricsAuth.audience "expirationSeconds" 3600 "path" "token" }}
{{- dict "name" "metrics-token" "projected" (dict "sources" (list (dict "serviceAccountToken" $token))) | toYaml }}
{{- end }}
{{- define "infrared.metricsTokenMount" -}}
{{- dict "name" "metrics-token" "mountPath" (include "infrared.metricsTokenDir" .) "readOnly" true | toYaml }}
{{- end }}

{{/* The UI's extensions ConfigMap: <fullname>-ui-extensions. */}}
{{- define "infrared.uiExtensionsName" -}}
{{- printf "%s-extensions" (include "infrared.componentName" (dict "root" . "component" "ui")) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
The extensions' roles (ui.extensions[].roles), as JSON: each extension that
lists any, by its id, to its role words, each to the addresses of the Workspace
groups whose active people hold it. "{}" when none lists a role. It is the
API's INFRARED_EXTENSION_ROLES, and an id here is an extension whose locations
name it to the API's check (infrared-docs-internal ADR 0020, its update of
2026-12-11; the API's rollout flag extensionRoles). The schema keeps an
extension to eight roles and a role to five groups; the render fails for more
than twenty groups in all, since the directory reads each at every interval.
It fails for a role named true or false too: that is what YAML makes of an
unquoted on, off, yes, no, y or n, so the word the values file shows would not
be the word the extension is sent.
*/}}
{{- define "infrared.uiExtensionRoles" -}}
{{- $roles := dict }}
{{- $groups := dict }}
{{- range .Values.ui.extensions }}
{{- $id := .id }}
{{- with .roles }}
{{- $_ := set $roles $id . }}
{{- range $word, $addresses := . }}
{{- if or (eq $word "true") (eq $word "false") }}
{{- fail (printf "ui.extensions: %s has a role named %s, which is what YAML makes of an unquoted on, off, yes, no, y, n, true or false: choose another word" $id $word) }}
{{- end }}
{{- range $addresses }}
{{- $_ := set $groups . true }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}
{{- if gt (len $groups) 20 }}
{{- fail (printf "ui.extensions: their roles name %d Workspace groups in all: at most 20, since the directory reads each at every interval" (len $groups)) }}
{{- end }}
{{- toJson $roles }}
{{- end }}

{{/*
The proxy secret the UI sends each extension as X-Infrared-Proxy-Secret, as
JSON: "placeholders" maps an extension's id to the placeholder its locations
carry, which the UI's start-nginx fills in, and "env" lists the UI's variables
it fills them from, each from a Secret's key (the incident response's Fix plan,
C30; workspace TODO 796).
- An extension with a proxySecret of its own gets "__EXT_PROXY_SECRET_<ID>__"
  and INFRARED_EXT_PROXY_SECRET_<ID>: its id in capitals with '-' as '_', one
  to one, since an id holds no '_'.
- One without falls back to the shared ui.extensionsProxySecret (deprecated):
  "__EXT_PROXY_SECRET__" and INFRARED_EXT_PROXY_SECRET, once, first, as the
  chart rendered every extension before each could have its own.
The render fails for an extension with neither, for two extensions naming the
same Secret and key, and for an extension's own naming the shared one's.
*/}}
{{- define "infrared.uiExtensionSecrets" -}}
{{- $shared := .Values.ui.extensionsProxySecret | default dict }}
{{- $sharedName := $shared.existingSecret | default "" }}
{{- $sharedKey := $shared.key | default "secret" }}
{{- $placeholders := dict }}
{{- $own := list }}
{{- $owners := dict }}
{{- $sharedFor := list }}
{{- range .Values.ui.extensions }}
{{- $id := .id }}
{{- with .proxySecret }}
{{- $name := .existingSecret }}
{{- $key := .key | default "secret" }}
{{- $ref := printf "%s/%s" $name $key }}
{{- if and $sharedName (eq $ref (printf "%s/%s" $sharedName $sharedKey)) }}
{{- fail (printf "ui.extensions: the proxySecret of %q is the shared ui.extensionsProxySecret's (Secret %q, key %q): give it a Secret of its own" $id $name $key) }}
{{- end }}
{{- with get $owners $ref }}
{{- fail (printf "ui.extensions: %q and %q name the same proxy secret (Secret %q, key %q): each extension's is its own" . $id $name $key) }}
{{- end }}
{{- $_ := set $owners $ref $id }}
{{- $suffix := $id | replace "-" "_" | upper }}
{{- $_ := set $placeholders $id (printf "__EXT_PROXY_SECRET_%s__" $suffix) }}
{{- $own = append $own (dict "name" (printf "INFRARED_EXT_PROXY_SECRET_%s" $suffix) "secret" $name "key" $key "comment" (printf "Sent to %s alone as X-Infrared-Proxy-Secret." $id)) }}
{{- else }}
{{- if not $sharedName }}
{{- fail (printf "ui.extensions: %q has no proxy secret: name a Secret of its own in its proxySecret.existingSecret (or, until each extension has its own, the shared ui.extensionsProxySecret.existingSecret)" $id) }}
{{- end }}
{{- $sharedFor = append $sharedFor $id }}
{{- $_ := set $placeholders $id "__EXT_PROXY_SECRET__" }}
{{- end }}
{{- end }}
{{- $env := list }}
{{- with $sharedFor }}
{{- $comment := "Sent to every extension upstream as X-Infrared-Proxy-Secret." }}
{{- if $own }}
{{- $comment = printf "Sent as X-Infrared-Proxy-Secret to the extensions without one of their own: %s." (join ", " $sharedFor) }}
{{- end }}
{{- $env = append $env (dict "name" "INFRARED_EXT_PROXY_SECRET" "secret" $sharedName "key" $sharedKey "comment" $comment) }}
{{- end }}
{{- toJson (dict "placeholders" $placeholders "env" (concat $env $own)) }}
{{- end }}

{{/*
Pod-level settings shared by every component: pull secrets, security,
scheduling. Call with (dict "root" $ "c" .Values.api "component" "api"); an
optional "volumes" list is added after the shared /tmp volume.
*/}}
{{- define "infrared.podCommon" -}}
serviceAccountName: {{ include "infrared.componentName" (dict "root" .root "component" .component) }}
{{- /* Only the operator and the API talk to the Kubernetes API. */}}
automountServiceAccountToken: {{ has .component (list "operator" "api") }}
{{- with .root.Values.imagePullSecrets }}
imagePullSecrets:
  {{- toYaml . | nindent 2 }}
{{- end }}
securityContext:
  {{- toYaml (default .root.Values.podSecurityContext .c.podSecurityContext) | nindent 2 }}
{{- with .c.nodeSelector }}
nodeSelector:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .c.tolerations }}
tolerations:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .c.affinity }}
affinity:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- with .c.topologySpreadConstraints }}
topologySpreadConstraints:
  {{- toYaml . | nindent 2 }}
{{- end }}
volumes:
  - name: tmp
    emptyDir:
      sizeLimit: 256Mi
  {{- with .volumes }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
{{- end }}

{{/*
Container settings shared by every component. Same call as podCommon; an
optional "volumeMounts" list is added after the /tmp mount.
*/}}
{{- define "infrared.containerCommon" -}}
image: {{ include "infrared.image" (dict "root" .root "image" .c.image) }}
imagePullPolicy: {{ .root.Values.image.pullPolicy }}
securityContext:
  {{- toYaml (default .root.Values.containerSecurityContext .c.containerSecurityContext) | nindent 2 }}
resources:
  {{- toYaml .c.resources | nindent 2 }}
volumeMounts:
  - name: tmp
    mountPath: /tmp
  {{- with .volumeMounts }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
{{- end }}

{{/* HTTP probes. Call with (dict "port" "http"). */}}
{{- define "infrared.probes" -}}
startupProbe:
  httpGet:
    path: /healthz
    port: {{ .port }}
  periodSeconds: 5
  failureThreshold: 30
livenessProbe:
  httpGet:
    path: /healthz
    port: {{ .port }}
  periodSeconds: 20
  timeoutSeconds: 3
readinessProbe:
  httpGet:
    path: /readyz
    port: {{ .port }}
  periodSeconds: 10
  timeoutSeconds: 3
{{- end }}

{{/*
The rest of the install's backups as JSON (INFRARED_COPIES), as the
Installation's spec.backup names them: {"schedule", "mirror": {"schedule"},
"retention", "recipients", "postgres": {"archive": true}}, only the fields that
are set; empty when none is, so nothing is handed on. The operator seeds
spec.backup from it, beside the bucket.
*/}}
{{- define "infrared.copies" -}}
{{- $b := .Values.backup }}
{{- $out := dict }}
{{- with $b.schedule }}{{ $_ := set $out "schedule" . }}{{ end }}
{{- with ($b.mirror | default dict).schedule }}{{ $_ := set $out "mirror" (dict "schedule" .) }}{{ end }}
{{- with $b.retention }}{{ $_ := set $out "retention" . }}{{ end }}
{{- with $b.recipients }}{{ $_ := set $out "recipients" . }}{{ end }}
{{- if ($b.postgres | default dict).archive }}
{{- if eq (include "infrared.backupProvider" .) "gcs" }}
{{- fail "backup.postgres.archive is not offered with Google Cloud Storage yet: Barman writes its WAL archive through S3 with a key, which gcs has none of" }}
{{- end }}
{{- if include "infrared.objectStore" . }}
{{- fail "backup.postgres.archive archives the platform's Postgres, and with stores.objectStore.provider there is none" }}
{{- end }}
{{- $_ := set $out "postgres" (dict "archive" true) }}{{ end }}
{{- if $out }}{{ toJson $out }}{{ end }}
{{- end }}

{{/*
Zot's retention as JSON (INFRARED_REGISTRY_RETENTION): only the fields that are
set; empty when none is.
*/}}
{{- define "infrared.registryRetention" -}}
{{- $r := .Values.registry.retention | default dict }}
{{- $out := dict }}
{{- with $r.untaggedAfter }}{{ $_ := set $out "untaggedAfter" . }}{{ end }}
{{- with $r.keepTags }}{{ $_ := set $out "keepTags" . }}{{ end }}
{{- with $r.keepNewest }}{{ $_ := set $out "keepNewest" (int .) }}{{ end }}
{{- with $r.gcInterval }}{{ $_ := set $out "gcInterval" . }}{{ end }}
{{- with $r.gcDelay }}{{ $_ := set $out "gcDelay" . }}{{ end }}
{{- if $out }}{{ toJson $out }}{{ end }}
{{- end }}

{{/*
The object store outside the cluster (stores.objectStore.provider), or empty for
SeaweedFS in the cluster. It checks what a provider needs, and fails the render
without it.
*/}}
{{- define "infrared.objectStore" -}}
{{- $o := .Values.stores.objectStore | default dict }}
{{- $b := $o.buckets | default dict }}
{{- with $o.provider }}
{{- if not $.Values.stores.enabled }}
{{- fail "stores.objectStore.provider needs stores.enabled: it says where the stores' objects are" }}
{{- end }}
{{- if not (and $b.registry $b.media) }}
{{- fail (printf "stores.objectStore.provider %s needs stores.objectStore.buckets.registry and stores.objectStore.buckets.media: the buckets for the registry's images and for the API's videos and pictures" .) }}
{{- end }}
{{- if or $.Values.stores.orgLayout.enabled $.Values.stores.policies.enabled }}
{{- fail "stores.orgLayout.enabled and stores.policies.enabled move and delete files in SeaweedFS, and with stores.objectStore.provider there is none: leave both off (registry.retention still applies)" }}
{{- end }}
{{- if $.Values.runner.actors.enabled }}
{{- fail "runner.actors.enabled runs agents on Agent Substrate, which keeps its snapshots in SeaweedFS and its records in the platform's Postgres, and with stores.objectStore.provider there is neither" }}
{{- end }}
{{- . }}
{{- end }}
{{- end }}

{{/*
Where the API keeps the videos and pictures (INFRARED_MEDIA_STORE):
summaryvideo.store, or with an object store outside the cluster objectStore, its
media bucket alone, and volume, which renders nothing, without summary videos.
*/}}
{{- define "infrared.mediaStore" -}}
{{- $store := .Values.summaryvideo.store | default "volume" }}
{{- if include "infrared.objectStore" . }}
{{- if eq $store "both" }}
{{- fail "summaryvideo.store both copies between the API's volume and the stores' bucket media in the cluster, and with stores.objectStore.provider there is neither: leave it unset or set it to objectStore" }}
{{- end }}
{{- $store = ternary "objectStore" "volume" .Values.summaryvideo.enabled }}
{{- end }}
{{- $store }}
{{- end }}

{{/*
A restore as JSON (INFRARED_RESTORE): {"point": "<stamp>"} for that backup,
{"from": "<RFC 3339>"} for the newest complete one at or before that time, or {}
for the newest; empty without restore.enabled. The variable's presence is what
says the install is a restore. It checks what a restore needs, and fails the
render without it.
*/}}
{{- define "infrared.restore" -}}
{{- if .Values.restore.enabled }}
{{- if not .Values.stores.enabled }}
{{- fail "restore.enabled needs stores.enabled: the backups a restore reads are the stores' backups" }}
{{- end }}
{{- if not .Values.backup.bucket }}
{{- fail "restore.enabled needs backup.bucket, backup.endpoint and backup.region: the bucket the backups are in" }}
{{- end }}
{{- if and .Values.gitea.enabled (ne (int .Values.gitea.replicaCount) 0) }}
{{- fail "restore.enabled with gitea.enabled needs --set gitea.replicaCount=0: Gitea starts once the restore has filled its volume" }}
{{- end }}
{{- if and .Values.restore.point .Values.restore.from }}
{{- fail "restore.point and restore.from both name the backup to restore: give one" }}
{{- end }}
{{- if .Values.restore.point }}{{ toJson (dict "point" .Values.restore.point) }}
{{- else if .Values.restore.from }}{{ toJson (dict "from" .Values.restore.from) }}
{{- else }}{{ "{}" }}{{ end }}
{{- end }}
{{- end }}

{{/*
Install conformance (conformance.installs.enabled, INFRARED_CONFORMANCE_INSTALLS;
infrared-docs-internal ADR 0100 D10): "true" when on, else empty. The operator
starts an install run only with both of the drill's images, so with the switch
on the render fails without either, saying why in one line: the drill runs
cli.image, which needs its tag or its digest, as the platform release pins them.
*/}}
{{- define "infrared.installConformance" -}}
{{- if .Values.conformance.installs.enabled }}
{{- if not (or .Values.cli.image.tag .Values.cli.image.digest) }}
{{- fail "conformance.installs.enabled needs cli.image.tag or cli.image.digest, the platform's own ir image each install run's drill runs (the platform release pins both): without it the operator starts no install run" }}
{{- end }}
{{- if not .Values.conformance.drill.toolsImage }}
{{- fail "conformance.installs.enabled needs conformance.drill.toolsImage, the image the drill copies kubectl and helm from: without it the operator starts no install run" }}
{{- end }}
{{- "true" }}
{{- end }}
{{- end }}

{{/* The operator's image, which also runs the restore's modes. */}}
{{- define "infrared.operatorImage" -}}
{{- include "infrared.image" (dict "root" . "image" .Values.operator.image) }}
{{- end }}

{{/* The platform's own ir image (cli.image), which install conformance's drill runs (INFRARED_CONFORMANCE_DRILL_IMAGE), rendered as the components' are. */}}
{{- define "infrared.cliImage" -}}
{{- include "infrared.image" (dict "root" . "image" .Values.cli.image) }}
{{- end }}


{{/*
The registry token's kind: "gcp" with registryToken.gcpServiceAccount, "aws" with
registryToken.aws.region, else empty. Both set fails (infrared.registryTokenCheck).
*/}}
{{- define "infrared.registryTokenKind" -}}
{{- if .Values.registryToken.gcpServiceAccount }}gcp
{{- else if .Values.registryToken.aws.region }}aws
{{- end }}
{{- end }}

{{/*
The registry token's registry host: registryToken.registry, or the image
registry's host. Empty while no registry token is set.
*/}}
{{- define "infrared.registryTokenHost" -}}
{{- if include "infrared.registryTokenKind" . }}
{{- default (first (splitList "/" (include "infrared.registry" .))) .Values.registryToken.registry }}
{{- end }}
{{- end }}

{{/*
The registry token for the operator (INFRARED_REGISTRY_TOKEN), as JSON:
{"gcpServiceAccount", "registry"} for Google, {"aws": {"region", "roleArn"},
"registry"} for AWS (roleArn only when set). Empty while no token is set.
*/}}
{{- define "infrared.registryToken" -}}
{{- $kind := include "infrared.registryTokenKind" . }}
{{- if eq $kind "gcp" }}
{{- toJson (dict "gcpServiceAccount" .Values.registryToken.gcpServiceAccount "registry" (include "infrared.registryTokenHost" .)) }}
{{- else if eq $kind "aws" }}
{{- $aws := dict "region" .Values.registryToken.aws.region }}
{{- with .Values.registryToken.aws.roleArn }}{{ $_ := set $aws "roleArn" . }}{{ end }}
{{- /* hostNetwork too, so the gitops template's infrared Application keeps it after adoption. */}}
{{- if .Values.registryToken.aws.hostNetwork }}{{ $_ := set $aws "hostNetwork" true }}{{ end }}
{{- toJson (dict "aws" $aws "registry" (include "infrared.registryTokenHost" .)) }}
{{- end }}
{{- end }}

{{/*
What the registry token needs: it is the install's pull secret, so no other is
named, and the images and the chart's repository are on its registry host.
*/}}
{{- define "infrared.registryTokenCheck" -}}
{{- if and .Values.registryToken.gcpServiceAccount .Values.registryToken.aws.region }}
{{- fail "registryToken.gcpServiceAccount and registryToken.aws.region are two kinds of registry token: set one" }}
{{- end }}
{{- if and (not .Values.registryToken.aws.region) (or .Values.registryToken.aws.roleArn .Values.registryToken.aws.hostNetwork) }}
{{- fail "registryToken.aws.roleArn and registryToken.aws.hostNetwork need registryToken.aws.region" }}
{{- end }}
{{- if include "infrared.registryTokenKind" . }}
{{- $host := include "infrared.registryTokenHost" . }}
{{- $images := first (splitList "/" (include "infrared.registry" .)) }}
{{- $charts := first (splitList "/" (include "infrared.chartRepository" .)) }}
{{- if or .Values.imagePullSecrets .Values.imageCredentials.username .Values.imageCredentials.password }}
{{- fail "the registry token makes the Secret registry-token the install's pull secret: leave imagePullSecrets and imageCredentials empty" }}
{{- end }}
{{- if ne $images $host }}
{{- fail (printf "registryToken is for %s, but image.registry is on %s: Substrate's images come from <image.registry>/substrate with the token" $host $images) }}
{{- end }}
{{- if ne $charts $host }}
{{- fail (printf "registryToken is for %s, but gitops.chartRepository is on %s: Argo CD pulls the chart with the token" $host $charts) }}
{{- end }}
{{- if eq (include "infrared.registryTokenKind" .) "aws" }}
{{- $want := printf ".dkr.ecr.%s.amazonaws.com" .Values.registryToken.aws.region }}
{{- if not (hasSuffix $want $host) }}
{{- fail (printf "registryToken.aws is for ECR in %s, but its registry is %s: want <account>%s" .Values.registryToken.aws.region $host $want) }}
{{- end }}
{{- end }}
{{- end }}
{{- end }}

{{/*
The registry token's Job: fetch a registry token and write it to the Secret
registry-token, created or replaced (never applied, which would keep the token
in an annotation). Google: the bound service account's access token from the
GKE metadata server. AWS: `aws ecr get-login-password` as the pod's identity
(IRSA with registryToken.aws.roleArn, else the node's role, reached on the
host's network with registryToken.aws.hostNetwork where IMDS answers only one
hop). Nothing prints the token. Call with the root context.
*/}}
{{- define "infrared.registryTokenJob" -}}
backoffLimit: 4
activeDeadlineSeconds: 300
template:
  metadata:
    labels:
      {{- include "infrared.selectorLabels" (dict "root" . "component" "registry-token") | nindent 6 }}
  spec:
    serviceAccountName: registry-token
    restartPolicy: OnFailure
    {{- if and (eq (include "infrared.registryTokenKind" .) "aws") .Values.registryToken.aws.hostNetwork }}
    hostNetwork: true
    dnsPolicy: ClusterFirstWithHostNet
    {{- end }}
    securityContext:
      runAsNonRoot: true
      runAsUser: 65534
      runAsGroup: 65534
      seccompProfile:
        type: RuntimeDefault
    containers:
      - name: token
        image: {{ .Values.registryToken.image | quote }}
        env:
          - name: HOME
            value: /tmp
          - name: NAMESPACE
            valueFrom:
              fieldRef:
                fieldPath: metadata.namespace
          {{- if eq (include "infrared.registryTokenKind" .) "aws" }}
          - name: AWS_REGION
            value: {{ .Values.registryToken.aws.region | quote }}
          {{- else }}
          - name: GCP_SERVICE_ACCOUNT
            value: {{ .Values.registryToken.gcpServiceAccount | quote }}
          {{- end }}
          - name: REGISTRY
            value: {{ include "infrared.registryTokenHost" . | quote }}
          - name: SECRET
            value: registry-token
        {{- if eq (include "infrared.registryTokenKind" .) "aws" }}
        command:
          - /bin/sh
          - -ec
          - |
            umask 077
            # ECR's token for this identity, into memory; from there into the
            # Secret's manifest. It lasts 12 hours.
            if ! aws ecr get-login-password --region "$AWS_REGION" >/work/token 2>/work/err || [ ! -s /work/token ]; then
              echo "ECR gave no token in $AWS_REGION: $(tr '\n' ' ' </work/err)" >&2
              exit 1
            fi
            jq -n --rawfile t /work/token --arg host "$REGISTRY" --arg name "$SECRET" --arg ns "$NAMESPACE" '
                ($t | rtrimstr("\n")) as $tok
                | {apiVersion: "v1", kind: "Secret", type: "kubernetes.io/dockerconfigjson",
                   metadata: {name: $name, namespace: $ns,
                     labels: {"app.kubernetes.io/name": "infrared", "app.kubernetes.io/part-of": "infrared",
                              "app.kubernetes.io/component": "registry-token"}},
                   stringData: {".dockerconfigjson": ({auths: {($host): {username: "AWS", password: $tok,
                     auth: ("AWS:" + $tok | @base64)}}} | tojson)}}' >/work/secret.json
            who="$(aws sts get-caller-identity --query Arn --output text 2>/dev/null || echo 'an unknown identity')"
            if kubectl get secret "$SECRET" -o name >/dev/null 2>&1; then
              kubectl replace -f /work/secret.json >/dev/null
              done=replaced
            else
              kubectl create -f /work/secret.json >/dev/null
              done=created
            fi
            echo "$NAMESPACE/$SECRET $done: $who's ECR token for $REGISTRY, good for 12h"
        {{- else }}
        command:
          - /bin/sh
          - -ec
          - |
            umask 077
            md=http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default
            get() { curl -sSf --retry 10 --retry-delay 3 --retry-connrefused -m 10 -H 'Metadata-Flavor: Google' "$@"; }
            # Workload Identity: the metadata server answers as the Google
            # service account bound to this ServiceAccount, or refuses.
            email="$(get "$md/email")"
            if [ "$email" != "$GCP_SERVICE_ACCOUNT" ]; then
              echo "the metadata server answers as '$email', not $GCP_SERVICE_ACCOUNT: grant it roles/iam.workloadIdentityUser for $NAMESPACE/registry-token, on a node pool with GKE_METADATA" >&2
              exit 1
            fi
            # The token, into memory; from there into the Secret's manifest.
            get "$md/token" -o /work/token.json
            if ! jq -n --rawfile t /work/token.json --arg host "$REGISTRY" --arg name "$SECRET" --arg ns "$NAMESPACE" '
                ($t | fromjson | .access_token) as $tok
                | if ($tok | type) != "string" or $tok == "" then error("no access_token") else . end
                | {apiVersion: "v1", kind: "Secret", type: "kubernetes.io/dockerconfigjson",
                   metadata: {name: $name, namespace: $ns,
                     labels: {"app.kubernetes.io/name": "infrared", "app.kubernetes.io/part-of": "infrared",
                              "app.kubernetes.io/component": "registry-token"}},
                   stringData: {".dockerconfigjson": ({auths: {($host): {username: "oauth2accesstoken", password: $tok,
                     auth: ("oauth2accesstoken:" + $tok | @base64)}}} | tojson)}}' >/work/secret.json 2>/dev/null; then
              echo "the metadata server's answer holds no access token" >&2
              exit 1
            fi
            expires="$(jq -r '.expires_in // "?"' /work/token.json)"
            if kubectl get secret "$SECRET" -o name >/dev/null 2>&1; then
              kubectl replace -f /work/secret.json >/dev/null
              done=replaced
            else
              kubectl create -f /work/secret.json >/dev/null
              done=created
            fi
            echo "$NAMESPACE/$SECRET $done: $email's token for $REGISTRY, good for ${expires}s"
        {{- end }}
        securityContext:
          allowPrivilegeEscalation: false
          readOnlyRootFilesystem: true
          capabilities:
            drop: ["ALL"]
        resources:
          requests:
            cpu: 10m
            memory: 32Mi
          limits:
            memory: 128Mi
        volumeMounts:
          - name: work
            mountPath: /work
          - name: tmp
            mountPath: /tmp
    volumes:
      - name: work
        emptyDir:
          medium: Memory
          sizeLimit: 1Mi
      - name: tmp
        emptyDir:
          sizeLimit: 64Mi
{{- end }}

{{/*
The install's cloud identity for the operator and the API (INFRARED_CLOUD_IDENTITY),
as JSON: {"gcpServiceAccount", "aws": {"roleARN" | "hostNetwork" | "webIdentity"}},
each part only when set, and aws only when one of its three is (an empty aws
object would mean the default credential chain to the operator). Empty when
nothing is set. Fails with more than one of the aws three: they are the one
place infrared-cloud's AWS credentials come from.
*/}}
{{- define "infrared.cloudIdentity" -}}
{{- $ci := .Values.cloudIdentity }}
{{- $aws := $ci.aws }}
{{- $n := 0 }}
{{- if $aws.roleARN }}{{ $n = add1 $n }}{{ end }}
{{- if $aws.hostNetwork }}{{ $n = add1 $n }}{{ end }}
{{- if $aws.webIdentity }}{{ $n = add1 $n }}{{ end }}
{{- if gt $n 1 }}
{{- fail "cloudIdentity.aws: set at most one of roleARN, hostNetwork and webIdentity, the one place infrared-cloud's AWS credentials come from" }}
{{- end }}
{{- $out := dict }}
{{- with $ci.gcpServiceAccount }}{{ $_ := set $out "gcpServiceAccount" . }}{{ end }}
{{- if $aws.roleARN }}{{ $_ := set $out "aws" (dict "roleARN" $aws.roleARN) }}
{{- else if $aws.hostNetwork }}{{ $_ := set $out "aws" (dict "hostNetwork" true) }}
{{- else if $aws.webIdentity }}{{ $_ := set $out "aws" (dict "webIdentity" true) }}
{{- end }}
{{- if $out }}{{ toJson $out }}{{ end }}
{{- end }}

{{/*
infrared.mcpCodeListener is "true" when agent steps reach infrared-mcp's
in-cluster code listener (8081): while the code index runs, or while each step
carries its own MCP credential (runner.stepMCPCredentials), which any org's
step may then use, reading its own org alone (workspace TODO 493). Empty
otherwise.
*/}}
{{- define "infrared.mcpCodeListener" -}}
{{- if or .Values.codeIndex.enabled .Values.runner.stepMCPCredentials.enabled }}true{{ end }}
{{- end }}
